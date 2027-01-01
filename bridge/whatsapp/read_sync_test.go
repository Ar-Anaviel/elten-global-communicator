package main

import (
	"context"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func passiveReads(t *testing.T) *session {
	t.Helper()
	s := offline(t)
	s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		t.Fatal("passive read reconciliation sent a receipt")
		return nil
	}
	s.sendReadState = func(context.Context, appstate.PatchInfo) error {
		t.Fatal("passive read reconciliation changed server state")
		return nil
	}
	return s
}

func TestLinkedSendOnlyClearsStrictlyOlderRows(t *testing.T) {
	s := passiveReads(t)
	jid, self := parseAddress("111@s.whatsapp.net"), parseAddress("222@s.whatsapp.net")
	s.event(sampleEvent(jid, "old", 100))
	s.event(sampleEvent(jid, "tie", 101))
	s.event(sampleEvent(jid, "new", 102))
	s.event(sampleEvent(self, "old", 100))
	thread := s.book.lookup(jid)
	thread.setRead(false)
	before := thread.Revision
	reply := sampleEvent(jid, "mine", 101)
	reply.Info.IsFromMe, reply.Info.Sender = true, self
	s.event(reply)
	if thread.Revision == before || thread.Unread != 2 || thread.byID["old"].Unread ||
		!thread.byID["tie"].Unread || !thread.byID["new"].Unread || !thread.manualUnread || s.book.lookup(self).Unread != 1 {
		t.Fatal("sent message crossed a time, chat or reminder boundary")
	}
	s.event(sampleEvent(jid, "late", 99))
	s.event(reply)
	if !thread.byID["late"].Unread {
		t.Fatal("duplicate send consumed a later arrival")
	}
	thread.confirmSent(&item{message: message{ID: "sent", Time: 103, Mine: true}, sent: true, author: self})
	if thread.Unread != 0 || !thread.manualUnread || thread.unreadCount() != 1 {
		t.Fatal("lost the explicit reminder")
	}
}

func TestCachedSentBoundaryAndPendingSend(t *testing.T) {
	for _, sent := range []bool{false, true} {
		a := newArchive()
		jid, self := parseAddress("111@s.whatsapp.net"), parseAddress("222@s.whatsapp.net")
		thread := a.ensure(jid, 100)
		thread.insert(&item{message: message{ID: "old", Text: "earlier", Time: 100}, author: jid}, true)
		thread.insert(&item{message: message{ID: "tie", Text: "same", Time: 101}, author: jid}, true)
		thread.insert(&item{message: message{ID: "mine", Text: "answer", Time: 101, Mine: true}, author: self, sent: sent}, false)
		thread.setRead(false)
		restored, _ := historyCycle(t, &a)
		got := restored.lookup(jid)
		if got.byID["old"].Unread == sent || !got.byID["tie"].Unread || !got.manualUnread {
			t.Fatal("cache treated a pending send or a tied timestamp as conclusive")
		}
	}
}

func TestLinkedConfirmationOfPendingSendAndPartialHistory(t *testing.T) {
	s := passiveReads(t)
	jid, self := parseAddress("111@s.whatsapp.net"), parseAddress("222@s.whatsapp.net")
	page := deviceReadPage(jid)
	page.Conversations[0].UnreadCount = new(uint32(4))
	s.syncHistory(page)
	thread := s.book.lookup(jid)
	thread.insert(&item{message: message{ID: "reply", Time: 100, Mine: true}, author: self}, false)
	if thread.Unread != 4 {
		t.Fatal("pending send marked a partial history as read")
	}
	s.event(sampleEvent(jid, "later", 104))
	reply := sampleEvent(jid, "reply", 103)
	reply.Info.IsFromMe, reply.Info.Sender = true, self
	s.event(reply)
	if thread.Unread != 1 || !thread.byID["later"].Unread || !thread.byID["reply"].sent {
		t.Fatal("linked confirmation ignored earlier rows or lost a newer message")
	}
}

func TestOlderUndatedPageCannotReplaceRestoredCount(t *testing.T) {
	s := passiveReads(t)
	jid := parseAddress("111@s.whatsapp.net")
	s.event(sampleEvent(jid, "latest", 120))
	s.book, _ = historyCycle(t, &s.book)
	page := deviceReadPage(jid)
	page.Conversations[0].LastMsgTimestamp = nil
	page.Conversations[0].UnreadCount = new(uint32(0))
	s.syncHistory(page)
	thread := s.book.lookup(jid)
	if thread.Unread != 1 || !thread.byID["latest"].Unread {
		t.Fatal("older page overwrote the latest cached message's status")
	}
}

func deviceReadPage(jid types.JID) *waHistorySync.HistorySync {
	chat := &waHistorySync.Conversation{ID: new(jid.String()), UnreadCount: new(uint32(2)), LastMsgTimestamp: new(uint64(101))}
	for index, id := range []string{"old", "last"} {
		chat.Messages = append(chat.Messages, &waHistorySync.HistorySyncMsg{Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new(id)}, MessageTimestamp: new(uint64(100 + index)),
			Message: &waE2E.Message{Conversation: new("body")},
		}})
	}
	return &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{chat}}
}

