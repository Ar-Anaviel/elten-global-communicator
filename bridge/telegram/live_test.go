package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

// Neither side of a call is real. In particular open never resolves a DLL and
// the server never creates a TDLib client, workspace, connection or device.
type testCallEngine struct {
	protocol                     mediaProtocol
	config                       mediaConfig
	emit                         func(mediaEvent)
	starts, closes               int
	mutes                        []bool
	signals                      []string
	lastSignal                   []byte
	startErr, signalErr, muteErr error
}

func (e *testCallEngine) Protocol() (mediaProtocol, error) { return e.protocol, nil }
func (e *testCallEngine) Start(cfg mediaConfig, emit func(mediaEvent)) error {
	e.starts++
	e.config, e.emit = cfg, emit
	return e.startErr
}
func (e *testCallEngine) Signal(data []byte) error {
	e.signals = append(e.signals, string(data))
	e.lastSignal = data // Keep a reference to check that the caller erased it.
	return e.signalErr
}
func (e *testCallEngine) Mute(on bool) error {
	e.mutes = append(e.mutes, on)
	return e.muteErr
}
func (e *testCallEngine) Close() { e.closes++ }

const (
	liveTicket = "0123456789abcdef0123456789abcdef"
	nextTicket = "abcdef0123456789abcdef0123456789"
)

type callFixture struct {
	t      *testing.T
	td     *fakeLibrary
	s      *server
	engine *testCallEngine
	opens  int
}

func fakeCall(t *testing.T) *callFixture {
	h := &callFixture{t: t, td: new(fakeLibrary), engine: &testCallEngine{
		protocol: mediaProtocol{MinLayer: 1, MaxLayer: 2, UDP: true, Reflector: true, Versions: []string{"test"}},
	}}
	h.s = &server{client: 42, lib: h.td, media: liveCalls{open: func(string) (mediaEngine, error) {
		h.opens++
		return h.engine, nil
	}}}
	t.Cleanup(func() { h.s.releaseMedia("ended", false) })
	return h
}

func TestExternalAudioReceivesRemoteHangup(t *testing.T) {
	h := fakeCall(t)
	h.command("dial", response{"pcm": true, "peer": 42, "microphone": true}, "dialling")
	h.s.releaseMedia("ended", false)
	h.command("audio", response{"audio": make([]byte, pcmBytes)}, "ended")
	if h.engine.closes != 1 {
		t.Fatal("terminal frame must not re-open or close the device twice")
	}
}

func (h *callFixture) command(action string, params response, want string) response {
	h.t.Helper()
	query := response{"action": action, "ticket": liveTicket}
	for k, v := range params {
		query[k] = v
	}
	raw, err := json.Marshal(query)
	if err != nil {
		h.t.Fatal(err)
	}
	r := h.s.handle(request{Op: "live", Query: raw})
	if !(r["ok"] == true && r["state"] == want || r["ok"] == false && r["error"] == want) {
		h.t.Fatalf("%s: expected %s, got %v / %v", action, want, r["state"], r["error"])
	}
	return r
}

func (h *callFixture) update(event response) response {
	h.t.Helper()
	event["@client_id"] = 42
	raw, err := json.Marshal(event)
	if err != nil {
		h.t.Fatal(err)
	}
	h.td.events = append(h.td.events, raw)
	reply := h.s.receive(0)
	clean, ok := reply["event"].(response)
	if !ok || reply["ok"] != true || !allCallBytesCleared(raw) {
		h.t.Fatal("TDLib call event was not consumed and erased")
	}
	output, err := json.Marshal(clean)
	if err != nil {
		h.t.Fatal(err)
	}
	for _, private := range []string{"encryption_key", "peer_tag", "servers", "custom_parameters", "secret-test", "@extra", "data", "password"} {
		if bytes.Contains(output, []byte(private)) {
			h.t.Fatalf("private field %s reached the UI", private)
		}
	}
	return clean
}

func allCallBytesCleared(data []byte) bool {
	for _, b := range data {
		if b != 0 {
			return false
		}
	}
	return true
}

