package main

import (
	"context"
	"fmt"
	"slices"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestEmptyChatReadIsExplicitAndBoundToSync(t *testing.T) {
	for _, mode := range []string{"direct", "group", "cache", "reminder", "arrival", "echo", "owner", "newer", "replaced", "locked", "error", "cancel", "stale", "no_time", "future"} {
		t.Run(mode, func(t *testing.T) {
			s := offline(t)
			s.phase = "ready"
			self := types.NewJID("1", types.DefaultUserServer)
			s.client.Store.ID = &self
			t.Cleanup(func() { s.client.Store.ID = nil })
			peer := types.NewJID("222", types.DefaultUserServer)
			jid := peer
			if mode == "group" {
				jid = types.NewJID("222-333", types.GroupServer)
			}
			raw := &waHistorySync.Conversation{ID: new(jid.String()), LastMsgTimestamp: new(uint64(123)), UnreadCount: new(uint32(1))}
			if mode == "reminder" {
				raw.MarkedAsUnread, raw.UnreadCount = new(true), new(uint32(0))
			}
			s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw}})
			if mode == "cache" {
				s.book, _ = historyCycle(t, &s.book)
			}
			thread := s.book.lookup(jid)
			if mode == "no_time" {
				thread.syncedAt = 0
			} else if mode == "future" {
				thread.syncedAt = time.Now().Unix() + 100
			}
			token := func() string {
				return s.execute(t.Context(), request{Op: "snapshot", Limit: 5})["items"].([]summary)[0].EmptyReadToken
			}
			req := request{Op: "read_empty", Chat: thread.ID, ID: token()}
			if mode == "no_time" || mode == "future" {
				if req.ID != "" {
					t.Fatal("unsafe time accepted")
				}
				return
			}
			if len(req.ID) != 26 || token() != req.ID {
				t.Fatal("invalid snapshot token")
			}
			s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
				t.Fatal("sent a receipt without a message")
				return nil
			}
			sent := 0
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			var echo *events.MarkChatAsRead
			s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
				sent++
				action := patch.Mutations[0].Value.GetMarkChatAsReadAction()
				span := action.GetMessageRange()
				if !action.GetRead() || span.GetLastMessageTimestamp() != 123 || len(span.GetMessages()) != 0 || patch.Mutations[0].Index[1] != jid.String() {
					t.Fatal("incorrect read range")
				}
				echo = &events.MarkChatAsRead{JID: jid, Timestamp: patch.Timestamp, Action: action}
				switch mode {
				case "arrival", "echo":
					thread.insert(&item{message: message{ID: "fresh", Time: 123}, author: peer}, true)
					if mode == "echo" {
						s.event(echo)
					}
				case "owner":
					s.client.Store.ID = new(types.NewJID("2", types.DefaultUserServer))
				case "newer":
					thread.syncedAt++
				case "replaced":
					s.book.forget(thread)
					s.book.ensure(jid, 123)
				case "locked":
					s.book.block(jid)
				case "error":
					return context.DeadlineExceeded
				case "cancel":
					cancel()
				}
				return nil
			}
			for _, op := range []string{"read", "read_message", "unread"} {
				if got := s.execute(ctx, request{Op: op, Chat: thread.ID, ID: req.ID}); got["ok"] == true || sent > 0 {
					t.Fatal("implicit read")
				}
			}
			if mode == "stale" {
				thread.Revision++
			}
			got := s.execute(ctx, req)
			switch mode {
			case "direct", "group", "cache", "reminder":
				if got["unread"] != 0 || thread.unreadCount() != 0 || token() != "" || sent != 1 {
					t.Fatal("unconfirmed read", got)
				}
				if again := s.execute(ctx, req); again["changed"] != true || sent != 1 {
					t.Fatal("replayed marker")
				}
				s.book, _ = historyCycle(t, &s.book)
				if s.book.lookup(jid).unreadCount() != 0 {
					t.Fatal("lost read across restore")
				}
			case "error":
				if got["ok"] != false || thread.unreadCount() != 1 {
					t.Fatal("failed marker cleared chat")
				}
			default:
				if got["changed"] != true || thread.unreadCount() == 0 || (mode == "stale") != (sent == 0) {
					t.Fatal("ignored change", got)
				}
				if mode == "arrival" || mode == "echo" {
					s.event(echo)
					if !thread.byID["fresh"].Unread {
						t.Fatal("own echo consumed a new arrival")
					}
				}
			}
		})
	}
}

