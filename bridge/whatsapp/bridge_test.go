package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestFailureMapping(t *testing.T) {
	for err, reason := range map[error]string{
		whatsmeow.ErrIQRateOverLimit:                  "busy",
		whatsmeow.ErrNotConnected:                     "offline",
		whatsmeow.ErrIQTimedOut:                       "timeout",
		whatsmeow.ErrNotLoggedIn:                      "expired",
		store.ErrDeviceDeleted:                        "expired",
		whatsmeow.ErrIQForbidden:                      "denied",
		fmt.Errorf("app state key not yet available"): "service",
	} {
		if got := networkFailure(err); got["error"] != reason {
			t.Errorf("expected %s, got %v", reason, got)
		}
	}
}

func TestMuteDuration(t *testing.T) {
	for _, seconds := range []uint32{28800, 604800} {
		if !validMuteDuration(true, seconds) || validMuteDuration(false, seconds) {
			t.Fatal("only muting accepts a duration")
		}
	}
	if !validMuteDuration(false, 0) || !validMuteDuration(true, 0) || validMuteDuration(true, 900) {
		t.Fatal("invalid duration policy")
	}
}

func TestProtocolNoNetwork(t *testing.T) {
	input := strings.Join([]string{
		`{"op":"hello"}`, `{"op":"status"}`, `{"op":"pair","phone":"00123"}`,
		`{"op":"send","chat":"fixture","text":"DO NOT ECHO"}`,
		`{"op":"mute","chat":"fixture"}`, `{"op":"snapshot","limit":201}`,
		`{"op":"hello","unexpected":true}`, `{"op":"hello"}{}`, `[bad]`,
		`{"op":"unknown"}`, `{"op":"logout"}`, `{"op":"hello"}`,
	}, "\n")
	var output bytes.Buffer
	serve(strings.NewReader(input), &output)
	if strings.Contains(output.String(), "DO NOT ECHO") {
		t.Fatal("echoed request")
	}
	lines := strings.Split(strings.TrimSpace(output.String()), "\n")
	expected := []string{"", "", "format", "offline", "format", "format", "format", "format", "format", "unsupported", ""}
	if len(lines) != len(expected) {
		t.Fatalf("unexpected number of responses: %d", len(lines))
	}
	for i, line := range lines {
		var got response
		if err := json.Unmarshal([]byte(line), &got); err != nil {
			t.Fatal(err)
		}
		if got["ok"] != (expected[i] == "") || (expected[i] != "" && got["error"] != expected[i]) {
			t.Errorf("response %d: %v", i, got)
		}
		if (i == 0 && got["protocol"] != float64(1)) || (i == 1 && got["state"] != "offline") {
			t.Error(got)
		}
	}
}

func newSession() (*session, error) {
	return openSession(nil)
}

func offline(t *testing.T) *session {
	t.Helper()
	s, err := newSession()
	if err != nil {
		t.Fatal(err)
	}
	s.sendReadState = func(context.Context, appstate.PatchInfo) error { return nil }
	t.Cleanup(func() {
		if !s.client.Store.GetJID().IsEmpty() {
			t.Fatal("unexpected linked account")
		}
		if !s.close() {
			t.Error("did not close")
		}
	})
	return s
}

func TestMemoryOnlyAndPairingStates(t *testing.T) {
	s := offline(t)
	var database string
	if err := s.db.QueryRow("SELECT file FROM pragma_database_list WHERE name='main'").Scan(&database); err != nil || database != "" {
		t.Fatalf("unexpected persistent storage: %q, %v", database, err)
	}
	if s.client.IsConnected() || s.status() != "waiting" {
		t.Fatal("session started without asking")
	}
	s.event(&events.QR{Codes: []string{"fixture"}})
	select {
	case <-s.firstQR:
	default:
		t.Fatal("missing pairing signal")
	}
	s.deadline = time.Now().Add(-1 * time.Second)
	if s.status() != "expired" {
		t.Fatal("pairing timeout not observed")
	}
	s.phase = "ready"
	s.event(&events.Disconnected{})
	if s.status() != "offline" {
		t.Fatal("disconnect not observed")
	}
	s.event(&events.LoggedOut{})
	if s.status() != "expired" {
		t.Fatal("logout not observed")
	}
}

