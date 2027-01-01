package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"math"
	"strings"
	"testing"
	"time"

	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type simulatedVoice struct {
	target                    types.JID
	group                     types.JID
	groupTargets              []string
	phase                     string
	frames                    *voicePCM
	prepared, answered, dials int
	stops                     []bool
	during                    func()
	answerFailed              bool
}

func (v *simulatedVoice) dialGroup(_ context.Context, group types.JID, targets []string, check func() bool) voiceLink {
	if v.during != nil {
		v.during()
	}
	if !check() {
		return nil
	}
	v.group, v.groupTargets = group, targets
	return v
}

func (v *simulatedVoice) dial(_ context.Context, peer types.JID) voiceLink {
	v.dials++
	v.target = peer
	if v.during != nil {
		v.during()
	}
	return v
}
func (v *simulatedVoice) supports(*events.CallOffer) bool { return true }
func (v *simulatedVoice) prepare(*events.CallOffer) voiceLink {
	v.prepared++
	if v.during != nil {
		v.during()
	}
	return v
}
func (v *simulatedVoice) answer() bool       { v.answered++; return !v.answerFailed }
func (v *simulatedVoice) attach(p *voicePCM) { v.frames = p }
func (v *simulatedVoice) state() string      { return v.phase }
func (v *simulatedVoice) stop(h bool)        { v.stops = append(v.stops, h) }

func voiceFixture(t *testing.T) (*server, *simulatedVoice, request, types.BasicCallMeta, *[]response) {
	t.Helper()
	srv, m, events := callFixture(t)
	s := srv.active
	s.account = strings.Repeat("a", 32)
	v := &simulatedVoice{phase: "ringing"}
	s.voice.engine = v
	chat := s.book.ensure(m.CallCreator, 1)
	chat.Title = "Peer"
	t.Cleanup(func() { s.resetCalls() })
	return srv, v, request{Op: "voice_call", Action: "dial", Ticket: strings.Repeat("1", 32), Account: s.account, Chat: chat.ID}, m, events
}

func TestVoiceLaneIsBoundToOneWhatsAppCall(t *testing.T) {
	srv, v, q, _, _ := voiceFixture(t)
	if srv.execute(q)["voice_lane"] != true {
		t.Fatal("voice lane not enabled")
	}
	poll := `{"op":"voice_call","account":"` + q.Account + `","ticket":"` + q.Ticket + `","action":"poll"}`
	for i, line := range []string{poll, strings.Replace(poll, q.Account, strings.Repeat("b", 32), 1),
		strings.Replace(poll, q.Ticket, strings.Repeat("2", 32), 1), `{"op":"hello"}`} {
		var output bytes.Buffer
		stream := srv.channel.Split(strings.NewReader("~1:"+line+"\n"), &output)
		normal, err := io.ReadAll(stream)
		stream.Close()
		var reply response
		if err != nil || len(normal) > 0 || json.Unmarshal(output.Bytes(), &reply) != nil || reply["ok"] != (i == 0) || v.dials != 1 {
			t.Fatalf("unexpected dispatch at %d", i)
		}
	}
}

func TestVoiceOnlyProtocol(t *testing.T) {
	srv, voice, q, _, _ := voiceFixture(t)
	hello := srv.execute(request{Op: "hello"})
	if hello["voice_call"] != voiceCodec || hello["video_call"] != nil || hello["native_mac_video"] != nil {
		t.Fatal("wrong media capabilities")
	}
	if srv.execute(request{Op: "video_codec", Action: "enable"})["ok"] == true {
		t.Fatal("codec command accepted")
	}
	for _, action := range []string{"dial_video", "accept_video", "camera", "cameras", "camera_result", "camera_cancel"} {
		old := q
		old.Action = action
		if action == "accept_video" {
			old.ID = strings.Repeat("3", 32)
		}
		if srv.execute(old)["error"] != "format" || voice.dials != 0 || voice.prepared != 0 {
			t.Fatalf("unexpected media action %s", action)
		}
	}
	for _, field := range []string{`"index":0`, `"camera_list":"old"`} {
		if _, ok := parseRequest([]byte(`{"op":"voice_call",` + field + `}`)); ok {
			t.Fatalf("accepted obsolete media field %s", field)
		}
	}
}

