package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

type fakeGroupEngine struct {
	*testCallEngine
	peer       int64
	offer      string
	answer     string
	speaking   bool
	lastPart   broadcastPart
	segment    []byte
	connectErr error
}

func (e *fakeGroupEngine) PrepareGroup(peer int64, emit func(mediaEvent)) (string, error) {
	e.peer, e.emit = peer, emit
	return e.offer, e.startErr
}

func (e *fakeGroupEngine) ConnectGroup(data string) error {
	e.answer = data
	return e.connectErr
}

func (e *fakeGroupEngine) Audio(pcm []byte) ([]byte, error) {
	e.speaking = len(pcm) != 0
	return bytes.Repeat([]byte{7}, pcmBytes), nil
}

func fakeRoom(t *testing.T) (*callFixture, *fakeGroupEngine) {
	h := fakeCall(t)
	e := &fakeGroupEngine{testCallEngine: h.engine, offer: `{"ssrc":-34,"pwd":"secret-test"}`}
	h.s.media.open = func(string) (mediaEngine, error) {
		h.opens++
		return e, nil
	}
	return h, e
}

func roomCommand() response {
	return response{"peer": -123, "id": 52, "microphone": true, "pcm": true, "video": false}
}

func roomChat() response {
	return response{"@type": "chat", "id": -123, "type": response{"@type": "chatTypeSupergroup"},
		"video_chat": response{"@type": "videoChat", "group_call_id": 52}}
}

func roomCall() response {
	return response{"@type": "groupCall", "id": 52, "is_active": true, "is_video_chat": true}
}

func (h *callFixture) prepareChannel() {
	h.t.Helper()
	q := roomCommand()
	q["channel"] = true
	if h.command("join", q, "connecting")["listen_only"] != true {
		h.t.Fatal("channel capture was enabled before verification")
	}
	chat := roomChat()
	chat["type"].(response)["is_channel"] = true
	h.groupReply("getChat", chat)
}

func TestVoiceChatChannelAndModerator(t *testing.T) {
	h, e := fakeRoom(t)
	h.prepareChannel()
	info := roomCall()
	info["can_be_managed"] = true
	h.groupReply("getGroupCall", info)
	q := h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
	if q["join_parameters"].(map[string]any)["is_muted"] != true {
		t.Fatal("joined a channel as speaker")
	}
	e.emit(mediaEvent{State: "connected"})
	audio := response{"audio": bytes.Repeat([]byte{1}, pcmBytes)}
	if h.command("audio", audio, "connected")["listen_only"] != true || e.speaking {
		t.Fatal("a listener forwarded microphone data")
	}
	raise := response{"enabled": true}
	h.command("raise_hand", raise, "unsupported")
	self := response{"@type": "updateGroupCallParticipant", "group_call_id": 52, "participant": response{
		"participant_id": response{"@type": "messageSenderUser", "user_id": 42}, "audio_source_id": -34,
		"is_current_user": true, "can_unmute_self": false, "is_muted_for_all_users": true}}
	h.update(self)
	if h.command("raise_hand", raise, "connected")["hand_raised"] != false {
		t.Fatal("hand raised before approval")
	}
	h.command("raise_hand", raise, "busy")
	hand := h.query("toggleGroupCallParticipantIsHandRaised")
	if hand["group_call_id"] != float64(52) || hand["is_hand_raised"] != true ||
		hand["participant_id"].(map[string]any)["user_id"] != float64(42) {
		t.Fatal("wrong listener target")
	}
	h.update(response{"@type": "ok", "@extra": hand["@extra"]})
	if h.command("poll", nil, "connected")["hand_raised"] != true {
		t.Fatal("missing hand status")
	}
	h.command("raise_hand", response{"enabled": false}, "connected")
	lower := h.query("toggleGroupCallParticipantIsHandRaised")
	self["participant"].(response)["can_unmute_self"] = true
	h.update(self)
	h.update(response{"@type": "ok", "@extra": lower["@extra"]})
	r := h.command("audio", audio, "connected")
	if _, ok := r["hand_raised"]; ok || e.speaking || r["listen_only"] != true {
		t.Fatal("late hand update interfered with moderator permission")
	}
	if h.command("audio", nil, "connected")["listen_only"] != false || e.speaking {
		t.Fatal("permission must allow, but never start, local capture")
	}
	h.command("audio", audio, "connected")
	if e.speaking {
		t.Fatal("unconfirmed speech")
	}
	h.groupReply("toggleGroupCallParticipantIsMuted", response{"@type": "ok"})
	h.command("audio", audio, "connected")
	if !e.speaking {
		t.Fatal("user could not speak after approval")
	}
}