func (h *callFixture) query(want string) response {
	h.t.Helper()
	if len(h.td.queries) == 0 {
		h.t.Fatalf("missing TDLib query %s", want)
	}
	var q response
	if json.Unmarshal([]byte(h.td.queries[0]), &q) != nil || q["@type"] != want {
		h.t.Fatalf("expected %s, got %v", want, q["@type"])
	}
	h.td.queries = h.td.queries[1:]
	return q
}

func liveUpdate(id int, outgoing, video bool, state response) response {
	return response{"@type": "updateCall", "call": response{"@type": "call", "id": id, "user_id": 23,
		"is_outgoing": outgoing, "is_video": video, "state": state}}
}

func readyState() response {
	return response{"@type": "callStateReady", "encryption_key": bytes.Repeat([]byte{7}, 256),
		"custom_parameters": "secret-test", "allow_p2p": true, "protocol": response{"library_versions": []string{"test"}},
		"servers": []response{{"id": "123", "ip_address": "192.0.2.1", "port": 443,
			"type": response{"@type": "callServerTypeTelegramReflector", "peer_tag": bytes.Repeat([]byte{5}, 16)}},
			{"id": "124", "ip_address": "192.0.2.2", "port": 443,
				"type": response{"@type": "callServerTypeWebrtc", "supports_stun": true, "password": "secret-test"}}}}
}

func (h *callFixture) signal(id int, data []byte) {
	h.t.Helper()
	h.update(response{"@type": "updateNewCallSignalingData", "call_id": id, "data": data})
}

func (h *callFixture) dial() {
	h.t.Helper()
	h.command("dial", response{"pcm": true, "peer": 23, "microphone": true}, "dialling")
	q := h.query("createCall")
	p := q["protocol"].(map[string]any)
	if q["@extra"] != "egk-live:"+liveTicket || q["user_id"] != float64(23) || q["is_video"] != false ||
		p["udp_p2p"] != false || p["udp_reflector"] != true || h.engine.starts != 0 {
		h.t.Fatal("invalid outgoing negotiation")
	}
}

func (h *callFixture) identify(id int) {
	h.t.Helper()
	h.update(response{"@type": "callId", "@extra": "egk-live:" + liveTicket, "id": id})
}

func TestLiveDialSignalingAndHangup(t *testing.T) {
	h := fakeCall(t)
	h.dial()
	h.identify(17)
	h.update(liveUpdate(17, true, false, response{"@type": "callStatePending"}))
	h.command("poll", nil, "dialling")
	h.update(liveUpdate(17, true, false, response{"@type": "callStatePending", "is_created": true, "is_received": false}))
	h.command("poll", nil, "dialling")
	h.update(liveUpdate(17, true, false, response{"@type": "callStatePending", "is_created": true, "is_received": true}))
	h.command("poll", nil, "ringing")
	h.signal(18, []byte("wrong"))
	h.signal(17, []byte("before"))
	if len(h.engine.signals) != 0 {
		t.Fatal("signalling before Start")
	}
	h.update(liveUpdate(17, true, false, readyState()))
	h.update(liveUpdate(17, true, false, readyState()))
	e := h.engine
	if e.starts != 1 || !e.config.Outgoing || e.config.Peer != 23 ||
		e.config.AllowP2P || len(e.config.Servers) != 1 || !allCallBytesCleared(e.config.Key) ||
		!allCallBytesCleared(e.config.Servers[0].PeerTag) || !allCallBytesCleared(e.lastSignal) {
		t.Fatal("duplicate start, unsafe media options or uncleared call data")
	}
	h.signal(17, []byte("after"))
	if !slices.Equal(e.signals, []string{"before", "after"}) || !allCallBytesCleared(e.lastSignal) {
		t.Fatal("wrong order or retained incoming signalling data")
	}
	e.emit(mediaEvent{State: "connected"})
	out := []byte{1, 2, 3}
	e.emit(mediaEvent{Signal: out})
	if r := h.command("mute", response{"enabled": true}, "connected"); r["muted"] != true || !slices.Equal(e.mutes, []bool{true}) {
		t.Fatal("mute state was not acknowledged")
	}
	q := h.query("sendCallSignalingData")
	if q["data"] != "AQID" || q["call_id"] != float64(17) || q["@extra"] != "egk-signal:"+liveTicket || !allCallBytesCleared(out) {
		t.Fatal("incorrect outgoing signalling data")
	}
	h.command("cameras", response{"enabled": true}, "unsupported")
	h.command("camera", response{"index": 0}, "unsupported")
	h.command("end", nil, "ended")
	h.command("end", nil, "ended")
	late := []byte{7}
	e.emit(mediaEvent{Signal: late})
	if q := h.query("discardCall"); q["call_id"] != float64(17) || q["is_video"] != false ||
		e.closes != 1 || len(h.td.queries) != 0 || !allCallBytesCleared(late) {
		t.Fatal("hangup did not release exactly one audio call")
	}
}

