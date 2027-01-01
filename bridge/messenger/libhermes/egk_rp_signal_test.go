// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/dgw"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func (d *rpDialog) keyMessage(wrapped []byte) ([]byte, error) {
	return d.keyMessageTo(d.peer, wrapped)
}

func rpExample(t *testing.T, h, b rpFields) rpSignal {
	t.Helper()
	raw, err := frameRP(h, b)
	if err != nil {
		t.Fatal(err)
	}
	msg, err := parseRPSignal(raw)
	if err != nil {
		t.Fatal(err)
	}
	return msg
}

func rpTestOffer() rpAudioOffer {
	return rpAudioOffer{track: "audio", sdp: []byte("v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\na=fingerprint:synthetic\r\na=x-dtls-auth:synthetic\r\n"), publicState: []byte("public state")}
}

func rpTestRing(t *testing.T) rpSignal {
	t.Helper()
	return rpExample(t, rpFields{1: int32(4), 2: "ROOM:test", 3: "41", 5: "private-data", 17: "10"},
		rpFields{8: rpFields{1: "20", 2: []string{"10"}, 4: int32(2), 15: int32(1), 16: rpFields{1: int32(2), 2: false}}})
}

func TestRPPrivateInvitePairing(t *testing.T) {
	c, ev := callFixture(t)
	ev.CallType = "voice"
	now := time.Now()
	var invitation CallEvent
	c.SetCallHandler(func(e CallEvent) { invitation = e })
	c.forwardCall(&ev, now)
	if invitation.ID == "" {
		t.Fatal("missing invitation")
	}
	blob, _ := json.Marshal(invitation)
	if bytes.Contains(blob, []byte(ev.ServerInfoData)) {
		t.Fatal("route escaped to UI")
	}
	accept := func(ring rpSignal) (*rpDialog, error) { return c.newRPDialog("10", "20", invitation.ID, &ring, now) }
	for _, mutate := range []func(rpSignal){
		func(r rpSignal) { r.head[5] = []byte("other") },
		func(r rpSignal) { r.head[17] = []byte("30") },
		func(r rpSignal) { r.body[1] = []byte("30") },
		func(r rpSignal) { r.body[2] = []any{[]byte("10"), []byte("30")} },
		func(r rpSignal) { r.body[4] = int64(1) },
		func(r rpSignal) { r.body[4] = int64(0) },
		func(r rpSignal) { r.body[15] = int64(2) },
		func(r rpSignal) { r.body.fields(16)[2] = true },
		func(r rpSignal) { delete(r.body, 16) },
	} {
		r := rpTestRing(t)
		mutate(r)
		if _, err := accept(r); err == nil {
			t.Fatal("foreign, group, video or unencrypted invite accepted")
		}
	}
	ring := rpTestRing(t)
	if _, err := c.newRPDialog("10", "20", invitation.ID, &ring, now.Add(time.Minute)); err == nil {
		t.Fatal("old invite")
	}
	d, err := accept(ring)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = d.join(rpTestOffer()); err == nil {
		t.Fatal("must first acknowledge ring")
	}
	frame, err := d.receipt()
	if err != nil {
		t.Fatal(err)
	}
	ack, err := parseRPSignal(frame)
	if err != nil || ack.op != 9 || ack.head.number(6) != 200 || ack.head.number(8) != 0 || ack.head.text(3) != "41" {
		t.Fatal("missing receipt")
	}
	if _, err = d.receipt(); err == nil {
		t.Fatal("duplicate ring ack")
	}
	frame, err = d.join(rpTestOffer())
	if err != nil {
		t.Fatal(err)
	}
	msg, err := parseRPSignal(frame)
	if err != nil || msg.head.number(8) != 1 || msg.head.text(2) != "ROOM:test" || msg.body[3] != nil {
		t.Fatal("answer rang another user")
	}
	ev.EventType, ev.ParentID, ev.ID = callEnded, ev.ID, "end"
	c.forwardCall(&ev, now)
	if _, err = accept(ring); err == nil {
		t.Fatal("answered stale call")
	}
}