func TestVoiceChatChannelRefusesMismatchAndRTMP(t *testing.T) {
	h, _ := fakeRoom(t)
	q := roomCommand()
	q["channel"] = true
	h.command("join", q, "connecting")
	h.groupReply("getChat", roomChat())
	h.command("poll", nil, "failed")
	h, e := fakeRoom(t)
	h.prepareChannel()
	info := roomCall()
	info["is_rtmp_stream"] = true
	h.groupReply("getGroupCall", info)
	h.command("poll", nil, "failed")
	if e.peer != 0 || len(h.td.queries) != 0 {
		t.Fatal("RTMP should be rejected before negotiation")
	}
}

func TestVoiceChatHandWaitsForConfirmation(t *testing.T) {
	for _, result := range []string{"ok", "error", "corrected"} {
		for _, raised := range []bool{true, false} {
			h, e := fakeRoom(t)
			h.prepareChannel()
			h.groupReply("getGroupCall", roomCall())
			h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
			e.emit(mediaEvent{State: "connected"})
			p := response{"participant_id": response{"@type": "messageSenderUser", "user_id": 42}, "audio_source_id": -34,
				"is_current_user": true, "is_muted_for_all_users": true, "is_hand_raised": !raised}
			self := response{"@type": "updateGroupCallParticipant", "group_call_id": 52, "participant": p}
			h.update(self)
			h.command("raise_hand", response{"enabled": raised}, "connected")
			q := h.query("toggleGroupCallParticipantIsHandRaised")
			h.update(self)
			p["is_hand_raised"] = raised
			h.update(self)
			if h.command("poll", nil, "connected")["hand_raised"] != !raised {
				t.Fatalf("published an unconfirmed hand state for %t", raised)
			}
			h.command("raise_hand", response{"enabled": raised}, "busy")
			ack, expected := result, !raised
			if result == "ok" {
				expected = raised
			}
			if result == "corrected" {
				p["is_hand_raised"] = !raised
				h.update(self)
				ack = "ok"
			}
			h.update(response{"@type": ack, "@extra": q["@extra"]})
			if h.command("poll", nil, "connected")["hand_raised"] != expected {
				t.Fatalf("incorrect hand state for %t after %s", raised, result)
			}
		}
	}
}

func (h *callFixture) groupReply(name string, reply response) response {
	h.t.Helper()
	query := h.query(name)
	if query["@extra"] != "egk-group:"+name+":"+liveTicket {
		h.t.Fatal("wrong group request tag")
	}
	if name == "getChat" && query["chat_id"] != float64(-123) || name != "getChat" && query["group_call_id"] != float64(52) {
		h.t.Fatal("wrong call target")
	}
	reply["@extra"] = query["@extra"]
	h.update(reply)
	return query
}

func (h *callFixture) prepareJoin(info response) {
	h.t.Helper()
	if h.command("join", roomCommand(), "connecting")["listen_only"] != false {
		h.t.Fatal("missing initial permission state")
	}
	h.groupReply("getChat", roomChat())
	h.groupReply("getGroupCall", info)
}

func (h *callFixture) selfUpdate(source int32, muted bool) {
	h.update(response{"@type": "updateGroupCallParticipant", "group_call_id": 52, "participant": response{
		"is_current_user": true, "audio_source_id": source, "is_muted_for_all_users": muted}})
}

