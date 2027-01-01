package main

import (
	"bytes"
	"strings"
	"testing"
	"time"
)

func (e *fakeGroupEngine) BroadcastAudio(part broadcastPart, data []byte) error {
	e.lastPart = part
	e.segment = data
	return nil
}

func streamRequest() mediaEvent {
	now := time.Now().Truncate(time.Second).Add(-2 * time.Second).UnixMilli()
	return mediaEvent{State: "broadcast_part", Part: &broadcastPart{segment: now + 1000, timestamp: now}}
}

func fakeStream(t *testing.T) (*callFixture, *fakeGroupEngine) {
	t.Helper()
	h, e := fakeRoom(t)
	h.prepareChannel()
	h.groupReply("getGroupCall", roomCall())
	h.groupReply("joinVideoChat", response{"@type": "text", "text": `{"stream":true}`})
	e.emit(mediaEvent{State: "connected"})
	req := streamRequest()
	e.emit(req)
	if h.command("poll", nil, "connecting")["listen_only"] != true {
		t.Fatal("segment playback is not a two-way transport")
	}
	q := h.query("getGroupCallStreamSegment")
	if q["group_call_id"] != float64(52) || q["time_offset"] != float64(req.Part.timestamp) ||
		q["channel_id"] != float64(0) || q["scale"] != float64(0) || q["video_quality"] != nil {
		t.Fatal("wrong Telegram stream query")
	}
	data := append([]byte("OggS\x00"), bytes.Repeat([]byte{7}, 32)...)
	h.update(response{"@type": "data", "@extra": q["@extra"], "data": data})
	if e.lastPart != *req.Part || len(e.segment) != len(data) || !allCallBytesCleared(e.segment) {
		t.Fatal("segment was not routed and cleared")
	}
	h.command("poll", nil, "connected")
	return h, e
}

func TestVoiceChatStreamTransport(t *testing.T) {
	for _, invalid := range []string{"", "{}", `{"stream":false}`, `{"stream":true,"rtmp":true}`,
		`{"stream":true,"transport":{}}`, `{"stream":true,"rtmp":false}`, strings.Repeat("X", 257<<10)} {
		if isBroadcast(invalid) {
			t.Fatal("unexpected stream transport")
		}
	}
	h, e := fakeStream(t)
	h.command("request_speaker", nil, "unsupported")
	req := streamRequest()
	e.emit(req)
	h.command("poll", nil, "connected")
	q := h.query("getGroupCallStreamSegment")
	h.update(response{"@type": "error", "message": "TIME_TOO_BIG", "code": 400, "@extra": q["@extra"]})
	if len(e.segment) != 0 {
		t.Fatal("premature audio part not retried")
	}
	e.emit(req)
	h.command("poll", nil, "connected")
	q = h.query("getGroupCallStreamSegment")
	h.command("end", nil, "ended")
	h.query("leaveGroupCall")
	h.update(response{"@type": "data", "data": []byte("secret-test"), "@extra": q["@extra"]})
	if len(e.segment) != 0 || len(h.td.queries) != 0 {
		t.Fatal("late stream response reached the previous listener")
	}
}

func TestVoiceChatStreamRejectsMissingOrUnsafeAudio(t *testing.T) {
	for _, mode := range []string{"invalid", "oversize", "expired", "authorization", "clock"} {
		t.Run(mode, func(t *testing.T) {
			h, e := fakeStream(t)
			switch mode {
			case "expired":
				h.s.media.current.group.stream.lastData = time.Now().Add(-30 * time.Second)
			case "clock":
				e.emit(mediaEvent{State: "broadcast_part", Part: &broadcastPart{segment: 7, timestamp: 1000}})
			default:
				e.emit(streamRequest())
				h.command("poll", nil, "connected")
				q := h.query("getGroupCallStreamSegment")
				reply := response{"@type": "data", "data": []byte("secret-test"), "@extra": q["@extra"]}
				switch mode {
				case "oversize":
					reply["data"] = make([]byte, broadcastBytes+1)
				case "authorization":
					reply = response{"@type": "error", "code": 403, "@extra": q["@extra"]}
				}
				h.update(reply)
			}
			h.command("poll", nil, "failed")
			h.query("leaveGroupCall")
			if e.closes != 1 {
				t.Fatal("failed stream not closed")
			}
		})
	}
}