func TestReadThroughOwnMessageAcrossPages(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	group := types.NewJID("900", types.GroupServer)
	peer := types.NewJID("111", types.DefaultUserServer)
	other := types.NewJID("222", types.DefaultUserServer)
	thread := s.book.ensure(group, 100)
	unrelated := s.book.ensure(peer, 100)
	unrelated.insert(&item{message: message{ID: "0", Time: 100}, author: peer}, true)
	want := make(map[types.JID][]string)
	for i := 0; i < pageSize+3; i++ {
		id := fmt.Sprint(i)
		author := []types.JID{peer, other}[i%2]
		thread.insert(&item{message: message{ID: id, Time: 100}, author: author}, true)
		want[author] = append(want[author], id)
	}
	thread.insert(&item{message: message{ID: "sent", Time: 100, Mine: true}}, false)
	s.markRead = func(_ context.Context, ids []string, _ time.Time, chat, author types.JID, extra ...types.ReceiptType) error {
		expected := want[author]
		slices.Reverse(expected)
		if chat != group || len(extra) != 0 || !slices.Equal(ids, expected) {
			t.Errorf("unexpected group receipt: %v %v %v", chat, author, ids)
		}
		delete(want, author)
		return nil
	}
	markers := 0
	s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
		markers++
		action := patch.Mutations[0].Value.GetMarkChatAsReadAction()
		key := action.GetMessageRange().GetMessages()[0].GetKey()
		if !action.GetRead() || !key.GetFromMe() || key.GetID() != "sent" || key.GetRemoteJID() != group.String() || len(want) != 0 {
			t.Error("chat marker not bound to the selected outgoing message")
		}
		return nil
	}
	for range 2 {
		result := s.execute(t.Context(), request{Op: "read_message", Chat: thread.ID, ID: "sent"})
		if result["unread"] != 0 || len(want) != 0 || markers != 1 || !unrelated.byID["0"].Unread {
			t.Fatalf("read range crossed chats or missed older messages: %v", result)
		}
	}
}

func TestReadPartialHistoryWaitsForMarker(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("333", types.DefaultUserServer)
	raw := &waHistorySync.Conversation{ID: new(jid.String()), UnreadCount: new(uint32(4)),
		Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new("last")}, MessageTimestamp: new(uint64(123)),
			Message: &waE2E.Message{Conversation: new("body")},
		}}}}
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw}})
	thread := s.book.lookup(jid)
	receipts, markers := 0, 0
	s.markRead = func(_ context.Context, ids []string, _ time.Time, _, _ types.JID, _ ...types.ReceiptType) error {
		receipts++
		if !slices.Equal(ids, []string{"last"}) {
			t.Error("invented a receipt for an unknown message")
		}
		return nil
	}
	s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
		markers++
		if markers == 1 {
			return context.DeadlineExceeded
		}
		s.event(sampleEvent(jid, "new", 123))
		s.event(&events.MarkChatAsRead{JID: jid, Timestamp: patch.Timestamp, Action: patch.Mutations[0].Value.GetMarkChatAsReadAction()})
		return nil
	}
	req := request{Op: "read_message", Chat: thread.ID, ID: "last"}
	if result := s.execute(t.Context(), req); result["unread"] != 3 || result["sync_failed"] != true {
		t.Fatalf("dropped unknown count before confirmed marker: %v", result)
	}
	if result := s.execute(t.Context(), req); result["unread"] != 1 || !thread.byID["new"].Unread || receipts != 1 || markers != 2 {
		t.Fatalf("new arrival lost or receipt repeated: %v", result)
	}
}