func TestVoiceChatJoinAudioAndLeave(t *testing.T) {
	h, e := fakeRoom(t)
	h.prepareJoin(roomCall())
	if e.peer != -123 || e.starts != 0 || e.answer != "" {
		t.Fatal("sent a private call, enumerated a device, or connected before the group response")
	}
	e.emit(mediaEvent{State: "connected"})
	h.command("poll", nil, "connecting")
	q := h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
	offer := q["join_parameters"].(map[string]any)
	if q["participant_id"] != nil || q["invite_hash"] != "" || offer["@type"] != "groupCallJoinParameters" ||
		offer["audio_source_id"] != float64(-34) || offer["payload"] != e.offer || offer["is_muted"] != false ||
		offer["is_my_video_enabled"] != false || e.answer != "secret-test" {
		t.Fatal("wrong group negotiation")
	}
	h.command("poll", nil, "connecting")
	e.emit(mediaEvent{State: "connected"})
	r := h.command("poll", nil, "connected")
	if r["listen_only"] != false || r["media_started"] != true || r["camera"] != nil {
		t.Fatal("unexpected media state")
	}
	h.command("camera", response{"index": 0}, "unsupported")
	h.command("cameras", response{"enabled": true}, "unsupported")
	h.command("join", roomCommand(), "busy")
	h.signal(52, []byte("private"))
	signal := []byte("private")
	e.emit(mediaEvent{Signal: signal})
	h.command("poll", nil, "connected")
	if len(h.td.queries) != 0 || len(e.signals) != 0 || !allCallBytesCleared(signal) {
		t.Fatal("group and private signal paths crossed")
	}
	fields := response{"audio": bytes.Repeat([]byte{1}, pcmBytes)}
	h.selfUpdate(5, true)
	h.command("audio", fields, "connected")
	if !e.speaking {
		t.Fatal("unrelated source muted voice")
	}
	h.selfUpdate(-34, true)
	r = h.command("audio", fields, "connected")
	if e.speaking || r["listen_only"] != true || len(r["audio"].([]byte)) != pcmBytes {
		t.Fatal("moderator mute must block capture and retain playback")
	}
	h.selfUpdate(-34, false)
	h.selfUpdate(-34, true)
	h.selfUpdate(-34, false)
	if h.command("audio", fields, "connected")["listen_only"] != true || e.speaking {
		t.Fatal("rapid permission changes hid a mute")
	}
	if h.command("audio", nil, "connected")["listen_only"] != false || e.speaking {
		t.Fatal("unblocking must not turn on the microphone")
	}
	h.command("audio", fields, "connected")
	if !e.speaking {
		t.Fatal("failed to restore deliberate audio")
	}
	h.command("end", nil, "ended")
	if q := h.query("leaveGroupCall"); q["group_call_id"] != float64(52) || e.closes != 1 {
		t.Fatal("wrong group left")
	}
	h.command("end", nil, "ended")
	if len(h.td.queries) != 0 || e.closes != 1 {
		t.Fatal("duplicate leave")
	}
}

func TestVoiceChatRejectsUnboundTargetsAndUnsupportedModes(t *testing.T) {
	h, _ := fakeRoom(t)
	for _, bad := range []response{{"peer": 1}, {"peer": 0}, {"peer": -1 << 53}, {"id": 0}, {"id": -1}, {"pcm": false}, {"microphone": false}, {"video": true}} {
		query := roomCommand()
		for k, v := range bad {
			query[k] = v
		}
		h.command("join", query, "denied")
	}
	for _, kind := range []string{"joinGroupCall", "joinVideoChat", "createVideoChat", "createGroupCall", "joinLiveStory", "getChat",
		"toggleGroupCallParticipantIsHandRaised", "toggleGroupCallParticipantIsMuted", "getGroupCallStreamSegment", "leaveGroupCall"} {
		raw, _ := json.Marshal(response{"@type": kind, "@extra": "egk-group:getChat:" + liveTicket})
		if h.s.handle(request{Op: "send", Query: raw})["error"] != "denied" {
			t.Fatal("unexpected general pipe access")
		}
		if kind != "getChat" {
			raw, _ = json.Marshal(response{"@type": kind})
			if h.s.handle(request{Op: "send", Query: raw})["error"] != "denied" {
				t.Fatal("unverified group command")
			}
		}
	}
	if len(h.td.queries) != 0 || h.opens != 0 {
		t.Fatal("invalid group target reached TDLib or native code")
	}
	h = fakeCall(t)
	h.command("join", roomCommand(), "unsupported")
	if h.engine.closes != 1 || len(h.td.queries) != 0 {
		t.Fatal("private engine was used for a group")
	}
	for _, modify := range []func(response){
		func(r response) { r["id"] = -456 },
		func(r response) { r["type"] = response{"@type": "chatTypePrivate"} },
		func(r response) { r["type"] = response{"@type": "chatTypeSupergroup", "is_channel": true} },
		func(r response) { r["video_chat"] = nil },
		func(r response) { r["video_chat"].(response)["group_call_id"] = 53 },
		func(r response) {
			r["video_chat"].(response)["default_participant_id"] = response{"@type": "messageSenderChat"}
		},
	} {
		h, e := fakeRoom(t)
		h.command("join", roomCommand(), "connecting")
		chat := roomChat()
		modify(chat)
		h.groupReply("getChat", chat)
		h.command("poll", nil, "failed")
		if len(h.td.queries) != 0 || e.peer != 0 || e.closes != 1 {
			t.Fatal("wrong group reached negotiation")
		}
	}
	for _, bad := range []response{{"@type": "error"}, {"id": 88}, {"is_active": false}, {"is_video_chat": false}, {"is_live_story": true},
		{"is_rtmp_stream": true}, {"scheduled_start_date": 123}, {"is_joined": true}, {"need_rejoin": true}} {
		h, e := fakeRoom(t)
		info := roomCall()
		for k, v := range bad {
			info[k] = v
		}
		h.prepareJoin(info)
		h.command("poll", nil, "failed")
		if len(h.td.queries) != 0 || e.peer != 0 || e.closes != 1 {
			t.Fatal("unsupported group reached negotiation")
		}
	}
}