func TestPermanentDisconnectProtocol(t *testing.T) {
	for _, tt := range []struct {
		event  events.PermanentDisconnect
		reason string
	}{
		{&events.LoggedOut{OnConnect: true, Reason: events.ConnectFailureMainDeviceGone}, "expired"},
		{&events.StreamReplaced{}, "wa_replaced"},
		{&events.ClientOutdated{}, "wa_outdated"},
		{&events.TemporaryBan{}, "wa_ban"},
		{&events.ConnectFailure{Message: "DO NOT ECHO"}, "wa_refused"},
		{&events.CATRefreshError{Error: fmt.Errorf("DO NOT ECHO")}, "wa_refused"},
	} {
		t.Run(tt.reason, func(t *testing.T) {
			s := offline(t)
			srv := server{active: s}
			s.voice.engine = &simulatedVoice{}
			s.client.Store.ID = &types.JID{User: "9001", Device: 42, Server: types.DefaultUserServer}
			defer func() { s.client.Store.ID = nil }()
			s.event(&events.Connected{})
			s.event(&events.Disconnected{})
			if got := srv.execute(request{Op: "snapshot", Limit: 1}); got["error"] != "offline" || s.ctx.Err() != nil {
				t.Fatal("network loss must remain recoverable", got)
			}
			s.event(&events.Connected{})
			if s.status() != "ready" {
				t.Fatal("reconnection failed")
			}
			s.event(tt.event)
			s.event(&events.Disconnected{})
			s.event(&events.Connected{})
			s.event(&events.PairError{})
			if s.status() != tt.reason || tt.reason != "expired" && s.ctx.Err() == nil {
				t.Fatal("permanent failure was lost or did not stop pending work", s.status())
			}
			for _, req := range []request{
				{Op: "status"}, {Op: "snapshot", Limit: 1}, {Op: "reconnect"},
				{Op: "send", Chat: "fixture", Text: "DO NOT SEND"},
				{Op: "voice_call", Action: "poll", Account: s.account, Ticket: strings.Repeat("a", 32)},
			} {
				got := srv.execute(req)
				if req.Op == "status" && tt.reason == "expired" {
					if got["state"] != "expired" || got["retry"] != false {
						t.Fatal("expired status", got)
					}
				} else if got["ok"] != false || got["error"] != tt.reason || len(got) != 2 {
					t.Fatal(req.Op, got)
				}
			}
			s.event(&events.LoggedOut{})
			s.event(&events.StreamReplaced{})
			if s.status() != "expired" {
				t.Fatal("explicit logout must take precedence")
			}
		})
	}
}

func TestPermanentDisconnectDuringCommand(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	peer := types.NewJID("1111", types.DefaultUserServer)
	s.event(sampleEvent(peer, "incoming", 200))
	s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		s.event(&events.StreamReplaced{})
		return whatsmeow.ErrNotConnected
	}
	srv := server{active: s}
	if got := srv.execute(request{Op: "read", Chat: peer.String(), ID: "incoming"}); got["error"] != "wa_replaced" {
		t.Fatal(got)
	}
}

func sampleEvent(jid types.JID, id string, stamp int64) *events.Message {
	return &events.Message{
		Info: types.MessageInfo{
			MessageSource: types.MessageSource{Chat: jid, Sender: jid},
			ID:            id, Timestamp: time.Unix(stamp, 0), PushName: "Marta",
		},
		Message: &waE2E.Message{Conversation: new("Cześć")},
	}
}

