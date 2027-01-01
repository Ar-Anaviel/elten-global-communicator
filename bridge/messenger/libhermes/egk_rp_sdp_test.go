// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"net"
	"strings"
	"testing"

	"github.com/pion/webrtc/v4"
)

// No network stack, ICE gathering or audio devices are involved.
type rpMockRTC struct {
	remote     []webrtc.SessionDescription
	candidates []webrtc.ICECandidateInit
	state      webrtc.SignalingState
	answers    int
	reject     bool
}

func (p *rpMockRTC) SignalingState() webrtc.SignalingState { return p.state }
func (p *rpMockRTC) SetRemoteDescription(d webrtc.SessionDescription) error {
	if p.reject {
		return errRPFrame
	}
	if _, err := d.Unmarshal(); err != nil {
		return err
	}
	p.remote = append(p.remote, d)
	switch d.Type {
	case webrtc.SDPTypeOffer:
		p.state = webrtc.SignalingStateHaveRemoteOffer
	case webrtc.SDPTypeAnswer:
		p.state = webrtc.SignalingStateStable
	case webrtc.SDPTypePranswer:
		p.state = webrtc.SignalingStateHaveRemotePranswer
	}
	return nil
}
func (p *rpMockRTC) CreateAnswer(*webrtc.AnswerOptions) (webrtc.SessionDescription, error) {
	return webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer}, nil
}
func (p *rpMockRTC) SetLocalDescription(d webrtc.SessionDescription) error {
	if p.state != webrtc.SignalingStateHaveRemoteOffer || d.Type != webrtc.SDPTypeAnswer {
		return errRPFrame
	}
	p.answers++
	p.state = webrtc.SignalingStateStable
	return nil
}
func (p *rpMockRTC) AddICECandidate(c webrtc.ICECandidateInit) error {
	p.candidates = append(p.candidates, c)
	return nil
}

const rpSampleSDP = "v=0\r\no=- 1 4 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\na=group:BUNDLE 0\r\na=ice-lite\r\n"
const rpSampleICE = "candidate:1 1 UDP 2130706431 8.8.8.8 44443 typ host ufrag abcdef"

func rpSampleAudio(mid string) string {
	return "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n" +
		"a=ice-ufrag:abcdef\r\na=ice-pwd:abcdefghij1234567890abcdefghij\r\n" +
		"a=fingerprint:sha-256 " + strings.Repeat("AB:", 31) + "98\r\na=setup:passive\r\n" +
		"a=mid:" + mid + "\r\na=rtcp-mux\r\na=rtpmap:111 opus/48000/2\r\na=sendrecv\r\n"
}
func rpSessionField(raw string) rpFields { return rpFields{1: []byte(raw)} }
func rpICEField(ice string) *rpSignal {
	return &rpSignal{op: 6, body: rpFields{1: []any{rpFields{1: []byte(ice), 2: int64(0), 3: []byte("0")}}}}
}
func rpJoinAnswer(raw string) *rpSignal {
	return &rpSignal{op: 2, body: rpFields{1: rpSessionField(raw), 13: int64(1)}}
}

func TestRPSDPSessionAndDelta(t *testing.T) {
	var n rpNegotiation
	p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
	if n.handle(p, rpICEField(rpSampleICE)) != nil || len(p.candidates) != 0 {
		t.Fatal("ICE added before the SFU answer")
	}
	if n.handle(p, rpJoinAnswer(rpSampleSDP+rpSampleAudio("0"))) != nil ||
		len(p.candidates) != 1 || *p.candidates[0].SDPMid != "0" || len(p.remote) != 1 || p.remote[0].Type != webrtc.SDPTypeAnswer {
		t.Fatal("offer not answered or early ICE lost")
	}
	update := &rpSignal{op: 3, body: rpFields{1: int64(1), 2: int64(2),
		16: rpFields{1: rpMap{
			"0": rpSessionField(strings.Replace(rpSampleAudio("0"), "sendrecv", "recvonly", 1)),
			"3": rpSessionField(strings.Replace(rpSampleAudio("3"), "sendrecv", "sendonly", 1)),
		}}}}
	if n.handle(p, update) != nil || n.handle(p, update) != nil || p.answers != 1 || len(p.remote) != 2 || !strings.Contains(p.remote[1].SDP, "a=group:BUNDLE 0 3\r\n") {
		t.Fatal("remote audio MID not negotiated exactly once")
	}
	if n.handle(p, rpICEField("a="+rpSampleICE+"\r\n")) != nil || len(p.candidates) != 2 {
		t.Fatal("live ICE lost")
	}
	base := n.base
	n.close()
	for _, v := range base {
		if v != 0 {
			t.Fatal("session retained SDP")
		}
	}
	if n.base != nil || len(n.mids) != 0 || n.ufrag != "" {
		t.Fatal("retained transport state")
	}
}