func TestLiveLateAnswerGetsOneConnectionTimeout(t *testing.T) {
	h := fakeCall(t)
	h.dial()
	h.identify(17)
	c := h.s.media.current
	c.began = time.Now().Add(-55 * time.Second)
	answer := time.Now()
	h.update(liveUpdate(17, true, false, response{"@type": "callStateExchangingKeys"}))
	h.command("poll", nil, "connecting")
	if c.began.Before(answer) {
		t.Fatal("ringing consumed the time needed to connect")
	}
	began := c.began
	h.update(liveUpdate(17, true, false, response{"@type": "callStatePending", "is_received": true}))
	h.command("poll", nil, "connecting")
	h.update(liveUpdate(17, true, false, readyState()))
	h.engine.emit(mediaEvent{State: "connecting"})
	h.command("poll", nil, "connecting")
	if c.began != began {
		t.Fatal("duplicate connecting event extended the deadline")
	}
	c.began = time.Now().Add(-61 * time.Second)
	h.command("poll", nil, "failed")
	h.query("discardCall")
}

func TestLiveRequiresExternalAudio(t *testing.T) {
	h := fakeCall(t)
	h.update(liveUpdate(17, false, false, response{"@type": "callStatePending"}))
	for _, action := range []string{"dial", "accept"} {
		params := response{"peer": 23, "microphone": true}
		if action == "accept" {
			params["id"] = 17
		}
		h.command(action, params, "denied")
		params["pcm"] = false
		h.command(action, params, "denied")
		params["pcm"] = "true"
		h.command(action, params, "format")
	}
	if h.opens != 0 || h.s.media.current != nil || len(h.td.queries) != 0 {
		t.Fatal("request without PCM reached the engine or Telegram")
	}
	h.command("accept", response{"peer": 23, "id": 17, "microphone": true, "pcm": true}, "connecting")
}

func TestLivePlaybackIsLocalToElten(t *testing.T) {
	h := fakeCall(t)
	h.dial()
	h.identify(17)
	h.update(liveUpdate(17, true, false, readyState()))
	h.engine.emit(mediaEvent{State: "connected"})
	h.command("mute", response{"enabled": true}, "connected")
	h.command("mute_peer", response{"enabled": true}, "unsupported")
	h.command("volume", response{"level": 40}, "unsupported")
	if r := h.command("poll", nil, "connected"); r["peer_muted"] != nil || r["level"] != nil || r["muted"] != true {
		t.Fatal("unsupported playback command affected the call")
	}
}