func TestHistoryAndLiveEvents(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("1111", types.DefaultUserServer)
	s.event(&events.HistorySync{Data: &waHistorySync.HistorySync{
		Conversations: []*waHistorySync.Conversation{{
			ID: new(jid.String()), UnreadCount: new(uint32(1)), DisplayName: new("Marta"),
			Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
				Key: &waCommon.MessageKey{ID: new("original")}, MessageTimestamp: new(uint64(100)),
				Message: &waE2E.Message{Conversation: new("Cześć")},
			}}},
		}},
	}})
	thread := s.book.lookup(jid)
	if thread == nil || thread.Title != "Marta" || len(thread.messages) != 1 || thread.Unread != 1 {
		t.Fatal("history not imported")
	}
	replied := sampleEvent(jid, "reply", 200)
	replied.Message = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
		Text: new("Tekst"), ContextInfo: &waE2E.ContextInfo{StanzaID: new("original")},
	}}
	s.event(replied)
	s.event(replied)
	if thread.Unread != 2 || *thread.Preview != "reply" || *thread.byID["reply"].ReplyTo != "original" {
		t.Fatal("duplicate, preview or reply mismatch")
	}
	s.event(&events.Mute{JID: jid, Action: &waSyncAction.MuteAction{Muted: new(true), MuteEndTimestamp: new(int64(-1))}})
	s.event(&events.MarkChatAsRead{JID: jid, Timestamp: time.Unix(201, 0), Action: &waSyncAction.MarkChatAsReadAction{Read: new(true)}})
	snapshot := s.book.snapshot("sample", 40)["items"].([]summary)
	if !snapshot[0].Muted || snapshot[0].Unread != 0 {
		t.Fatal("mute or read event missed")
	}
	s.event(sampleEvent(types.NewJID("status", "broadcast"), "status", 220))
	temporary := sampleEvent(jid, "temporary", 230)
	temporary.IsViewOnce = true
	s.event(temporary)
	temporary.IsViewOnce = false
	temporary.IsEphemeral = true
	s.event(temporary)
	if len(s.book.chats) != 1 || len(thread.messages) != 2 {
		t.Fatal("protected content or broadcast imported")
	}
}

func TestReplyAndDelivery(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("123", types.GroupServer)
	peer := types.NewJID("456", types.DefaultUserServer)
	thread := s.book.ensure(jid, 100)
	thread.insert(&item{message: message{ID: "first", Time: 100, Text: "Cześć"}, author: peer}, true)
	req := request{Op: "send", Text: "Dziękuję", ReplyTo: new("first")}
	out, reason := thread.outgoing(req)
	contextInfo := out.GetExtendedTextMessage().GetContextInfo()
	if reason != "" || contextInfo.GetStanzaID() != "first" || contextInfo.GetParticipant() != peer.String() ||
		contextInfo.GetQuotedMessage().GetConversation() != "Cześć" || out.GetExtendedTextMessage().GetText() != "Dziękuję" {
		t.Fatal("reply context mismatch")
	}
	req.ReplyTo = new("missing")
	if _, reason := thread.outgoing(req); reason != "unavailable" {
		t.Fatal("missing reply target accepted")
	}
	thread.ReadOnly = true
	if _, reason := thread.outgoing(req); reason != "readonly" {
		t.Fatal("read-only chat accepted a send")
	}
	thread.insert(&item{message: message{ID: "mine", Time: 110, Mine: true}, sent: true}, false)
	receipt := &events.Receipt{MessageSource: types.MessageSource{Chat: jid, Sender: peer}, MessageIDs: []string{"mine", "first"}, Type: types.ReceiptTypeDelivered}
	s.event(receipt)
	if len(thread.byID["mine"].readers) != 0 || len(thread.byID["mine"].delivered) != 1 {
		t.Fatal("delivery treated as read")
	}
	receipt.Type = types.ReceiptTypeRead
	receipt.Timestamp = time.Unix(150, 0)
	s.event(receipt)
	s.event(receipt)
	result := s.execute(context.Background(), request{Op: "info", Chat: thread.ID, ID: "mine"})
	if len(result["readers"].([]reader)) != 1 || result["status"] != "SUCCESS" || len(thread.byID["first"].readers) != 0 {
		t.Fatal("incorrect receipt attribution")
	}
	if len(pendingReceipts(thread.messages)[peer]) != 1 {
		t.Fatal("incorrect read target")
	}
	if result := s.execute(context.Background(), request{Op: "read", Chat: thread.ID, ID: "first"}); result["error"] != "unavailable" {
		t.Fatal("stale receipt accepted")
	}
}

