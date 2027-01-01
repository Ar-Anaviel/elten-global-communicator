package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestTypingSelectedOnly(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	group := s.book.ensure(types.NewJID("1-2", types.GroupServer), 3)
	peer := s.book.ensure(types.NewJID("333", types.DefaultUserServer), 1)
	now := time.Now()
	a, b := types.NewJID("111", types.DefaultUserServer), types.NewJID("222", types.HiddenUserServer)
	event := &events.ChatPresence{MessageSource: types.MessageSource{Chat: group.chat, IsGroup: true, Sender: a}, State: types.ChatPresenceComposing}
	snapshot := func(id string) []summary {
		return s.book.snapshot("fixture", 10, id)["items"].([]summary)
	}
	check := func(expected bool) {
		t.Helper()
		rows := snapshot(group.ID)
		if rows[0].Typing == nil || *rows[0].Typing != expected || rows[1].Typing != nil || rows[0].Revision != 1 {
			t.Fatal("typing scope")
		}
		data, _ := json.Marshal(rows)
		if strings.Contains(string(data), a.User) || strings.Contains(string(data), b.User) {
			t.Fatal("exposed author")
		}
	}
	s.chatPresence(event, now)
	check(false)
	event.IsFromMe = true
	s.chatPresence(event, now)
	event.IsFromMe = false
	event.Media = types.ChatPresenceMediaAudio
	s.chatPresence(event, now)
	check(false)
	event.Media = types.ChatPresenceMediaText
	s.chatPresence(event, now.Add(-7*time.Second))
	check(false)
	s.event(event)
	check(true)
	event.Sender = b
	s.event(event)
	event.State = types.ChatPresencePaused
	s.event(event)
	check(true)
	event.Sender = a
	s.event(event)
	check(false)
	event.State = types.ChatPresenceComposing
	s.event(event)
	snapshot(peer.ID)
	check(false)
	s.event(event)
	s.book.block(group.chat)
	s.event(event)
	if len(s.book.typing.until) > 0 || len(snapshot(group.ID)) != 1 {
		t.Fatal("locked")
	}
}

func TestTypingSignal(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	thread := s.book.ensure(types.NewJID("123", types.DefaultUserServer), 1)
	req := request{Op: "typing", Chat: thread.ID}
	srv := server{}
	if srv.execute(req)["error"] != "offline" {
		t.Fatal("unexpected online")
	}
	req.Text = "private"
	if srv.execute(req)["error"] != "format" {
		t.Fatal("accepted content")
	}
	req.Text = ""
	var signals []types.ChatPresence
	run := func() response {
		return s.sendTyping(t.Context(), thread, req, func(_ context.Context, id types.JID, state types.ChatPresence, media types.ChatPresenceMedia) error {
			if id != thread.chat || media != types.ChatPresenceMediaText {
				t.Fatal("wrong target")
			}
			signals = append(signals, state)
			return nil
		})
	}
	if run()["ok"] != true {
		t.Fatal("start")
	}
	req.Value = new(false)
	if run()["ok"] != true {
		t.Fatal("stop")
	}
	thread.ReadOnly = true
	if run()["error"] != "readonly" {
		t.Fatal("readonly")
	}
	thread.ReadOnly = false
	s.book.block(thread.chat)
	if run()["error"] != "unavailable" || len(signals) != 2 || signals[0] != types.ChatPresenceComposing || signals[1] != types.ChatPresencePaused {
		t.Fatal(signals)
	}
}

func TestVoiceRecordingSignal(t *testing.T) {
	s := offline(t)
	s.phase, s.account = "ready", strings.Repeat("a", 32)
	thread := s.book.ensure(types.NewJID("123", types.DefaultUserServer), 1)
	req := request{Op: "recording", Chat: thread.ID, Account: s.account, Value: new(true)}
	srv := server{}
	if srv.execute(req)["error"] != "offline" {
		t.Fatal("refused recording request")
	}
	for _, invalid := range []request{
		{Op: req.Op, Chat: req.Chat, Account: req.Account},
		{Op: req.Op, Chat: req.Chat, Value: new(true)},
		{Op: req.Op, Chat: req.Chat, Account: req.Account, Value: new(true), Text: "private"},
	} {
		if srv.execute(invalid)["error"] != "format" {
			t.Fatal("accepted malformed signal")
		}
	}
	sent := 0
	run := func() response {
		return s.sendTyping(t.Context(), thread, req, func(_ context.Context, id types.JID, state types.ChatPresence, media types.ChatPresenceMedia) error {
			sent++
			if id != thread.chat || sent == 1 && (state != types.ChatPresenceComposing || media != types.ChatPresenceMediaAudio) ||
				sent == 2 && state != types.ChatPresencePaused {
				t.Fatal("wrong media or destination")
			}
			return nil
		})
	}
	if run()["ok"] != true {
		t.Fatal("start")
	}
	req.Value = new(false)
	if run()["ok"] != true {
		t.Fatal("stop")
	}
	req.Account = strings.Repeat("b", 32)
	if run()["error"] != "unavailable" || sent != 2 {
		t.Fatal("different account")
	}
}

func TestTypingAndRecordingIndependentGroupMembers(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	thread := s.book.ensure(types.NewJID("1-2", types.GroupServer), 1)
	group := func() summary { return s.book.snapshot("fixture", 1, thread.ID)["items"].([]summary)[0] }
	check := func(typing, recording bool) {
		t.Helper()
		if row := group(); *row.Typing != typing || row.Recording != recording {
			t.Fatal("wrong activity")
		}
	}
	check(false, false)
	a := types.NewJID("111", types.DefaultUserServer)
	ev := &events.ChatPresence{MessageSource: types.MessageSource{Chat: thread.chat, Sender: a, IsGroup: true},
		State: types.ChatPresenceComposing, Media: types.ChatPresenceMediaAudio}
	s.event(ev)
	check(false, true)
	ev.Sender, ev.Media = types.NewJID("222", types.HiddenUserServer), types.ChatPresenceMediaText
	s.event(ev)
	check(true, true)
	ev.Sender = a
	s.event(ev)
	check(true, false)
	ev.Media = types.ChatPresenceMediaAudio
	s.chatPresence(ev, time.Now().Add(-7*time.Second))
	check(true, false)
	s.event(ev)
	ev.State = types.ChatPresencePaused
	s.event(ev)
	check(true, false)
}