func TestBlockedReplyReleasesMediaWithoutDroppingFrames(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := fakeCall(t)
		c := &liveCall{id: 73, engine: h.engine, started: true, state: "connected", lastControl: time.Now()}
		h.s.media.current = c
		reader, writer := io.Pipe()
		defer reader.Close()
		go func() {
			defer writer.Close()
			h.s.serve(strings.NewReader("{\"op\":\"hello\"}\n{\"op\":\"close\"}\n"), writer)
		}()
		synctest.Wait()
		time.Sleep(mediaLease - time.Millisecond)
		synctest.Wait()
		if c.closed || h.engine.closes != 0 || len(h.td.queries) != 0 {
			t.Fatal("a slow reader ended the call before the lease expired")
		}
		time.Sleep(2 * time.Millisecond)
		synctest.Wait()
		if !c.closed || c.state != "failed" || h.engine.closes != 1 || len(h.td.queries) != 1 ||
			!strings.Contains(h.td.queries[0], `"@type":"discardCall"`) {
			t.Fatal("a blocked pipe kept the call alive")
		}
		decoder := json.NewDecoder(reader)
		var first, second response
		if decoder.Decode(&first) != nil || first["ok"] != true || first["version"] != "1.8.68" ||
			decoder.Decode(&second) != nil || second["ok"] != true || len(second) != 1 ||
			decoder.Decode(new(response)) != io.EOF || h.engine.closes != 1 {
			t.Fatal("replies lost, repeated or reordered after the reader resumed")
		}
	})
}

func TestLiveControlLeaseAndReconnect(t *testing.T) {
	h := fakeCall(t)
	h.dial()
	h.identify(17)
	h.update(liveUpdate(17, true, false, readyState()))
	h.engine.emit(mediaEvent{State: "connected"})
	h.engine.emit(mediaEvent{State: "connecting"})
	h.command("mute", response{"enabled": true}, "connecting")
	h.command("mute", response{"enabled": false}, "unavailable")
	h.command("cameras", response{"enabled": true}, "unsupported")
	h.engine.emit(mediaEvent{State: "connected"})
	h.command("poll", nil, "connected")
	h.s.media.current.lastControl = time.Now().Add(-2 * time.Minute)
	if h.command("poll", nil, "failed")["media_started"] != false || h.engine.closes != 1 {
		t.Fatal("abandoned UI must release the media engine")
	}
	h.query("discardCall")
}

func TestLiveAcceptVideoOfferAsAudioOnly(t *testing.T) {
	h := fakeCall(t)
	invite := h.update(liveUpdate(17, false, true, response{"@type": "callStatePending"}))
	if invite["@type"] != "updateCall" {
		t.Fatal("missing invitation")
	}
	h.command("dial", response{"pcm": true, "peer": 23, "video": true, "microphone": true}, "denied")
	h.command("accept", response{"pcm": true, "peer": 23, "id": 17, "video": true, "microphone": true}, "denied")
	h.command("accept", response{"pcm": true, "peer": 23, "id": 18, "microphone": true}, "unavailable")
	h.command("accept", response{"pcm": true, "peer": 24, "id": 17, "microphone": true}, "unavailable")
	h.command("accept", response{"pcm": true, "peer": 23, "id": 17}, "denied")
	if h.opens != 0 || len(h.td.queries) != 0 {
		t.Fatal("engine opened for an unapproved or mismatched invitation")
	}
	h.command("accept", response{"pcm": true, "peer": 23, "id": 17, "microphone": true}, "connecting")
	if q := h.query("acceptCall"); q["call_id"] != float64(17) {
		t.Fatal("wrong invitation accepted")
	}
	h.update(liveUpdate(17, false, true, readyState()))
	h.update(response{"@type": "ok", "@extra": "egk-live:" + nextTicket})
	e := h.engine
	if e.starts != 0 {
		t.Fatal("media started before acceptCall succeeded")
	}
	h.update(response{"@type": "ok", "@extra": "egk-live:" + liveTicket})
	if e.starts != 1 || e.config.Outgoing {
		t.Fatal("incoming invitation did not start an audio call")
	}
	e.emit(mediaEvent{State: "connected"})
	h.command("camera", response{"index": 0}, "unsupported")
	h.command("cameras", response{"enabled": true}, "unsupported")
	r := h.command("poll", nil, "connected")
	if r["media_started"] != true || r["remote_video"] != nil || r["camera"] != nil || r["openh264"] != nil {
		t.Fatal("expected audio-only call status")
	}
	h.update(liveUpdate(17, false, true, response{"@type": "callStateHangingUp"}))
	h.command("poll", nil, "ended")
	if e.closes != 1 || len(h.td.queries) != 0 {
		t.Fatal("unexpected discard after remote hangup")
	}
}