func TestLastReceiptRetriesOnlyTheOriginalFailedChatMarker(t *testing.T) {
	for _, mode := range []string{"normal", "marker-only", "failed-again", "new", "older", "replaced", "reminder", "linked-read"} {
		t.Run(mode, func(t *testing.T) {
			s := offline(t)
			s.phase = "ready"
			jid := types.NewJID("333", types.DefaultUserServer)
			s.event(sampleEvent(jid, "last", 101))
			thread := s.book.lookup(jid)
			receipts, markers := 0, 0
			s.markRead = func(_ context.Context, ids []string, _ time.Time, _, _ types.JID, _ ...types.ReceiptType) error {
				receipts++
				if !slices.Equal(ids, []string{"last"}) {
					t.Fatal("unexpected receipt range")
				}
				return nil
			}
			var stamp int64
			s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
				markers++
				action := patch.Mutations[0].Value.GetMarkChatAsReadAction()
				if !action.GetRead() || action.GetMessageRange().GetMessages()[0].GetKey().GetID() != "last" {
					t.Fatal("marker boundary changed")
				}
				if markers == 1 {
					stamp = patch.Timestamp.UnixMilli()
					return context.DeadlineExceeded
				}
				if patch.Timestamp.UnixMilli() != stamp {
					t.Fatal("retry lost the original timestamp")
				}
				if mode == "failed-again" {
					return context.DeadlineExceeded
				}
				return nil
			}
			req := request{Op: "read_message", Chat: thread.ID, ID: "last"}
			result := s.execute(t.Context(), req)
			if result["unread"] != 0 || result["sync_failed"] != true || result["retry_marker"] != true ||
				thread.byID["last"].Unread || receipts != 1 || markers != 1 {
				t.Fatalf("lost partial success: %v", result)
			}
			snapshot := func() summary { return s.book.snapshot(s.account, 40)["items"].([]summary)[0] }
			if row := snapshot(); row.Unread != 1 || row.MarkedUnread {
				t.Fatal("pending chat was cleared or converted to a manual reminder")
			}
			if mode != "normal" {
				req.Value = new(true)
			}
			switch mode {
			case "new":
				s.event(sampleEvent(jid, "fresh", 101))
			case "older":
				s.event(sampleEvent(jid, "fresh", 100))
			case "replaced":
				thread.discard(thread.byID["last"])
				s.event(sampleEvent(jid, "last", 101))
			case "reminder":
				thread.setRead(false)
			case "linked-read":
				thread.setRead(true)
			}
			result = s.execute(t.Context(), req)
			if receipts != 1 {
				t.Fatal("repeated a confirmed receipt or consumed a new arrival")
			}
			switch mode {
			case "normal", "marker-only":
				if markers != 2 || result["unread"] != 0 || result["sync_failed"] == true || snapshot().Unread != 0 {
					t.Fatalf("failed to retry chat marker: %v", result)
				}
			case "failed-again":
				if markers != 2 || result["sync_failed"] != true || snapshot().Unread != 1 {
					t.Fatalf("lost repeated failure: %v", result)
				}
			case "linked-read":
				if markers != 1 || result["changed"] != true || snapshot().Unread != 0 {
					t.Fatalf("ignored a linked device's read: %v", result)
				}
			default:
				if markers != 1 || result["changed"] != true || thread.unreadCount() != 1 {
					t.Fatalf("retried a changed marker: %v", result)
				}
			}
		})
	}
}

