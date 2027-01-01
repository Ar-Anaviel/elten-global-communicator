package main

import (
	"bytes"
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func callFixture(t *testing.T) (*server, types.BasicCallMeta, *[]response) {
	t.Helper()
	s := offline(t)
	s.phase = "ready"
	var messages []response
	s.calls.setWriter(func(frame response) error {
		messages = append(messages, frame)
		return nil
	})
	s.calls.reject = func(context.Context, types.JID, string) error {
		t.Fatal("unexpected rejection")
		return nil
	}
	peer := types.NewJID("1234", types.HiddenUserServer)
	m := types.BasicCallMeta{CallID: "private-network-id", From: peer, CallCreator: peer, Timestamp: time.Now().Truncate(time.Second)}
	m.From.Device = 3
	return &server{active: s}, m, &messages
}

func TestCallMuteIsOnlySentWhenKnownAndCurrent(t *testing.T) {
	now := time.Now().Truncate(time.Second)
	for _, until := range []int64{0, now.Unix(), -1, now.Unix() + 1} {
		srv, m, frames := callFixture(t)
		m.Timestamp = now
		srv.active.book.ensure(m.CallCreator, 1).muteUntil = until
		srv.active.callEvent(&events.CallOffer{BasicCallMeta: m}, now)
		srv.active.callEvent(&events.CallTerminate{BasicCallMeta: m, Reason: "missed"}, now)
		if len(*frames) != 2 || (*frames)[1]["state"] != "missed" {
			t.Fatal("call history was suppressed")
		}
		for _, frame := range *frames {
			value, present := frame["muted"]
			if present != (until == -1 || until > now.Unix()) || present && value != true {
				t.Fatal("incorrect call mute flag", until, frame)
			}
		}
	}
}

func TestCallOfferAndExplicitRejection(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	m.CallCreatorAlt = types.NewJID("121212121", types.DefaultUserServer)
	thread := s.book.ensure(m.CallCreatorAlt, 1)
	thread.Title = "Ada"
	offer := &events.CallOffer{BasicCallMeta: m, Data: &waBinary.Node{Content: []waBinary.Node{{Tag: "video"}}}}
	s.event(offer)
	s.event(offer)
	s.event(&events.CallPreAccept{BasicCallMeta: m})
	if len(*frames) != 1 {
		t.Fatal("duplicate or missing notification")
	}
	f := (*frames)[0]
	id := f["id"].(string)
	if !callToken.MatchString(id) || f["event"] != "call" || f["state"] != "incoming" || f["video"] != true ||
		f["chat"] != thread.ID || f["name"] != "Ada" || f["rejectable"] != true || f["time"] != m.Timestamp.Unix() {
		t.Fatal(f)
	}
	data, _ := json.Marshal(f)
	if bytes.Contains(data, []byte(m.CallID)) || bytes.Contains(data, []byte(m.CallCreator.String())) {
		t.Fatal("unexpected routing information")
	}
	req := request{Op: "reject_call", ID: id}
	if srv.execute(request{Op: req.Op, ID: m.CallID})["error"] != "format" ||
		srv.execute(request{Op: req.Op, ID: id, Chat: thread.ID})["error"] != "format" ||
		srv.execute(request{Op: req.Op, ID: strings.Repeat("a", 32)})["error"] != "unavailable" {
		t.Fatal("unsafe request accepted")
	}
	count := 0
	s.calls.reject = func(ctx context.Context, jid types.JID, key string) error {
		count++
		if jid != m.CallCreator || key != m.CallID || ctx.Err() != nil {
			t.Fatal("rejection target")
		}
		if count == 1 {
			return whatsmeow.ErrNotConnected
		}
		return nil
	}
	if srv.execute(req)["error"] != "offline" || len(*frames) != 1 || srv.execute(req)["ok"] != true {
		t.Fatal("failed rejection should remain retryable")
	}
	s.event(offer)
	s.event(&events.CallReject{BasicCallMeta: m})
	if srv.execute(req)["error"] != "unavailable" || count != 2 || len(*frames) != 2 ||
		(*frames)[1]["state"] != "declined" || (*frames)[1]["id"] != id || (*frames)[1]["rejectable"] != false {
		t.Fatal("replayed rejection")
	}
}

func TestCallLifetimeAndUnrelatedSignals(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	now := time.Now()
	offer := &events.CallOffer{BasicCallMeta: m}
	s.callEvent(offer, now.Add(2*time.Minute))
	s.callEvent(offer, now.Add(-time.Minute))
	s.event(&events.CallAccept{BasicCallMeta: m})
	s.phase = "waiting"
	s.event(offer)
	s.phase = "ready"
	s.event(offer)
	for i := 0; i < 4; i++ {
		other := m
		switch i {
		case 0:
			other.CallID = "another"
		case 1:
			other.CallCreator = types.NewJID("98765", types.DefaultUserServer)
		case 2:
			other.From = types.NewJID("98765", types.DefaultUserServer)
		case 3:
			other.Timestamp = m.Timestamp.Add(-time.Second)
		}
		s.event(&events.CallTerminate{BasicCallMeta: other})
	}
	if len(*frames) != 1 || (*frames)[0]["chat"] != "" || (*frames)[0]["name"] != "" || len(s.book.chats) != 0 {
		t.Fatal("unexpected signal or conversation")
	}
	id := (*frames)[0]["id"].(string)
	s.event(&events.CallAccept{BasicCallMeta: m})
	s.event(&events.CallTerminate{BasicCallMeta: m})
	if len(*frames) != 2 || (*frames)[1]["state"] != "answered" || srv.execute(request{Op: "reject_call", ID: id})["error"] != "unavailable" {
		t.Fatal("accepted on another device")
	}
	m.CallID = "another"
	s.event(&events.CallOffer{BasicCallMeta: m})
	s.event(&events.CallTerminate{BasicCallMeta: m, Reason: "timeout"})
	if len(*frames) != 4 || (*frames)[3]["state"] != "missed" {
		t.Fatal("missed call")
	}
}

func TestCallGroupAndDisconnect(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	m.GroupJID = types.NewJID("111-222", types.GroupServer)
	group := s.book.ensure(m.GroupJID, 1)
	group.Title = "Friends"
	s.event(&events.CallOfferNotice{BasicCallMeta: m, Media: "audio", Type: "group"})
	if len(*frames) != 1 || (*frames)[0]["name"] != group.Title || (*frames)[0]["chat"] != group.ID ||
		(*frames)[0]["rejectable"] != false || (*frames)[0]["video"] != false {
		t.Fatal("group notice")
	}
	if srv.execute(request{Op: "reject_call", ID: (*frames)[0]["id"].(string)})["error"] != "unavailable" {
		t.Fatal("group rejection allowed")
	}
	s.event(&events.Disconnected{})
	s.event(&events.CallOffer{BasicCallMeta: m})
	s.phase = "ready"
	s.event(&events.CallOfferNotice{BasicCallMeta: m, Media: "audio", Type: "group"})
	if len(*frames) != 2 || (*frames)[1]["state"] != "ended" {
		t.Fatal("call survived disconnection")
	}
	m.CallID = "after-reconnect"
	s.event(&events.CallOfferNotice{BasicCallMeta: m, Media: "audio", Type: "group"})
	if len(*frames) != 3 || (*frames)[2]["state"] != "incoming" {
		t.Fatal("new call blocked after reconnect")
	}
}

func TestCallOutcomeOnAnotherDevice(t *testing.T) {
	for _, tt := range []struct{ tag, reason, want string }{
		{"terminate", "accepted_elsewhere", "answered"},
		{"terminate", "rejected_elsewhere", "declined"},
		{"offer", "accepted_elsewhere", "answered"},
		{"offer", "rejected_elsewhere", "declined"},
		{"offer", "missed", "missed"},
		{"offer", "unknown", "ended"},
		{"accept", "", "answered"},
		{"terminate", "timeout", "missed"},
		{"terminate", "", "ended"},
		{"terminate", "unknown", "ended"},
	} {
		t.Run(tt.tag+"/"+tt.reason, func(t *testing.T) {
			srv, m, frames := callFixture(t)
			s := srv.active
			// Exercise the pinned WhatsMeow parser offline. A cancelled context
			// suppresses its synchronous acknowledgement of the simulated stanza.
			s.client.SynchronousAck = true
			ctx, cancel := context.WithCancel(context.Background())
			cancel()
			deliver := func(tag, reason string) {
				attrs := waBinary.Attrs{"call-id": m.CallID, "call-creator": m.CallCreator}
				if tag == "offer" && reason != "" {
					attrs["is_call_ended"] = "1"
					attrs["terminate_reason"] = reason
				} else if reason != "" {
					attrs["reason"] = reason
				}
				s.client.DangerousInternals().HandleCallEvent(ctx, &waBinary.Node{
					Tag: "call", Attrs: waBinary.Attrs{"from": m.From, "t": strconv.FormatInt(m.Timestamp.Unix(), 10)},
					Content: []waBinary.Node{{Tag: tag, Attrs: attrs}},
				})
			}
			deliver("offer", "")
			deliver("preaccept", "")
			if len(*frames) != 1 || (*frames)[0]["state"] != "incoming" {
				t.Fatal("early pickup")
			}
			token := (*frames)[0]["id"].(string)
			deliver(tt.tag, tt.reason)
			deliver("terminate", "")
			if len(*frames) != 2 || (*frames)[1]["id"] != token || (*frames)[1]["rejectable"] != false {
				t.Fatal("unexpected terminal notification")
			}
			if got := (*frames)[1]["state"]; got != tt.want {
				t.Fatalf("got %v, want %s", got, tt.want)
			}
			if srv.execute(request{Op: "reject_call", ID: token})["error"] != "unavailable" {
				t.Fatal("completed call is still rejectable")
			}
		})
	}
}

func TestCallOfferOutcomeRequiresMatchingRingingCall(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	now := m.Timestamp
	offer := func(meta types.BasicCallMeta, attrs waBinary.Attrs) {
		s.callEvent(&events.CallOffer{BasicCallMeta: meta, Data: &waBinary.Node{Tag: "offer", Attrs: attrs}}, now)
	}
	ended := waBinary.Attrs{"terminate_reason": "accepted_elsewhere"}
	offer(m, ended)
	offer(m, waBinary.Attrs{"is_call_ended": "1"})
	offer(m, waBinary.Attrs{"is_call_ended": "bad"})
	offer(m, waBinary.Attrs{"terminate_reason": 42})
	if len(*frames) != 0 || len(s.calls.offers) != 0 {
		t.Fatal("terminal or malformed offer caused a new ring")
	}

	m.CallCreatorAlt = types.NewJID("121212121", types.DefaultUserServer)
	s.callEvent(&events.CallOffer{BasicCallMeta: m, Data: &waBinary.Node{
		Tag: "offer", Attrs: waBinary.Attrs{"is_call_ended": "0"}, Content: []waBinary.Node{{Tag: "video"}},
	}}, now)
	other := m
	other.CallID = "second-id"
	offer(other, nil)
	if len(*frames) != 2 || (*frames)[0]["state"] != "incoming" || (*frames)[1]["state"] != "incoming" {
		t.Fatal("ordinary calls did not ring independently")
	}
	first, second := (*frames)[0]["id"], (*frames)[1]["id"]
	if first == second {
		t.Fatal("calls share a UI identifier")
	}
	stranger := types.NewJID("9999", types.HiddenUserServer)
	for _, change := range []func(*types.BasicCallMeta){
		func(v *types.BasicCallMeta) { v.CallID = "unknown" },
		func(v *types.BasicCallMeta) { v.CallCreator = stranger },
		func(v *types.BasicCallMeta) { v.From = stranger },
		func(v *types.BasicCallMeta) { v.Timestamp = now.Add(-time.Second) },
		func(v *types.BasicCallMeta) { v.Timestamp = now.Add(11 * time.Second) },
		func(v *types.BasicCallMeta) { v.GroupJID = types.NewJID("111-222", types.GroupServer) },
	} {
		invalid := m
		change(&invalid)
		offer(invalid, ended)
	}
	offer(m, waBinary.Attrs{"is_call_ended": "0"})
	offer(m, waBinary.Attrs{"is_call_ended": "bad"})
	offer(m, waBinary.Attrs{"terminate_reason": 42})
	if len(*frames) != 2 {
		t.Fatal("unrelated or malformed signal dismissed a call")
	}

	m.From = m.CallCreatorAlt
	m.Timestamp = now.Add(time.Second)
	offer(m, ended)
	offer(m, ended)
	offer(m, nil)
	if len(*frames) != 3 || (*frames)[2]["id"] != first || (*frames)[2]["state"] != "answered" ||
		(*frames)[2]["rejectable"] != false || (*frames)[2]["video"] != true || (*frames)[2]["time"] != m.Timestamp.Unix() {
		t.Fatal("wrong outcome, call identity, video state or time after replay")
	}
	offer(other, waBinary.Attrs{"is_call_ended": "1"})
	if len(*frames) != 4 || (*frames)[3]["id"] != second || (*frames)[3]["state"] != "ended" {
		t.Fatal("a flag without a reason should end only the matching call")
	}
}

func TestPrivateCallOutcomeDoesNotCloseGroupNotice(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	group := m
	group.GroupJID = types.NewJID("111-222", types.GroupServer)
	s.event(&events.CallOfferNotice{BasicCallMeta: group, Media: "audio", Type: "group"})
	s.event(&events.CallOffer{BasicCallMeta: m, Data: &waBinary.Node{Tag: "offer", Attrs: waBinary.Attrs{
		"is_call_ended": "1", "terminate_reason": "accepted_elsewhere",
	}}})
	s.event(&events.CallTerminate{BasicCallMeta: group, Reason: "timeout"})
	if len(*frames) != 2 || (*frames)[1]["state"] != "missed" {
		t.Fatal("private outcome affected a group call")
	}
}

func TestCallEndsDuringReject(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	s.event(&events.CallOffer{BasicCallMeta: m})
	req := request{Op: "reject_call", ID: (*frames)[0]["id"].(string)}
	s.calls.reject = func(context.Context, types.JID, string) error {
		if srv.execute(req)["error"] != "unavailable" {
			t.Fatal("concurrent rejection")
		}
		s.event(&events.CallTerminate{BasicCallMeta: m})
		return nil
	}
	if srv.execute(req)["ok"] != true || len(*frames) != 2 || (*frames)[1]["state"] != "ended" {
		t.Fatal("late success overwrote a remote hangup")
	}
}

func TestCallFramesAlongsideDownloads(t *testing.T) {
	var out bytes.Buffer
	write := frameWriter(&out)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(2)
		go func() {
			defer wg.Done()
			if err := write(response{"ok": true, "data": bytes.Repeat([]byte{1}, 128*1024)}); err != nil {
				t.Error(err)
			}
		}()
		go func() {
			defer wg.Done()
			if err := write(response{"event": "call", "name": "A&B"}); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	lines := bytes.Split(bytes.TrimSpace(out.Bytes()), []byte("\n"))
	if len(lines) != 16 || bytes.Count(out.Bytes(), []byte("A&B")) != 8 {
		t.Fatal("lost frame")
	}
	for _, line := range lines {
		if !json.Valid(line) {
			t.Fatal("interleaved frames")
		}
	}
}