func TestRPOutgoingPrivateVoice(t *testing.T) {
	c, _ := callFixture(t)
	now := time.Now()
	for _, ids := range [][2]string{{"11", "20"}, {"10", "10"}, {"10", "30"}, {"10", "020"}} {
		if _, err := c.newRPDialog(ids[0], ids[1], "", nil, now); err == nil {
			t.Fatal("wrong owner or peer")
		}
	}
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	if _, err := c.newRPDialog("10", "20", "", nil, now); err == nil {
		t.Fatal("plain thread")
	}
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	d, err := c.newRPDialog("10", "20", "", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	for _, mutate := range []func(*rpAudioOffer){
		func(o *rpAudioOffer) { o.publicState = nil },
		func(o *rpAudioOffer) { o.sdp = append(o.sdp, []byte("m=video 9 RTP/AVP 96\r\n")...) },
		func(o *rpAudioOffer) { o.sdp = bytes.ReplaceAll(o.sdp, []byte("x-dtls-auth"), []byte("unknown")) },
	} {
		o := rpTestOffer()
		mutate(&o)
		if _, err = d.join(o); err == nil {
			t.Fatal("accepted incomplete or video offer")
		}
	}
	wire, err := d.join(rpTestOffer())
	if err != nil {
		t.Fatal(err)
	}
	join, err := parseRPSignal(wire)
	if err != nil || join.op != 1 || join.head.number(1) != 0 || join.head.number(8) != 0 || join.head.text(2) != "" || join.head.fields(20).text(1) != "10" {
		t.Fatal("invalid outgoing join")
	}
	recipients, ok := join.body[3].([]any)
	if !ok || len(recipients) != 1 || string(recipients[0].([]byte)) != "20" {
		t.Fatal("wrong callee")
	}
	if join.body.fields(17)[2] != false || join.body.fields(17).number(1) != 2 || join.body.number(19) != 1 {
		t.Fatal("missing E2EE or relay")
	}
	if _, err = d.join(rpTestOffer()); err == nil {
		t.Fatal("duplicate outgoing call")
	}
	if _, err = d.subscribe(); err == nil {
		t.Fatal("media before join")
	}
	header := rpFields{1: int32(0), 2: "ROOM:test", 3: "wrong", 6: int32(200)}
	reply := func() error { return d.joinedReply(rpExample(t, header, rpFields{2: rpFields{}})) }
	if reply() == nil {
		t.Fatal("foreign transaction")
	}
	header[3] = join.head.text(3)
	if reply() != nil || reply() == nil {
		t.Fatal("must accept only once")
	}
	if _, err = d.subscribe(); err != nil {
		t.Fatal(err)
	}
	payload := []byte("test-wrapped-key")
	packet, err := d.keyMessage(payload)
	if err != nil {
		t.Fatal(err)
	}
	signal, err := parseRPSignal(packet)
	if err != nil || signal.op != 17 {
		t.Fatal("missing data packet")
	}
	data := signal.body.fields(1).fields(3).fields(1)
	if data.text(1) != "E2eeKey" || !bytes.Equal(data.binary(2), payload) {
		t.Fatal("wrong data payload")
	}
	buffer := data.binary(2)
	signal.erase()
	if !bytes.Equal(buffer, make([]byte, len(payload))) {
		t.Fatal("data left in memory")
	}
	end, err := d.hangup()
	if err != nil {
		t.Fatal(err)
	}
	hangup, err := parseRPSignal(end)
	if err != nil || hangup.op != 5 || hangup.head.text(2) != "ROOM:test" || !d.closed || d.pending != "" || len(d.route) != 0 {
		t.Fatal("wrong hangup")
	}
	if _, err = d.hangup(); err == nil {
		t.Fatal("duplicate hangup")
	}
}

func TestRPCompactBoundaries(t *testing.T) {
	// Compact envelope with header type 5 and a dismissal body (reason 1).
	raw, err := hex.DecodeString("1808150a00ac15020000150200")
	if err != nil {
		t.Fatal(err)
	}
	s, err := parseRPSignal(raw)
	if err != nil || s.op != 10 || s.body.number(1) != 1 {
		t.Fatal("compact envelope")
	}
	for i := range raw {
		if _, err = parseRPSignal(raw[:i]); err == nil {
			t.Fatal("truncated message")
		}
	}
	tooMany, err := frameRP(rpFields{1: int32(1)}, rpFields{3: rpFields{}, 6: rpFields{}})
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range [][]byte{append(raw, 1), tooMany, make([]byte, maxRPFrame+1), {0x18, 0xff, 0xff, 0xfe, 0x21}, {0x15, 0, 0x05, 2, 2, 0}, bytes.Repeat([]byte{0x1c}, 128)} {
		if _, err = parseRPSignal(bad); err == nil {
			t.Fatal("invalid packet")
		}
	}
}

type rpTransportSpy struct{ calls int }

func (s *rpTransportSpy) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Query().Get("x-dgw-app-useUnifiedStream") != "true" {
		return nil, errors.New("missing mode")
	}
	s.calls++
	return &http.Response{StatusCode: 101}, nil
}

