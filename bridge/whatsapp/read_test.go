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

func TestPlayedReceiptOnlyForAnIncomingVoiceNote(t *testing.T) {
	for _, mode := range []string{"direct", "group", "already_read", "mine", "audio", "video", "revoked", "locked",
		"other_account", "replaced", "cancelled", "disabled", "unknown"} {
		t.Run(mode, func(t *testing.T) {
			s := offline(t)
			s.phase, s.account = "ready", "0123456789abcdef0123456789abcdef"
			self, sender := types.NewJID("1", types.DefaultUserServer), types.NewJID("2", types.DefaultUserServer)
			s.client.Store.ID = &self
			t.Cleanup(func() { s.client.Store.ID = nil })
			chat := sender
			if mode == "group" {
				chat = types.NewJID("2-3", types.GroupServer)
			}
			thread := s.book.ensure(chat, 1)
			entry := &item{message: message{ID: "note", Attachment: true, Media: mediaDetails("voice", 512, 3), Time: 2},
				author: sender, download: &mediaDownload{}}
			if mode == "mine" {
				entry.Mine, entry.sent, entry.author = true, true, self
			} else if mode == "audio" || mode == "video" {
				entry.Media.Kind = mode
			}
			thread.insert(entry, mode != "already_read")
			if mode == "revoked" {
				entry.Deleted = true
			} else if mode == "locked" {
				s.book.locked[chat] = true
			}
			req := request{Op: "played", Chat: thread.ID, Account: s.account, ID: entry.ID}
			var srv server
			if srv.execute(req)["error"] != "offline" {
				t.Fatal("invalid receipt frame")
			}
			bad := req
			bad.Text = "private"
			if srv.execute(bad)["error"] != "format" {
				t.Fatal("accepted content")
			}
			if mode == "other_account" {
				req.Account = "abcdef0123456789abcdef0123456789"
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			privacy := func(context.Context) types.PrivacySettings {
				switch mode {
				case "replaced":
					other := *entry
					thread.byID[entry.ID] = &other
				case "cancelled":
					cancel()
				case "disabled":
					return types.PrivacySettings{ReadReceipts: types.PrivacySettingNone}
				case "unknown":
					return types.PrivacySettings{}
				}
				return types.PrivacySettings{ReadReceipts: types.PrivacySettingAll}
			}
			sent := 0
			s.markRead = func(_ context.Context, ids []string, stamp time.Time, to, author types.JID, kinds ...types.ReceiptType) error {
				sent++
				if len(ids) != 1 || ids[0] != entry.ID || stamp.IsZero() || to != chat || author != sender ||
					len(kinds) != 1 || kinds[0] != types.ReceiptTypePlayed {
					t.Fatal("ordinary or misdirected receipt")
				}
				return nil
			}
			before, unread := thread.Unread, entry.Unread
			reply := s.markPlayed(ctx, thread, req, privacy)
			want := mode == "direct" || mode == "group" || mode == "already_read"
			if sent > 1 || (sent == 1) != want || (reply["sent"] == true) != want ||
				thread.Unread != before || entry.Unread != unread || thread.readMarkMS != 0 {
				t.Fatal("wrong receipt or unread change", reply)
			}
		})
	}
}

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

func TestHistoryReadTiedGroupMessages(t *testing.T) {
	for _, tc := range []struct {
		name        string
		first, next *uint64
		want        [2]string
	}{
		{"reversed", new(uint64(42)), new(uint64(41)), [2]string{"a", "b"}},
		{"missing", nil, nil, [2]string{"b", "a"}},
		{"incomplete", new(uint64(42)), nil, [2]string{"b", "a"}},
		{"equal", new(uint64(42)), new(uint64(42)), [2]string{"b", "a"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := offline(t)
			s.phase = "ready"
			group := types.NewJID("900", types.GroupServer)
			senders := map[string]string{"a": "111@s.whatsapp.net", "b": "222@s.whatsapp.net"}
			chat := &waHistorySync.Conversation{ID: new(group.String()), LastMsgTimestamp: new(uint64(123)), UnreadCount: new(uint32(1))}
			add := func(id, sender string, stamp uint64, order *uint64) {
				chat.Messages = append(chat.Messages, &waHistorySync.HistorySyncMsg{MsgOrderID: order, Message: &waWeb.WebMessageInfo{
					Key:              &waCommon.MessageKey{ID: new(id), Participant: new(sender)},
					MessageTimestamp: new(stamp), Message: &waE2E.Message{Conversation: new("body")},
				}})
			}
			add("b", senders["b"], 123, tc.first)
			add("a", senders["a"], 123, tc.next)
			for i := 1; i < pageSize; i++ {
				add(fmt.Sprint(i), senders["a"], uint64(i), nil)
			}
			history := &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{chat}}
			s.syncHistory(history)
			thread := s.book.lookup(group)
			if thread.Unread != 1 || thread.byID[tc.want[0]].Unread || !thread.byID[tc.want[1]].Unread {
				t.Fatal("one unread message must be the last incoming row")
			}
			chat.UnreadCount = new(uint32(2))
			s.syncHistory(history)
			page := thread.history(nil)
			rows := page["items"].([]message)
			if len(rows) != pageSize || page["cursor"].(*string) == nil || rows[pageSize-2].ID != tc.want[0] ||
				rows[pageSize-1].ID != tc.want[1] || thread.Unread != 2 || *thread.Preview != tc.want[1] {
				t.Fatal("wrong message order, unread count or preview")
			}
			var receipts, markers []string
			s.markRead = func(_ context.Context, ids []string, _ time.Time, jid, sender types.JID, _ ...types.ReceiptType) error {
				if len(ids) != 1 || jid != group || sender.String() != senders[ids[0]] {
					t.Fatalf("unexpected receipt for %v", ids)
				}
				receipts = append(receipts, ids[0])
				return nil
			}
			s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
				action := patch.Mutations[0].Value.GetMarkChatAsReadAction()
				markers = append(markers, action.GetMessageRange().GetMessages()[0].GetKey().GetID())
				return nil
			}
			for i, id := range tc.want {
				result := s.execute(t.Context(), request{Op: "read_message", Chat: thread.ID, ID: id})
				if result["unread"] != 1-i || !slices.Equal(receipts, tc.want[:i+1]) || len(markers) != i ||
					thread.byID[id].Unread || thread.byID[tc.want[1]].Unread != (i == 0) {
					t.Fatalf("read %q: result %v, receipts %v, markers %v", id, result, receipts, markers)
				}
			}
			if markers[0] != tc.want[1] {
				t.Fatal("chat marker missed the final message")
			}
		})
	}
}