func TestVoiceChatSpeakerPromotion(t *testing.T) {
	for _, mode := range []string{"success", "revoked", "changed", "still_stream", "cancelled"} {
		t.Run(mode, func(t *testing.T) {
			h, e := fakeStream(t)
			p := response{"participant_id": response{"@type": "messageSenderUser", "user_id": 42}, "audio_source_id": -34,
				"is_current_user": true, "can_unmute_self": true, "is_muted_for_all_users": true}
			self := response{"@type": "updateGroupCallParticipant", "group_call_id": 52, "participant": p}
			h.update(self)
			audio := response{"audio": bytes.Repeat([]byte{2}, pcmBytes)}
			r := h.command("audio", audio, "connected")
			if r["listen_only"] != true || r["can_request_speaker"] != true || e.speaking || len(h.td.queries) != 0 {
				t.Fatal("speaker invitation must leave a listener muted")
			}
			next := &fakeGroupEngine{testCallEngine: &testCallEngine{}, offer: `{"ssrc":57}`}
			h.s.media.open = func(string) (mediaEngine, error) { return next, nil }
			h.command("request_speaker", nil, "connecting")
			if mode == "still_stream" {
				e.emit(streamRequest())
			}
			h.command("request_speaker", nil, "unsupported")
			reply := func(name string, r response) response {
				q := h.query(name)
				r["@extra"] = q["@extra"]
				h.update(r)
				return q
			}
			chat := roomChat()
			chat["type"].(response)["is_channel"] = true
			if mode == "changed" {
				chat["video_chat"].(response)["group_call_id"] = 53
				reply("getChat", chat)
				h.command("poll", nil, "failed")
				h.query("leaveGroupCall")
				return
			}
			reply("getChat", chat)
			var previous response
			if mode == "still_stream" {
				previous = h.query("getGroupCallStreamSegment")
			}
			if mode == "revoked" {
				p["can_unmute_self"] = false
				h.update(self)
			}
			info := roomCall()
			info["is_joined"] = true
			reply("getGroupCall", info)
			if mode == "revoked" {
				if h.command("poll", nil, "connected")["listen_only"] != true || next.peer != 0 || e.closes != 0 {
					t.Fatal("revoked permission triggered a new negotiation")
				}
				return
			}
			if mode == "cancelled" {
				h.command("end", nil, "ended")
			}
			payload := "secret-test"
			if mode == "still_stream" {
				payload = `{"stream":true}`
			}
			q := reply("joinVideoChat", response{"@type": "text", "text": payload})
			if e.closes != 1 || q["join_parameters"].(map[string]any)["is_muted"] != true {
				t.Fatal("promotion must close the first engine and start muted")
			}
			if mode == "cancelled" {
				h.query("leaveGroupCall")
				if next.answer != "" || next.closes != 1 {
					t.Fatal("cancelled promotion resumed")
				}
				return
			}
			e.emit(mediaEvent{State: "failed"})
			next.emit(mediaEvent{State: "connected"})
			p["audio_source_id"] = 57
			h.update(self)
			if mode == "still_stream" {
				next.emit(streamRequest())
				h.command("poll", nil, "connecting")
				current := h.query("getGroupCallStreamSegment")
				if current["@extra"] == previous["@extra"] {
					t.Fatal("two stream generations reused a request identifier")
				}
				h.update(response{"@type": "error", "@extra": previous["@extra"], "code": 403})
				if h.command("poll", nil, "connecting")["listen_only"] != true || next.speaking {
					t.Fatal("server kept listener in segment mode")
				}
				return
			}
			h.command("poll", nil, "connected")
			if h.command("audio", nil, "connected")["listen_only"] != false || next.speaking {
				t.Fatal("new RTC session must await local unmute")
			}
			h.command("audio", audio, "connected")
			if next.speaking {
				t.Fatal("audio sent without server confirmation")
			}
			reply("toggleGroupCallParticipantIsMuted", response{"@type": "ok"})
			h.command("audio", audio, "connected")
			if !next.speaking || len(h.td.queries) != 0 {
				t.Fatal("approved speech did not reach new RTC session")
			}
		})
	}
}