func TestRPSDPCandidateComponentsAndBinding(t *testing.T) {
	var n rpNegotiation
	defer n.close()
	p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
	raw := rpSampleSDP + rpSampleAudio("0") + "a=" + rpSampleICE + "\r\na=" + strings.Replace(rpSampleICE, "1 1 UDP", "1 2 UDP", 1) + "\r\n"
	if n.handle(p, rpJoinAnswer(raw)) != nil {
		t.Fatal("Pion RTP/RTCP candidates rejected")
	}
	offer := strings.Replace(raw, "passive", "actpass", 1)
	if n.handle(p, &rpSignal{op: 3, body: rpFields{2: int64(1), 4: rpSessionField(offer)}}) != nil || strings.Contains(string(n.base), "actpass") {
		t.Fatal("DTLS role lost on reoffer")
	}
	for _, msg := range []*rpSignal{
		{op: 3, body: rpFields{2: int64(4), 4: int64(0)}},
		{op: 3, body: rpFields{2: int64(4), 1: int64(3), 16: rpFields{1: rpMap{}}}},
		{op: 6, body: rpFields{1: []any{rpFields{1: []byte(rpSampleICE), 2: int64(-1)}}}},
		{op: 6, body: rpFields{1: []any{rpFields{1: []byte(rpSampleICE), 3: []byte("3")}}}},
	} {
		if n.handle(p, msg) == nil || len(p.candidates) > 0 {
			t.Fatal("invalid update reached Pion")
		}
	}
}

func TestRPSDPDeferredProvisionalAndFullOffer(t *testing.T) {
	var n rpNegotiation
	defer n.close()
	p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
	raw := rpSampleSDP + rpSampleAudio("0")
	if n.handle(p, &rpSignal{op: 2, body: rpFields{}}) != nil || len(p.remote) > 0 {
		t.Fatal("deferred join")
	}
	for i, id := range []int16{9, 6, 14} {
		value := raw
		if id == 14 {
			value = strings.Replace(value, "sendrecv", "recvonly", 1)
		}
		if n.handle(p, &rpSignal{op: 3, body: rpFields{2: int64(i), id: rpSessionField(value)}}) != nil {
			t.Fatalf("invalid update %d", id)
		}
	}
	if len(p.remote) != 3 || p.remote[0].Type != webrtc.SDPTypePranswer ||
		p.remote[1].Type != webrtc.SDPTypeAnswer || p.answers != 1 {
		t.Fatal("wrong SDP order")
	}
}

func TestRPSDPBundledOfferPreservesBoundTransport(t *testing.T) {
	raw := rpSampleSDP + rpSampleAudio("0")
	offer := strings.ReplaceAll(strings.Replace(raw, "sendrecv", "recvonly", 1), "abcdef", "uvwxyz")
	var n rpNegotiation
	defer n.close()
	p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
	join := rpJoinAnswer(raw)
	join.body[11] = rpSessionField(offer)
	if n.handle(p, join) != nil || p.answers != 1 || len(p.remote) != 2 ||
		strings.Contains(p.remote[1].SDP, "uvwxyz") || !strings.Contains(p.remote[1].SDP, "a=ice-ufrag:abcdef") {
		t.Fatal("unexpected ICE restart")
	}
	reject := []string{
		strings.Replace(raw, "AB:AB", "AB:DD", 1),
		strings.Replace(raw, "passive", "active", 1),
		strings.Replace(raw, "mid:0", "mid:1", 1),
		offer + "a=" + rpSampleICE + "\r\n",
	}
	for _, raw := range reject {
		msg := &rpSignal{op: 3, body: rpFields{2: int64(3), 4: rpSessionField(raw)}}
		if n.handle(p, msg) == nil || len(p.remote) != 2 {
			t.Fatal("transport binding changed")
		}
	}
	for _, sec := range []string{rpSampleAudio("3"), rpSampleAudio("2") + rpSampleAudio("3"), strings.Replace(rpSampleAudio("2"), "audio", "video", 1)} {
		msg := &rpSignal{op: 3, body: rpFields{2: int64(3), 16: rpFields{1: rpMap{"2": rpSessionField(sec)}}}}
		if n.handle(p, msg) == nil || len(p.remote) != 2 {
			t.Fatal("invalid delta accepted")
		}
	}
}