func TestBoundedHistoryAndPagination(t *testing.T) {
	book := newArchive()
	thread := book.ensure(types.NewJID("333", types.DefaultUserServer), 1)
	for index := maxMessages + 1; index > 0; index-- {
		thread.insert(&item{message: message{ID: fmt.Sprint(index), Time: int64(index)}}, false)
	}
	if len(thread.messages) != maxMessages || thread.byID["1"] != nil {
		t.Fatal("archive grew without limit")
	}
	page := thread.history(nil)
	items := page["items"].([]message)
	next := thread.history(page["cursor"].(*string))["items"].([]message)
	if len(items) != pageSize || next[len(next)-1].Time != items[0].Time-1 {
		t.Fatal("overlap or missing entry")
	}
	if thread.history(new("bogus"))["error"] != "unavailable" {
		t.Fatal("invalid cursor accepted")
	}
	if !utf8.ValidString(limited("Świat", 1)) {
		t.Fatal("invalid text boundary")
	}
}

func TestEmptyArraysAndTimestamps(t *testing.T) {
	book := newArchive()
	check := func(data response, expected ...string) {
		t.Helper()
		raw, err := json.Marshal(data)
		if err != nil {
			t.Fatal(err)
		}
		for _, field := range expected {
			if !bytes.Contains(raw, []byte(field)) {
				t.Fatalf("missing field %s in %s", field, raw)
			}
		}
	}
	check(book.snapshot("fixture", 40), `"items":[]`)
	thread := book.ensure(types.NewJID("111", types.DefaultUserServer), -1)
	check(thread.history(nil), `"items":[]`, `"cursor":null`)
	check(book.snapshot("fixture", 40), `"time":0`, `"preview":null`)
	thread.insert(&item{message: message{ID: "received", Time: 1}}, true)
	thread.insert(&item{message: message{ID: "sent", Time: 1700000000000, Mine: true}}, false)
	check(book.snapshot("fixture", 40), `"time":1700000000`, `"preview":null`)
	entry := thread.byID["sent"]
	check(entry.info(), `"readers":[]`, `"delivered":[]`, `"reply_to":null`, `"status":null`)
	entry.readReceipt("x", "Anna", -1)
	check(entry.info(), `"readers":[]`)
	entry.readReceipt("x", "Anna", 1700000000123)
	check(entry.info(), `"readers":[{"name":"Anna","time":1700000000}]`)
	if decode(sampleEvent(thread.chat, "bad\nid", 2)) != nil {
		t.Fatal("invalid id reached the inbox")
	}
}