func TestVoiceChatWaitsForPermissionToSpeak(t *testing.T) {
	for _, result := range []string{"ok", "error", "delayed", "corrected"} {
		h, e := fakeRoom(t)
		info := roomCall()
		info["mute_new_participants"] = true
		h.prepareJoin(info)
		h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
		e.emit(mediaEvent{State: "connected"})
		h.command("poll", nil, "connected")
		p := response{"participant_id": response{"@type": "messageSenderUser", "user_id": 42}, "audio_source_id": -34,
			"is_current_user": true, "can_unmute_self": true, "is_muted_for_all_users": true}
		self := response{"@type": "updateGroupCallParticipant", "group_call_id": 52, "participant": p}
		h.update(self)
		h.command("audio", nil, "connected")
		if h.command("audio", nil, "connected")["listen_only"] != false || len(h.td.queries) != 0 {
			t.Fatal("permission alone must not request microphone access")
		}
		fields := response{"audio": bytes.Repeat([]byte{1}, pcmBytes)}
		h.command("audio", fields, "connected")
		p["is_muted_for_all_users"], p["can_unmute_self"] = false, false
		h.update(self)
		h.command("audio", fields, "connected")
		if e.speaking || len(h.td.queries) != 1 {
			t.Fatal("audio or repeated requests before unmute acknowledgement")
		}
		ack := result
		if result == "corrected" {
			p["is_muted_for_all_users"], p["can_unmute_self"] = true, true
			h.update(self)
			ack = "ok"
		}
		if result == "delayed" {
			h.s.media.current.group.unmuteAt = time.Now().Add(-10 * time.Second)
			if h.command("audio", fields, "connected")["listen_only"] != true || e.speaking {
				t.Fatal("unconfirmed unmute kept capture open")
			}
			ack = "ok"
		}
		q := h.groupReply("toggleGroupCallParticipantIsMuted", response{"@type": ack})
		if q["is_muted"] != false || q["participant_id"].(map[string]any)["user_id"] != float64(42) {
			t.Fatal("wrong mute request")
		}
		reply := h.command("audio", fields, "connected")
		if e.speaking != (result == "ok") || reply["listen_only"] != (result != "ok") {
			t.Fatal("server response ignored")
		}
		if result == "corrected" {
			h.command("audio", nil, "connected")
			h.command("audio", fields, "connected")
			next := h.query("toggleGroupCallParticipantIsMuted")
			if e.speaking || next["@extra"] == q["@extra"] {
				t.Fatal("a corrected mute must require a fresh acknowledgement")
			}
			h.update(response{"@type": "ok", "@extra": next["@extra"]})
			h.command("audio", fields, "connected")
			if !e.speaking {
				t.Fatal("could not unmute after a correction")
			}
		}
	}
}