func TestRPSDPInvalidDescriptions(t *testing.T) {
	raw := rpSampleSDP + rpSampleAudio("0")
	for _, bad := range []string{
		"v=0\r\n", raw + "a=" + strings.Replace(rpSampleICE, "8.8.8.8", "10.0.0.1", 1) + "\r\n",
		raw + "a=ice-ufrag:another\r\n", raw + "a=mid:3\r\n", raw + "a=crypto:ignored\r\n",
		raw + "m=video 1 UDP/TLS/RTP/SAVPF 120\r\na=mid:1\r\n",
		raw + "a=" + strings.Replace(rpSampleICE, "abcdef", "stale", 1) + "\r\n",
		strings.Replace(raw, "BUNDLE 0", "BUNDLE 1", 1),
		strings.Replace(raw, "0.0.0.0", "127.0.0.1", 1),
		strings.Replace(raw, "sha-256", "sha-1", 1),
		strings.Replace(raw, "opus", "pcmu", 1),
		strings.Replace(raw, "passive", "actpass", 1),
		strings.Replace(raw, "UDP/TLS/RTP/SAVPF", "UDP/RTP/AVPF", 1),
	} {
		var n rpNegotiation
		p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
		if n.handle(p, rpJoinAnswer(bad)) == nil || len(p.remote) != 0 {
			t.Fatal("invalid SDP reached Pion")
		}
	}
	var n rpNegotiation
	p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
	join := rpJoinAnswer(raw)
	join.body[13] = int64(2)
	if n.handle(p, join) == nil || len(p.remote) != 0 {
		t.Fatal("accepted explicit P2P")
	}
	p.reject = true
	if n.handle(p, rpJoinAnswer(raw)) == nil || n.base != nil {
		t.Fatal("SDP retained after transport error")
	}
}

func TestRPPublicIPAndICEFilters(t *testing.T) {
	for _, ip := range []string{"127.0.0.1", "0.0.0.0", "192.168.10.1", "10.0.1.1", "172.16.0.1", "169.254.169.254",
		"224.1.1.1", "255.255.255.255", "100.65.88.70", "203.0.113.1", "2001:db8::1", "fc00::1", "fe80::1", "::1", "::ffff:127.0.0.1",
		"64:ff9b::a00:1", "2002:7f00:1::", "example.com", "host.local", "8.8.8.8%zone"} {
		if rpPublicIP(net.ParseIP(ip)) {
			t.Fatalf("internal IP allowed: %s", ip)
		}
		var n rpNegotiation
		p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
		if n.handle(p, rpICEField(strings.Replace(rpSampleICE, "8.8.8.8", ip, 1))) == nil || len(n.pending) != 0 {
			t.Fatalf("internal candidate allowed: %s", ip)
		}
	}
	if !rpPublicIP(net.ParseIP("8.8.8.8")) || !rpPublicIP(net.ParseIP("2606:4700:4700::1111")) {
		t.Fatal("blocked public")
	}
	var n rpNegotiation
	defer n.close()
	p := &rpMockRTC{state: webrtc.SignalingStateHaveLocalOffer}
	if n.handle(p, rpJoinAnswer(rpSampleSDP+rpSampleAudio("0"))) != nil {
		t.Fatal("join failed")
	}
	for _, bad := range []string{rpSampleICE + "\na=candidate:malformed",
		strings.Replace(rpSampleICE, "44443", "0", 1), strings.Replace(rpSampleICE, "abcdef", "wrong", 1)} {
		if n.handle(p, rpICEField(bad)) == nil || len(p.candidates) != 0 {
			t.Fatal("wrong ICE candidate accepted")
		}
		n.pending = nil
	}
}