func TestConcurrentEventsAndCommandResponses(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("777", types.DefaultUserServer)
	s.event(sampleEvent(jid, "first", 1))
	var group sync.WaitGroup
	for _, op := range []string{"snapshot", "history", "info"} {
		group.Go(func() {
			for i := 0; i < 50; i++ {
				req := request{Op: op, Chat: jid.String(), ID: "first", Limit: 40}
				result := s.execute(context.Background(), req)
				if _, err := json.Marshal(result); err != nil || result["ok"] != true {
					t.Errorf("bad %s response: %v", op, err)
					return
				}
			}
		})
	}
	for i := 2; i <= 50; i++ {
		s.event(sampleEvent(jid, fmt.Sprint(i), int64(i)))
	}
	group.Wait()
	thread := s.book.lookup(jid)
	if thread.Unread != 50 || len(thread.messages) != 50 {
		t.Fatal("lost message")
	}
	s.event(&events.MarkChatAsRead{JID: jid, Action: &waSyncAction.MarkChatAsReadAction{
		Read: new(true), MessageRange: &waSyncAction.SyncActionMessageRange{LastMessageTimestamp: new(int64(10))},
	}})
	if thread.Unread != 50 {
		t.Fatal("stale mark-read cleared a new arrival")
	}
	s.event(&events.DeleteForMe{ChatJID: jid, MessageID: "50"})
	if thread.byID["50"] != nil || *thread.Preview != "49" {
		t.Fatal("deleted message still visible")
	}
	s.event(&events.DeleteChat{JID: jid})
	if s.book.lookup(jid) != nil {
		t.Fatal("deleted conversation still visible")
	}
}

func TestReadThroughSelectedMessage(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	srv := server{active: s}
	group := types.NewJID("900", types.GroupServer)
	peer := types.NewJID("111", types.DefaultUserServer)
	other := types.NewJID("222", types.DefaultUserServer)
	thread := s.book.ensure(group, 100)
	for i, sender := range []types.JID{peer, other, peer} {
		thread.insert(&item{message: message{ID: fmt.Sprint(i), Time: 100}, author: sender}, true)
	}
	thread.insert(&item{message: message{ID: "mine", Time: 101, Mine: true}, author: other}, true)
	calls := 0
	s.markRead = func(_ context.Context, ids []types.MessageID, _ time.Time, chat, author types.JID, extra ...types.ReceiptType) error {
		calls++
		if len(ids) != 1 || chat != group || len(extra) != 0 ||
			!(ids[0] == "1" && author == other || ids[0] == "0" && author == peer) {
			t.Fatal("sent a receipt for the wrong message or author")
		}
		return nil
	}
	for _, id := range []string{"1", "1", "0"} {
		result := srv.execute(request{Op: "read_message", Chat: thread.ID, ID: id})
		if result["ok"] != true || result["unread"] != 1 {
			t.Fatalf("unexpected result for %s: %v", id, result)
		}
	}
	if calls != 2 || len(pendingReceipts(thread.messages)[peer]) != 1 || len(pendingReceipts(thread.messages)[other]) != 0 {
		t.Fatal("repeated or misdirected receipt")
	}
	rows := srv.execute(request{Op: "history", Chat: thread.ID})["items"].([]message)
	if rows[0].Unread || rows[1].Unread || !rows[2].Unread || rows[3].Unread {
		t.Fatal("changed the wrong entries")
	}
	info := srv.execute(request{Op: "info", Chat: thread.ID, ID: "1"})
	raw, _ := json.Marshal(info)
	if !bytes.Contains(raw, []byte(`"unread":false`)) {
		t.Fatal("missing message state in info")
	}
	if srv.execute(request{Op: "read_message", Chat: thread.ID, ID: "unknown"})["error"] != "unavailable" ||
		srv.execute(request{Op: "read_message", Chat: thread.ID})["error"] != "format" || calls != 2 {
		t.Fatal("invalid id reached the network")
	}
}