func TestDeviceReadBeforeHistoryAndDuringResume(t *testing.T) {
	for _, before := range []bool{false, true} {
		for _, action := range []string{"sync", "read", "played"} {
			s := passiveReads(t)
			jid := parseAddress("111@s.whatsapp.net")
			page := deviceReadPage(jid)
			if !before {
				s.syncHistory(page)
				s.book, _ = historyCycle(t, &s.book)
			}
			switch action {
			case "sync":
				s.event(readRange(jid, 101))
			case "read", "played":
				receipt := &events.Receipt{MessageSource: types.MessageSource{Chat: jid}, Type: types.ReceiptTypeReadSelf, MessageIDs: []string{"last"}}
				if action == "played" {
					receipt.Type = types.ReceiptTypePlayedSelf
				}
				s.event(receipt)
			}
			if before && len(s.book.chats) != 0 {
				t.Fatal("an early read created a chat")
			}
			s.syncHistory(page)
			thread := s.book.lookup(jid)
			if thread.byID["last"].Unread || thread.byID["old"].Unread != (action == "played") || len(s.book.pendingReads) != 0 {
				t.Fatalf("misapplied %s, before history = %t", action, before)
			}
			if action != "played" && thread.unreadCount() != 0 {
				t.Fatal("replayed history restored a read chat")
			}
		}
	}
}

func TestDatedDeviceReadOvertakenByNewerMessage(t *testing.T) {
	s := passiveReads(t)
	jid := parseAddress("111@s.whatsapp.net")
	s.event(sampleEvent(jid, "old", 100))
	s.event(sampleEvent(jid, "last", 101))
	s.event(sampleEvent(jid, "tie", 101))
	s.event(sampleEvent(jid, "new", 102))
	marker := readRange(jid, 101)
	marker.FromFullSync = false
	s.event(marker)
	thread := s.book.lookup(jid)
	if thread.Unread != 2 || thread.byID["old"].Unread || thread.byID["last"].Unread ||
		!thread.byID["tie"].Unread || !thread.byID["new"].Unread {
		t.Fatal("late device read crossed its boundary or missed an earlier message")
	}
	s.event(sampleEvent(jid, "arrived-late", 99))
	s.event(marker)
	if thread.Unread != 3 || !thread.byID["arrived-late"].Unread {
		t.Fatal("replayed device read consumed a later arrival")
	}
}

func TestDeviceReadGuardsStaleManualAndConcurrentChanges(t *testing.T) {
	s := passiveReads(t)
	jid := parseAddress("111@s.whatsapp.net")
	s.event(sampleEvent(jid, "last", 101))
	thread := s.book.lookup(jid)
	s.event(&events.MarkChatAsRead{JID: jid, Action: &waSyncAction.MarkChatAsReadAction{Read: new(true)}})
	s.event(readRange(jid, 101))
	if thread.Unread != 1 {
		t.Fatal("an empty or historical marker consumed a live message")
	}
	marker := readRange(jid, 101)
	marker.FromFullSync = false
	marker.Timestamp = time.Unix(120, 0)
	marker.Action.Read = new(false)
	s.event(marker)
	marker.Action.Read = new(true)
	marker.Timestamp = time.Unix(115, 0)
	s.event(marker)
	s.event(&events.Receipt{MessageSource: types.MessageSource{Chat: jid}, Type: types.ReceiptTypeReadSelf, MessageIDs: []string{"last"}})
	if !thread.manualUnread || thread.Unread != 0 || thread.unreadCount() != 1 {
		t.Fatal("late read removed a newer manual reminder")
	}
	marker.Timestamp = time.Unix(125, 0)
	s.event(marker)
	if thread.unreadCount() != 0 {
		t.Fatal("newer explicit chat read failed to clear the reminder")
	}
	s.event(sampleEvent(jid, "new", 130))
	marker.Action.MessageRange.Messages[0].Key.ID = new("new")
	marker.Action.MessageRange.Messages[0].Timestamp = new(int64(130))
	marker.Action.MessageRange.LastMessageTimestamp = new(int64(130))
	marker.Timestamp = time.Unix(135, 0)
	marker.Action.MessageRange.Messages[0].Key.RemoteJID = new("999@s.whatsapp.net")
	s.event(marker)
	if !thread.byID["new"].Unread {
		t.Fatal("wrong thread applied")
	}
}

func TestLinkedReadThroughAliasDoesNotSurviveDeletion(t *testing.T) {
	s := passiveReads(t)
	pn, lid := parseAddress("111@s.whatsapp.net"), parseAddress("123@lid")
	s.event(sampleEvent(pn, "last", 100))
	s.event(&events.Receipt{MessageSource: types.MessageSource{Chat: lid, RecipientAlt: pn, IsFromMe: true},
		Type: types.ReceiptTypeRead, MessageIDs: []string{"last", "later"}})
	if s.book.lookup(pn).Unread != 0 || len(s.book.pendingReads) != 1 {
		t.Fatal("linked device's alternate chat address ignored")
	}
	s.event(&events.DeleteChat{JID: pn})
	s.event(sampleEvent(pn, "later", 110))
	if s.book.lookup(pn).Unread != 1 || len(s.book.pendingReads) != 0 {
		t.Fatal("deleted chat's pending read reached a replacement")
	}
}