func TestReconcileCachedHistoryOrder(t *testing.T) {
	for _, mode := range []string{"complete", "unknown", "equal", "duplicate", "omitted", "live", "unrelated-arrival"} {
		t.Run(mode, func(t *testing.T) {
			s := offline(t)
			s.phase = "ready"
			jid := parseAddress("111@s.whatsapp.net")
			thread := s.book.ensure(jid, 101)
			for _, id := range []string{"last", "old"} {
				thread.insert(&item{message: message{ID: id, Time: 101, Text: id}, author: jid}, true)
			}
			if mode == "omitted" {
				thread.insert(&item{message: message{ID: "omitted", Time: 101, Text: "body"}, author: jid}, true)
			}
			s.book, _ = historyCycle(t, &s.book)
			thread = s.book.lookup(jid)
			old, last := thread.byID["old"], thread.byID["last"]
			if thread.messages[0] != last || thread.messages[1] != old {
				t.Fatal("cache did not preserve the original order")
			}
			page := deviceReadPage(jid)
			chat := page.Conversations[0]
			a, b := chat.Messages[0], chat.Messages[1]
			a.Message.MessageTimestamp = new(uint64(101))
			a.MsgOrderID, b.MsgOrderID = new(uint64(20)), new(uint64(21))
			switch mode {
			case "unknown":
				b.MsgOrderID = nil
			case "equal":
				b.MsgOrderID = a.MsgOrderID
			case "duplicate":
				b.Message.Key.ID = a.Message.Key.ID
			case "live":
				s.event(sampleEvent(jid, "fresh", 101))
				chat.Messages = append(chat.Messages, &waHistorySync.HistorySyncMsg{MsgOrderID: new(uint64(19)), Message: &waWeb.WebMessageInfo{
					Key: &waCommon.MessageKey{ID: new("fresh")}, MessageTimestamp: new(uint64(101)),
					Message: &waE2E.Message{Conversation: new("body")},
				}})
			case "unrelated-arrival":
				s.event(sampleEvent(jid, "fresh", 102))
			}
			previous := slices.Clone(thread.messages)
			revision := thread.Revision
			s.syncHistory(page)
			if mode == "complete" || mode == "unrelated-arrival" {
				previous[0], previous[1] = old, last
				if thread.Revision == revision {
					t.Fatal("did not signal the repaired order")
				}
			}
			if !slices.Equal(thread.messages, previous) || thread.Preview == nil || *thread.Preview != previous[len(previous)-1].ID {
				t.Fatal("wrong cached order or preview after sync")
			}
			if mode == "live" || mode == "unrelated-arrival" {
				if !thread.byID["fresh"].Unread {
					t.Fatal("consumed live arrival")
				}
			}
			if mode != "complete" {
				return
			}
			revision = thread.Revision
			s.syncHistory(page)
			if revision != thread.Revision || !slices.Equal(thread.messages, previous) {
				t.Fatal("repeat sync changed a corrected order")
			}
			s.markRead = func(_ context.Context, ids []string, _ time.Time, _, _ types.JID, _ ...types.ReceiptType) error {
				if !slices.Equal(ids, []string{"old"}) {
					t.Fatalf("read crossed the selected row: %v", ids)
				}
				return nil
			}
			result := s.execute(t.Context(), request{Op: "read_message", Chat: thread.ID, ID: "old"})
			if result["unread"] != 1 || old.Unread || !last.Unread {
				t.Fatalf("wrong read boundary after order repair: %v", result)
			}
		})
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

func TestLateReadMarkerEcho(t *testing.T) {
	for _, mode := range []string{"confirmed", "partial", "before-retry", "during-retry", "arrival", "reminder", "replay", "wrong-chat", "wrong-range", "no-id"} {
		t.Run(mode, func(t *testing.T) {
			s := offline(t)
			s.phase = "ready"
			jid := parseAddress("111@s.whatsapp.net")
			page := deviceReadPage(jid)
			if mode == "partial" {
				page.Conversations[0].UnreadCount = new(uint32(4))
			}
			s.syncHistory(page)
			thread := s.book.lookup(jid)
			var echo *events.MarkChatAsRead
			receipts, markers := 0, 0
			s.markRead = func(_ context.Context, ids []string, _ time.Time, _, _ types.JID, _ ...types.ReceiptType) error {
				receipts++
				if !slices.Equal(ids, []string{"last", "old"}) {
					t.Fatal("wrong receipt boundary")
				}
				return nil
			}
			s.sendReadState = func(_ context.Context, patch appstate.PatchInfo) error {
				markers++
				if echo == nil {
					echo = &events.MarkChatAsRead{JID: jid, Timestamp: patch.Timestamp, Action: patch.Mutations[0].Value.GetMarkChatAsReadAction()}
				} else if mode == "during-retry" {
					s.event(echo)
				}
				return context.DeadlineExceeded
			}
			req := request{Op: "read_message", Chat: thread.ID, ID: "last"}
			if result := s.execute(t.Context(), req); result["retry_marker"] != true {
				t.Fatalf("no marker to retry: %v", result)
			}
			if mode == "before-retry" {
				s.event(echo)
			}
			req.Value = new(true)
			result := s.execute(t.Context(), req)
			snapshot := func() summary { return s.book.snapshot(s.account, 40)["items"].([]summary)[0] }
			if mode == "before-retry" || mode == "during-retry" {
				if result["sync_failed"] == true || result["unread"] != 0 || snapshot().Unread != 0 || receipts != 1 ||
					(mode == "before-retry" && markers != 1) || (mode == "during-retry" && markers != 2) {
					t.Fatalf("lost confirmation around retry: %v", result)
				}
				return
			}
			if markers != 2 || result["sync_failed"] != true || snapshot().Unread == 0 {
				t.Fatalf("unexpected second attempt: %v", result)
			}
			switch mode {
			case "arrival":
				s.event(sampleEvent(jid, "fresh", 101))
			case "reminder":
				thread.setRead(false)
			case "replay":
				echo.FromFullSync = true
			case "wrong-chat":
				echo.Action.MessageRange.Messages[0].Key.RemoteJID = new("222@s.whatsapp.net")
			case "wrong-range":
				echo.Action.MessageRange.LastMessageTimestamp = new(int64(102))
			case "no-id":
				echo.Action.MessageRange.Messages = nil
			}
			s.event(echo)
			revision := thread.Revision
			s.event(echo)
			if receipts != 1 || markers != 2 || revision != thread.Revision {
				t.Fatal("duplicate echo triggered another update")
			}
			row := snapshot()
			if mode == "confirmed" || mode == "partial" {
				if row.Unread != 0 || thread.pendingRead != nil || thread.readMarkMS != echo.Timestamp.UnixMilli() {
					t.Fatal("late echo did not settle the confirmed read")
				}
			} else if row.Unread != 1 || row.MarkedUnread != (mode == "reminder") ||
				mode == "arrival" && !thread.byID["fresh"].Unread {
				t.Fatal("late echo crossed a read boundary")
			}
		})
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