func TestReadFailureAndSimultaneousPhoneReceipt(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("222", types.DefaultUserServer)
	s.event(sampleEvent(jid, "a", 100))
	s.event(sampleEvent(jid, "b", 100))
	thread := s.book.lookup(jid)
	req := request{Op: "read_message", Chat: thread.ID, ID: "a"}
	s.markRead = func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		return context.DeadlineExceeded
	}
	if result := s.execute(context.Background(), req); result["error"] != "timeout" || thread.Unread != 2 || !thread.byID["a"].Unread {
		t.Fatal("failed receipt changed state")
	}
	s.markRead = func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		s.event(sampleEvent(jid, "c", 100))
		s.event(&events.Receipt{MessageSource: types.MessageSource{Chat: jid}, MessageIDs: []string{"a"}, Type: types.ReceiptTypeReadSelf})
		return nil
	}
	if result := s.execute(context.Background(), req); result["unread"] != 2 || thread.byID["a"].Unread || !thread.byID["c"].Unread {
		t.Fatal("lost new arrival or applied same receipt twice")
	}
	s.event(&events.Receipt{MessageSource: types.MessageSource{Chat: jid, IsFromMe: true}, MessageIDs: []string{"b"}, Type: types.ReceiptTypeRead})
	if thread.Unread != 1 || thread.byID["b"].Unread || !thread.byID["c"].Unread {
		t.Fatal("read on another device missed")
	}
	s.event(&events.MarkChatAsRead{JID: jid, Action: &waSyncAction.MarkChatAsReadAction{Read: new(true),
		MessageRange: &waSyncAction.SyncActionMessageRange{LastMessageTimestamp: new(int64(100)), Messages: []*waSyncAction.SyncActionMessage{
			{Key: &waCommon.MessageKey{ID: new("b")}},
		}},
	}})
	if thread.Unread != 1 || !thread.byID["c"].Unread {
		t.Fatal("older read with identical timestamp cleared the new message")
	}
}

func TestManualUnreadDoesNotGenerateReceipts(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("333", types.DefaultUserServer)
	history := &waHistorySync.Conversation{ID: new(jid.String()), MarkedAsUnread: new(true), UnreadCount: new(uint32(0)),
		Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new("old")}, MessageTimestamp: new(uint64(100)),
			Message: &waE2E.Message{Conversation: new("old")},
		}}}}
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{history}})
	thread := s.book.lookup(jid)
	if thread.unreadCount() != 1 || thread.byID["old"].Unread || len(pendingReceipts(thread.messages)) != 0 {
		t.Fatal("manual reminder treated as a message")
	}
	s.markRead = func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		t.Fatal("a manual reminder must not generate a receipt")
		return nil
	}
	if result := s.execute(context.Background(), request{Op: "read_message", Chat: thread.ID, ID: "old"}); result["unread"] != 1 {
		t.Fatal("manual reminder cleared while moving through old messages")
	}
	thread.setRead(true)
	thread.setRead(false)
	if thread.unreadCount() != 1 || len(pendingReceipts(thread.messages)) != 0 {
		t.Fatal("manual unread rearmed a receipt")
	}
}

func TestManualReminderClearsOnlyAfterReadingNewMessages(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("333", types.DefaultUserServer)
	thread := s.book.ensure(jid, 100)
	thread.setRead(false)
	s.event(sampleEvent(jid, "deleted", 101))
	thread.discard(thread.byID["deleted"])
	if thread.unreadCount() != 1 || !thread.manualUnread {
		t.Fatal("a deletion removed the manual reminder")
	}
	s.event(sampleEvent(jid, "first", 102))
	s.event(sampleEvent(jid, "second", 103))
	s.markRead = func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		return nil
	}
	for index, id := range []string{"first", "second"} {
		reply := s.execute(context.Background(), request{Op: "read_message", Chat: thread.ID, ID: id})
		if reply["ok"] != true || reply["unread"] != 1-index {
			t.Fatalf("unexpected unread count after %s: %v", id, reply)
		}
	}
	if thread.manualUnread || len(pendingReceipts(thread.messages)) != 0 {
		t.Fatal("manual reminder survived all confirmed reads")
	}
}