func TestVoiceNoticeNeedsMatchingAudioOffer(t *testing.T) {
	for _, scenario := range []string{"match", "video_notice", "video_offer", "media_conflict", "earlier", "expired", "other_creator", "other_account", "locked", "ended"} {
		t.Run(scenario, func(t *testing.T) {
			srv, link, q, m, out := voiceFixture(t)
			s := srv.active
			start := m.Timestamp
			media := "audio"
			if scenario == "video_notice" {
				media = "video"
			}
			s.callEvent(&events.CallOfferNotice{BasicCallMeta: m, Media: media}, start)
			if len(*out) != 1 || (*out)[0]["voice"] != nil || (*out)[0]["rejectable"] != false {
				t.Fatal("notice became actionable without an offer")
			}
			q.Action, q.ID = "accept", (*out)[0]["id"].(string)
			if srv.execute(q)["ok"] == true || link.prepared != 0 {
				t.Fatal("accepted a notice")
			}
			now := start.Add(time.Second)
			m.Timestamp = now
			data := &waBinary.Node{Tag: "offer", Content: []waBinary.Node{{Tag: "audio"}}}
			switch scenario {
			case "video_offer":
				data.Content = []waBinary.Node{{Tag: "audio"}, {Tag: "video"}}
			case "media_conflict":
				data.Attrs = waBinary.Attrs{"media": "video"}
			case "earlier":
				m.Timestamp = start.Add(-time.Second)
			case "expired":
				now = start.Add(ringLifetime)
				m.Timestamp = now
			case "other_creator":
				m.CallCreator = types.NewJID("555", types.HiddenUserServer)
				m.From = m.CallCreator
			case "other_account":
				s.account = strings.Repeat("b", 32)
			case "locked":
				s.book.locked[m.CallCreator] = true
			case "ended":
				s.callEvent(&events.CallTerminate{BasicCallMeta: m}, now)
			}
			offer := &events.CallOffer{BasicCallMeta: m, Data: data}
			s.callEvent(offer, now)
			s.callEvent(offer, now)
			if scenario != "match" {
				for _, event := range *out {
					if event["answerable_video"] != nil || event["voice"] != nil || event["id"] != q.ID {
						t.Fatal("unrelated offer became actionable")
					}
				}
				return
			}
			if len(*out) != 2 || (*out)[1]["id"] != q.ID || (*out)[1]["time"] != start.Unix() ||
				(*out)[1]["voice"] != true || (*out)[1]["rejectable"] != true || link.answered != 0 {
				t.Fatal("offer did not update the existing notice")
			}
			if srv.execute(q)["ok"] != true || link.answered != 1 {
				t.Fatal("could not answer the upgraded audio offer")
			}
		})
	}
}

func TestVoiceBindingAndFrames(t *testing.T) {
	srv, v, q, m, _ := voiceFixture(t)
	bad := q
	bad.Chat = "123456789@lid"
	if srv.execute(bad)["ok"] == true || v.dials != 0 {
		t.Fatal("unbound recipient")
	}
	bad = q
	bad.Text = "no"
	if srv.execute(bad)["error"] != "format" {
		t.Fatal("extra payload")
	}
	bad = q
	bad.Account = strings.Repeat("b", 32)
	if srv.execute(bad)["ok"] == true || v.dials != 0 {
		t.Fatal("wrong account")
	}
	if r := srv.execute(q); r["state"] != "ringing" || v.target != m.CallCreator || v.dials != 1 {
		t.Fatal(r)
	}
	if srv.execute(q)["error"] != "busy" || v.dials != 1 {
		t.Fatal("second call")
	}
	q.Chat = ""
	q.Action = "audio"
	raw := documentBytes{0}
	q.Audio = &raw
	if srv.execute(q)["error"] != "format" {
		t.Fatal("invalid PCM")
	}
	raw = make(documentBytes, pcmBytes)
	for i := 1; i < pcmBytes; i += 2 {
		raw[i] = 64
	}
	if srv.execute(q)["state"] != "ringing" || v.frames.tx.n != 0 {
		t.Fatal("early audio")
	}
	v.phase = "connected"
	remote := make([]float32, voiceFrame)
	for i := range remote {
		remote[i] = -0.5
	}
	if v.frames.WriteFrame(remote) != nil {
		t.Fatal("inbound audio")
	}
	for i := 0; i < 3; i++ {
		r := srv.execute(q)
		pcm, ok := r["audio"].([]byte)
		if !ok || len(pcm) != pcmBytes || pcm[pcmBytes-1] != 192 {
			t.Fatal("missing response")
		}
	}
	f, err := v.frames.ReadFrame()
	if err != nil || len(f) != 960 || math.Abs(float64(f[900])-0.5) > 0.001 {
		t.Fatal("resampling failed")
	}
	srv.execute(q)
	q.Audio = nil
	srv.execute(q)
	f, _ = v.frames.ReadFrame()
	for _, v := range f {
		if v != 0 {
			t.Fatal("old voice survived mute")
		}
	}
	q.Action = "end"
	bad = q
	bad.Ticket = strings.Repeat("2", 32)
	if srv.execute(bad)["ok"] == true || len(v.stops) != 0 {
		t.Fatal("foreign ticket ended call")
	}
	if srv.execute(q)["state"] != "ended" || len(v.stops) != 1 || !v.stops[0] {
		t.Fatal("hangup failed")
	}
	if _, err := v.frames.ReadFrame(); err != io.EOF {
		t.Fatal("open after hangup")
	}
	if err := v.frames.WriteFrame(remote); err == nil {
		t.Fatal("inbound after hangup")
	}
}