func TestRPGatewayMatchesMessagixUpgrade(t *testing.T) {
	// Generate the actual Messagix/Coder handshake, but never send it to
	// the network. The spy deliberately omits the WebSocket server reply.
	spy := new(rpTransportSpy)
	socket := dgw.NewSocket(dgw.SocketOptions{
		Origin: "https://www.facebook.com", WSURL: "wss://" + rpEndpoint,
		Facebook: true, LoggingID: true, AppStreamGroup: "group1",
		AppID: webDGWAppID, UserID: "10", GetCookies: func() string { return "test=synthetic" },
	})
	socket.DialOpts.HTTPClient = &http.Client{Transport: rpUpgrade{owner: "10", base: spy}}
	if err := socket.Connect(t.Context()); err == nil || spy.calls != 1 {
		t.Fatal("gateway rejected a valid Messagix upgrade or accepted an incomplete reply", err)
	}
}

func TestRPGatewayIsAccountBound(t *testing.T) {
	spy := new(rpTransportSpy)
	tr := rpUpgrade{owner: "10", base: spy}
	req, _ := http.NewRequest(http.MethodGet, "https://"+rpEndpoint+"?x-dgw-appid="+webDGWAppID+"&x-dgw-uuid=10", nil)
	req.Header.Set("Cookie", "test=synthetic")
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Origin", "https://www.facebook.com")
	if _, err := tr.RoundTrip(req); err != nil || req.URL.Query().Has("x-dgw-app-useUnifiedStream") {
		t.Fatal("upgrade")
	}
	for _, change := range []func(*http.Request){
		func(q *http.Request) { q.URL.Host = "other.invalid" },
		func(q *http.Request) { q.URL.Scheme = "http" },
		func(q *http.Request) { q.URL.RawQuery = "x-dgw-uuid=20&x-dgw-appid=" + webDGWAppID },
		func(q *http.Request) { q.URL.Path += "/other" },
		func(q *http.Request) { q.Host = "other.invalid" },
		func(q *http.Request) { q.Header.Del("Cookie") },
	} {
		copy := req.Clone(context.Background())
		change(copy)
		if _, err := tr.RoundTrip(copy); err == nil {
			t.Fatal("foreign request")
		}
	}
	if spy.calls != 1 {
		t.Fatal("unexpected transport usage")
	}
	c, _ := callFixture(t)
	if err := c.runRPSignalling(t.Context(), "10", nil); err == nil {
		t.Fatal("missing controller accepted")
	}
}