func TestLiveOutgoingEarlySignalsBelongOnlyToConfirmedID(t *testing.T) {
	for _, id := range []int{17, 18} {
		h := fakeCall(t)
		h.dial()
		h.update(liveUpdate(17, true, false, readyState()))
		h.signal(17, []byte("early"))
		h.signal(18, []byte("unrelated"))
		if h.engine.starts != 0 || len(h.engine.signals) != 0 {
			t.Fatal("started before callId")
		}
		h.identify(id)
		if id != 17 {
			if h.engine.starts != 0 {
				t.Fatal("unconfirmed ID started media")
			}
			h.update(liveUpdate(id, true, false, readyState()))
		}
		want := []string{"early"}
		if id != 17 {
			want = nil
		}
		if h.engine.starts != 1 || !slices.Equal(h.engine.signals, want) || !allCallBytesCleared(h.engine.lastSignal) {
			t.Fatalf("incorrect early signalling for confirmed ID %d", id)
		}
	}
}

func TestLiveCancelledDialDiscardsOnlyDelayedCall(t *testing.T) {
	h := fakeCall(t)
	h.dial()
	h.update(liveUpdate(17, true, false, readyState()))
	h.signal(17, []byte("delayed"))
	early := h.s.media.current.early
	buffer := h.s.media.current.signals[0]
	h.command("end", nil, "ended")
	if h.engine.starts != 0 || h.engine.closes != 1 || len(h.td.queries) != 0 ||
		!allCallBytesCleared(early.State.Key) || !allCallBytesCleared(buffer) {
		t.Fatal("cancelled dial retained its call configuration or started the engine")
	}
	h.engine = &testCallEngine{protocol: h.engine.protocol}
	h.command("dial", response{"pcm": true, "ticket": nextTicket, "peer": 24, "microphone": true}, "dialling")
	h.query("createCall")
	h.identify(17)
	if q := h.query("discardCall"); q["call_id"] != float64(17) || q["is_video"] != false {
		t.Fatal("wrong delayed call discarded")
	}
	h.identify(17)
	h.command("end", nil, "unavailable")
	h.command("poll", response{"ticket": nextTicket}, "dialling")
	if h.engine.closes != 0 || len(h.td.queries) != 0 {
		t.Fatal("stale reply affected the new call")
	}
}

func TestLiveRejectedAcceptOrWrongVideoCannotStart(t *testing.T) {
	for _, accepted := range []bool{false, true} {
		h := fakeCall(t)
		h.update(liveUpdate(17, false, false, response{"@type": "callStatePending"}))
		h.command("accept", response{"pcm": true, "peer": 23, "id": 17, "microphone": true}, "connecting")
		h.query("acceptCall")
		if accepted {
			h.update(response{"@type": "ok", "@extra": "egk-live:" + liveTicket})
			h.update(liveUpdate(17, false, true, readyState()))
			h.query("discardCall")
		} else {
			h.update(liveUpdate(17, false, false, readyState()))
			h.update(response{"@type": "error", "@extra": "egk-live:" + liveTicket, "message": "secret-test"})
			h.update(response{"@type": "ok", "@extra": "egk-live:" + liveTicket})
		}
		h.command("poll", nil, "failed")
		if h.engine.starts != 0 || h.engine.closes != 1 || len(h.td.queries) != 0 {
			t.Fatal("rejected or mismatched invitation reached the media engine")
		}
	}
}