func TestVoiceOnlyExplicitPrivateAcceptance(t *testing.T) {
	for _, timing := range []string{"before", "during", "normal", "video", "expired"} {
		t.Run(timing, func(t *testing.T) {
			srv, v, q, m, frames := voiceFixture(t)
			s := srv.active
			data := &waBinary.Node{Tag: "offer"}
			if timing == "video" {
				data.Content = []waBinary.Node{{Tag: "video"}}
			}
			s.callEvent(&events.CallOffer{BasicCallMeta: m, Data: data}, time.Now())
			if len(*frames) != 1 || v.prepared != 0 || v.answered != 0 {
				t.Fatal("unexpected automatic acceptance")
			}
			q.Action = "accept"
			q.ID = (*frames)[0]["id"].(string)
			other := q
			other.Chat = "another"
			if srv.execute(other)["ok"] == true || v.prepared != 0 {
				t.Fatal("wrong thread")
			}
			elsewhere := func() { s.callEvent(&events.CallAccept{BasicCallMeta: m}, time.Now()) }
			switch timing {
			case "before":
				elsewhere()
			case "during":
				v.during = elsewhere
			case "expired":
				s.calls.offers[m.CallID].start = time.Now().Add(-2 * ringLifetime)
			}
			r := srv.execute(q)
			if timing != "normal" {
				if r["ok"] == true || v.answered != 0 {
					t.Fatal("invalid answer")
				}
				return
			}
			if r["ok"] != true || v.answered != 1 || v.prepared != 1 {
				t.Fatal("expected one answer", r)
			}
			if srv.execute(q)["ok"] == true || v.answered != 1 {
				t.Fatal("duplicate answer")
			}
			s.resetCalls()
			if len(v.stops) != 1 || v.stops[0] {
				t.Fatal("disconnect must release locally")
			}
			if srv.execute(q)["ok"] == true {
				t.Fatal("replayed invitation")
			}
		})
	}
}

func TestVoiceAnswerFailureEndsRingingOnce(t *testing.T) {
	srv, v, q, m, frames := voiceFixture(t)
	s := srv.active
	s.callEvent(&events.CallOffer{BasicCallMeta: m, Data: &waBinary.Node{Tag: "offer"}}, time.Now())
	q.Action, q.ID = "accept", (*frames)[0]["id"].(string)
	s.book.locked[m.CallCreator] = true
	if srv.execute(q)["ok"] == true || v.prepared != 0 {
		t.Fatal("prepared a locked chat")
	}
	delete(s.book.locked, m.CallCreator)
	v.answerFailed = true
	if srv.execute(q)["ok"] == true || v.answered != 1 || len(*frames) != 2 || (*frames)[1]["state"] != "ended" {
		t.Fatal("failed answer left the invitation ringing")
	}
	if srv.execute(q)["ok"] == true || v.prepared != 1 || len(*frames) != 2 {
		t.Fatal("replayed failed answer")
	}
}

func TestVoiceLeaseAndConcurrentDisconnect(t *testing.T) {
	srv, v, q, _, _ := voiceFixture(t)
	s := srv.active
	v.during = s.resetCalls
	if srv.execute(q)["ok"] == true || len(v.stops) != 1 {
		t.Fatal("disconnected dial remained open")
	}
	v.during = nil
	q.Ticket = strings.Repeat("3", 32)
	if srv.execute(q)["ok"] != true {
		t.Fatal("redial")
	}
	a := s.voice.active
	a.alive = time.Now().Add(-2 * voiceLease)
	s.voice.checkLease(a)
	if len(v.stops) != 2 || !v.stops[1] {
		t.Fatal("missed lease")
	}
	q.Ticket = strings.Repeat("4", 32)
	if srv.execute(q)["ok"] != true {
		t.Fatal("redial after timeout")
	}
	s.voice.checkLease(a)
	if s.voice.active == nil || len(v.stops) != 2 {
		t.Fatal("old lease interrupted new call")
	}
}

func TestVoiceFrameLimit(t *testing.T) {
	p := new(voicePCM)
	samples := make([]float32, voiceBlock*12)
	for i := range samples {
		samples[i] = float32(i) / float32(len(samples))
	}
	if p.WriteFrame(samples) != nil || p.rx.n != queueSize || p.rx.samples[0] != 0.5 {
		t.Fatal("old audio retained")
	}
	p.Close()
	if p.rx.n != 0 || p.rx.samples[0] != 0 || p.previous != 0 {
		t.Fatal("buffer not cleared")
	}
}