func TestUnreadHistoryAccountsForFilteredRows(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("555", types.DefaultUserServer)
	raw := &waHistorySync.Conversation{ID: new(jid.String()), UnreadCount: new(uint32(2))}
	for i := 1; i <= 3; i++ {
		web := &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new(fmt.Sprint(i))}, MessageTimestamp: new(uint64(i)),
			Message: &waE2E.Message{Conversation: new("body")},
		}
		if i == 2 {
			web.Message = nil
		}
		raw.Messages = append(raw.Messages, &waHistorySync.HistorySyncMsg{Message: web})
	}
	data := &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw}}
	s.syncHistory(data)
	thread := s.book.lookup(jid)
	if thread.byID["1"].Unread || !thread.byID["3"].Unread || len(pendingReceipts(thread.messages)[jid]) != 1 || thread.unreadCount() != 1 {
		t.Fatal("filtered row shifted unread status to an earlier message")
	}
	thread.acknowledge(thread.byID["3"])
	s.syncHistory(data)
	if thread.byID["3"].Unread || len(pendingReceipts(thread.messages)) != 0 || thread.unreadCount() != 0 {
		t.Fatal("replayed history restored a confirmed receipt")
	}
}

func TestPartialUnreadHistoryPreservesUnfetchedMessages(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("555", types.DefaultUserServer)
	raw := &waHistorySync.Conversation{ID: new(jid.String()), UnreadCount: new(uint32(4)),
		Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new("last")}, MessageTimestamp: new(uint64(123)),
			Message: &waE2E.Message{Conversation: new("body")},
		}}}}
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw}})
	thread := s.book.lookup(jid)
	thread.acknowledge(thread.byID["last"])
	if thread.unreadCount() != 3 {
		t.Fatal("unfetched messages lost their unread count")
	}
}

func TestLinkedReadAfterOwnReplyOnlyClearsConfirmedMessages(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("444", types.DefaultUserServer)
	s.event(sampleEvent(jid, "older", 99))
	s.event(sampleEvent(jid, "read", 100))
	thread := s.book.lookup(jid)
	thread.insert(&item{message: message{ID: "mine", Time: 100, Mine: true}, author: jid}, true)
	event := &events.MarkChatAsRead{JID: jid, Action: &waSyncAction.MarkChatAsReadAction{Read: new(true),
		MessageRange: &waSyncAction.SyncActionMessageRange{LastMessageTimestamp: new(int64(100)), Messages: []*waSyncAction.SyncActionMessage{
			{Key: &waCommon.MessageKey{ID: new("read")}},
		}},
	}}
	s.event(event)
	s.event(sampleEvent(jid, "new", 100))
	s.event(event)
	if thread.unreadCount() != 2 || thread.byID["read"].Unread || !thread.byID["older"].Unread || !thread.byID["new"].Unread {
		t.Fatal("a late or duplicate phone read changed an unrelated message")
	}
}

func TestLastReadSyncUsesSnapshotAndKeepsNewArrival(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("444", types.DefaultUserServer)
	s.event(sampleEvent(jid, "a", 100))
	s.event(sampleEvent(jid, "b", 100))
	thread := s.book.lookup(jid)
	s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		return nil
	}
	syncs := 0
	s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
		syncs++
		action := patch.Mutations[0].Value.GetMarkChatAsReadAction()
		if !action.GetRead() || action.GetMessageRange().GetMessages()[0].GetKey().GetID() != "b" {
			t.Fatal("wrong message boundary")
		}
		s.event(sampleEvent(jid, "c", 100))
		s.event(&events.MarkChatAsRead{JID: jid, Action: action})
		return context.DeadlineExceeded
	}
	read := func(id string) response {
		return s.execute(t.Context(), request{Op: "read_message", Chat: thread.ID, ID: id})
	}
	if read("a")["unread"] != 1 || syncs != 0 {
		t.Fatal("marked a chat with other unread messages")
	}
	if result := read("b"); result["ok"] != true || result["sync_failed"] != true || result["unread"] != 1 || !thread.byID["c"].Unread {
		t.Fatalf("new arrival lost while updating read marker: %v", result)
	}
	if read("b")["unread"] != 1 || syncs != 1 {
		t.Fatal("repeated a confirmed read")
	}
}