func TestLiveNoBypassOrStaleInvitation(t *testing.T) {
	h := fakeCall(t)
	for _, kind := range []string{"createCall", "acceptCall", "sendCallSignalingData"} {
		raw, _ := json.Marshal(response{"@type": kind})
		if h.s.handle(request{Op: "send", Query: raw})["error"] != "denied" {
			t.Fatalf("raw %s bypassed consent", kind)
		}
	}
	h.command("dial", response{"pcm": true, "ticket": strings.Repeat("x", 32)}, "format")
	h.command("dial", response{"pcm": true, "peer": 23}, "denied")
	h.command("dial", response{"pcm": true, "peer": 1 << 53, "microphone": true}, "denied")
	h.command("dial", response{"pcm": true, "peer": 23, "microphone": true, "id": 17}, "format")
	h.update(liveUpdate(17, false, false, response{"@type": "callStatePending"}))
	offer := h.s.media.pending[17]
	offer.at = time.Now().Add(-2 * time.Minute)
	h.s.media.pending[17] = offer
	h.command("accept", response{"pcm": true, "peer": 23, "id": 17, "microphone": true}, "unavailable")
	// A call picked up elsewhere must not send its configuration to the UI.
	h.update(liveUpdate(17, false, false, readyState()))
	h.command("accept", response{"pcm": true, "peer": 23, "id": 17, "microphone": true}, "unavailable")
	if len(h.td.queries) != 0 || h.opens != 0 {
		t.Fatal("invalid request reached TDLib or the engine")
	}
	h.engine.protocol.Reflector = false
	h.command("dial", response{"pcm": true, "peer": 23, "microphone": true}, "unsupported")
	if len(h.td.queries) != 0 || h.engine.closes != 1 {
		t.Fatal("P2P-only protocol was allowed")
	}
}

func TestLiveRejectedEnvelopeErasesEvent(t *testing.T) {
	h := fakeCall(t)
	event := liveUpdate(17, false, true, readyState())
	event["@client_id"] = 43
	wrongClient, err := json.Marshal(event)
	if err != nil {
		t.Fatal(err)
	}
	for _, raw := range []json.RawMessage{
		wrongClient,
		[]byte(`{"@client_id":42,"@type":"updateCall","call":"secret-test"`),
		[]byte("secret-test\xff"),
	} {
		h.td.events = append(h.td.events, raw)
		r := h.s.receive(0)
		if r["error"] != "format" || r["event"] != nil || !allCallBytesCleared(raw) {
			t.Fatal("foreign or malformed event was passed through or retained")
		}
	}
	if h.opens != 0 || h.s.media.current != nil || len(h.s.media.pending) != 0 {
		t.Fatal("invalid event affected call state")
	}
}

func TestLiveFailureReleasesResources(t *testing.T) {
	for _, cause := range []string{"key", "no relay", "timeout", "oversize signal", "start", "signal", "mute", "tdlib", "overflow", "session closed"} {
		t.Run(cause, func(t *testing.T) {
			h := fakeCall(t)
			h.dial()
			h.identify(17)
			e := h.engine
			failure := errors.New("secret-test")
			state := readyState()
			switch cause {
			case "key":
				state["encryption_key"] = []byte{1}
			case "no relay":
				state["servers"] = state["servers"].([]response)[1:]
			case "start":
				e.startErr = failure
			case "timeout":
				h.s.media.current.began = time.Now().Add(-2 * time.Minute)
			case "oversize signal":
				h.signal(17, make([]byte, 65537))
			}
			if cause != "timeout" && cause != "oversize signal" {
				h.update(liveUpdate(17, true, false, state))
			}
			switch cause {
			case "signal":
				e.signalErr = failure
				h.signal(17, []byte{1})
			case "mute":
				e.emit(mediaEvent{State: "connected"})
				e.muteErr = failure
				h.command("mute", response{"enabled": true}, "service")
			case "tdlib":
				h.update(response{"@type": "error", "@extra": "egk-signal:" + liveTicket, "message": "secret-test"})
			case "overflow":
				for range 65 {
					e.emit(mediaEvent{Signal: []byte{42}})
				}
			case "session closed":
				h.td.events = append(h.td.events, json.RawMessage(`{"@client_id":42,"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateClosed"}}`))
				h.s.receive(0)
				h.command("poll", nil, "offline")
			}
			if cause != "session closed" {
				r := h.command("poll", nil, "failed")
				if r["muted"] != true || r["media_started"] != false {
					t.Fatal("media remained active after failure")
				}
				h.query("discardCall")
			}
			if e.closes != 1 || len(h.td.queries) != 0 || !allCallBytesCleared(e.config.Key) || !allCallBytesCleared(e.lastSignal) {
				t.Fatal("unexpected media or signalling resources after failure")
			}
		})
	}
}