func TestVoiceChatModeratorRevocationInvalidatesInFlightUnmute(t *testing.T) {
	h, e := fakeRoom(t)
	h.prepareChannel()
	h.groupReply("getGroupCall", roomCall())
	h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
	e.emit(mediaEvent{State: "connected"})
	p := response{"participant_id": response{"@type": "messageSenderUser", "user_id": 42}, "audio_source_id": -34,
		"is_current_user": true, "can_unmute_self": true, "is_muted_for_all_users": true, "order": "1"}
	self := response{"@type": "updateGroupCallParticipant", "group_call_id": 52, "participant": p}
	audio := response{"audio": make([]byte, pcmBytes)}
	request := func() response {
		h.update(self)
		h.command("poll", nil, "connected")
		h.command("audio", audio, "connected")
		return h.query("toggleGroupCallParticipantIsMuted")
	}
	first := request()
	p["order"] = ""
	h.update(self)
	p["order"] = "2"
	second := request()
	h.update(response{"@type": "ok", "@extra": first["@extra"]})
	h.command("audio", audio, "connected")
	if e.speaking || first["@extra"] == second["@extra"] {
		t.Fatal("late acknowledgement unlocked another speaker grant")
	}
	h.update(response{"@type": "ok", "@extra": second["@extra"]})
	h.command("audio", audio, "connected")
	if !e.speaking {
		t.Fatal("fresh acknowledgement was ignored")
	}
}

func TestVoiceChatNegotiationErrorsAndCancellation(t *testing.T) {
	for _, offer := range []string{"", `{"ssrc":0}`, `{"ssrc":2147483648}`, strings.Repeat("X", 65537)} {
		h, e := fakeRoom(t)
		e.offer = offer
		h.prepareJoin(roomCall())
		h.command("poll", nil, "failed")
		if len(h.td.queries) != 0 || e.closes != 1 {
			t.Fatal("invalid offer passed to Telegram")
		}
	}
	h, e := fakeRoom(t)
	h.command("join", roomCommand(), "connecting")
	h.command("end", nil, "ended")
	h.groupReply("getChat", roomChat())
	if len(h.td.queries) != 0 || e.peer != 0 {
		t.Fatal("cancelled join proceeded")
	}
	h, e = fakeRoom(t)
	h.prepareJoin(roomCall())
	h.command("end", nil, "ended")
	h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
	h.query("leaveGroupCall")
	if len(h.td.queries) != 0 || e.answer != "" || e.closes != 1 {
		t.Fatal("late join restarted cancelled audio")
	}
	h, e = fakeRoom(t)
	h.prepareJoin(roomCall())
	h.groupReply("joinVideoChat", response{"@type": "error", "message": "secret-test"})
	h.command("poll", nil, "failed")
	if len(h.td.queries) != 0 || e.answer != "" || e.closes != 1 {
		t.Fatal("rejected join started audio")
	}
	h, e = fakeRoom(t)
	e.connectErr = errors.New("mock")
	h.prepareJoin(roomCall())
	h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
	h.command("poll", nil, "failed")
	h.query("leaveGroupCall")
	if e.closes != 1 {
		t.Fatal("failed media not closed")
	}
}

func TestVoiceChatListenerLeaseAndRemoteHangup(t *testing.T) {
	for _, reason := range []string{"lease", "rejoin", "left", "moved"} {
		t.Run(reason, func(t *testing.T) {
			h, e := fakeRoom(t)
			info := roomCall()
			info["mute_new_participants"] = true
			h.prepareJoin(info)
			q := h.groupReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
			if q["join_parameters"].(map[string]any)["is_muted"] != true {
				t.Fatal("listener joined unmuted")
			}
			e.emit(mediaEvent{State: "connected"})
			if h.command("audio", response{"audio": bytes.Repeat([]byte{1}, pcmBytes)}, "connected")["listen_only"] != true || e.speaking {
				t.Fatal("listener speech was forwarded")
			}
			status := "failed"
			switch reason {
			case "lease":
				h.s.media.current.lastControl = time.Now().Add(-2 * mediaLease)
			case "rejoin", "left":
				info["need_rejoin"] = reason == "rejoin"
				if reason == "left" {
					status = "ended"
				}
				h.update(response{"@type": "updateGroupCall", "group_call": info})
			case "moved":
				status = "ended"
				raw := json.RawMessage(`{"@client_id":42,"@type":"updateChatVideoChat","chat_id":-123,"video_chat":{"@type":"videoChat","group_call_id":53}}`)
				h.td.events = append(h.td.events, raw)
				if !bytes.Equal(h.s.receive(0)["event"].(json.RawMessage), raw) {
					t.Fatal("chat cache invalidation swallowed")
				}
			}
			h.command("poll", nil, status)
			if reason != "left" {
				h.query("leaveGroupCall")
			}
			if e.closes != 1 || len(h.td.queries) != 0 {
				t.Fatal("unexpected release or rejoin attempt")
			}
		})
	}
}