func TestReadThroughAlreadyReadRowRetriesOnlyFailedSender(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	group := types.NewJID("900", types.GroupServer)
	thread := s.book.ensure(group, 100)
	for _, id := range []string{"111", "222", "333"} {
		thread.insert(&item{message: message{ID: id, Time: 100}, author: types.NewJID(id, types.DefaultUserServer)}, id != "333")
	}
	calls, markers := 0, 0
	var failed types.JID
	s.markRead = func(_ context.Context, ids []string, _ time.Time, _, author types.JID, _ ...types.ReceiptType) error {
		calls++
		if calls == 2 {
			failed = author
			return context.DeadlineExceeded
		}
		if calls == 3 && author != failed {
			t.Error("resent a confirmed receipt")
		}
		return nil
	}
	s.sendReadState = func(context.Context, appstate.PatchInfo) error { markers++; return nil }
	req := request{Op: "read_message", Chat: thread.ID, ID: "333"}
	if r := s.execute(t.Context(), req); r["error"] != "timeout" || thread.Unread != 1 || markers != 0 || !thread.byID[failed.User].Unread {
		t.Fatalf("incorrect partial receipt handling: %v", r)
	}
	if r := s.execute(t.Context(), req); r["unread"] != 0 || calls != 3 || markers != 1 {
		t.Fatalf("group retry failed: %v", r)
	}
}

func TestReadPreservesBackdatedArrivalDuringMarker(t *testing.T) {
	for _, op := range []string{"read_message", "read"} {
		t.Run(op, func(t *testing.T) {
			s := offline(t)
			s.phase = "ready"
			jid := types.NewJID("333", types.DefaultUserServer)
			s.event(sampleEvent(jid, "last", 101))
			thread := s.book.lookup(jid)
			s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
				return nil
			}
			s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
				s.event(sampleEvent(jid, "late", 100))
				s.event(&events.MarkChatAsRead{JID: jid, Timestamp: patch.Timestamp, Action: patch.Mutations[0].Value.GetMarkChatAsReadAction()})
				return nil
			}
			r := s.execute(t.Context(), request{Op: op, Chat: thread.ID, ID: "last"})
			if r["unread"] != 1 || !thread.byID["late"].Unread || thread.byID["last"].Unread {
				t.Fatalf("late arrival cleared by echoed marker: %v", r)
			}
		})
	}
}

func TestReadPartialHistoryWithArrivalDuringReceipt(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("333", types.DefaultUserServer)
	s.event(sampleEvent(jid, "last", 101))
	thread := s.book.lookup(jid)
	thread.Unread += 3
	s.markRead = func(_ context.Context, ids []string, _ time.Time, _, _ types.JID, _ ...types.ReceiptType) error {
		if !slices.Equal(ids, []string{"last"}) {
			t.Error("changed receipt boundary")
		}
		s.event(sampleEvent(jid, "new", 101))
		return nil
	}
	s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
		action := patch.Mutations[0].Value.GetMarkChatAsReadAction()
		if action.GetMessageRange().GetMessages()[0].GetKey().GetID() != "last" {
			t.Error("advanced marker to subsequent arrival")
		}
		return nil
	}
	r := s.execute(t.Context(), request{Op: "read_message", Chat: thread.ID, ID: "last"})
	if r["unread"] != 1 || !thread.byID["new"].Unread {
		t.Fatalf("miscounted unread messages outside the original partial page: %v", r)
	}
}

func TestReadIgnoresRecreatedChat(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	jid := types.NewJID("333", types.DefaultUserServer)
	s.event(sampleEvent(jid, "last", 101))
	thread := s.book.lookup(jid)
	s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		s.event(&events.DeleteChat{JID: jid})
		s.event(sampleEvent(jid, "last", 101))
		return nil
	}
	s.sendReadState = func(context.Context, appstate.PatchInfo) error {
		t.Error("sent a marker to a replacement chat")
		return nil
	}
	r := s.execute(t.Context(), request{Op: "read_message", Chat: thread.ID, ID: "last"})
	if current := s.book.lookup(jid); r["error"] != "unavailable" || current == thread || !current.byID["last"].Unread {
		t.Fatalf("old receipt applied to a replacement thread: %v", r)
	}
}
