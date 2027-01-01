package main

import (
	"bytes"
	"context"
	"os"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func historyDevice(t *testing.T, root, profile string) *session {
	t.Helper()
	v := testVault(t, root, profile)
	if saved, err := v.exists(); err != nil {
		t.Fatal(err)
	} else if !saved {
		s := testLinkedDevice(t)
		s.vault = v
		if err := v.save(s.db, false); err != nil {
			t.Fatal(err)
		}
		s.remembered = true
		return s
	}
	data, err := v.read()
	if err != nil {
		t.Fatal(err)
	}
	defer clear(data)
	s, err := openSession(data)
	if err != nil {
		t.Fatal(err)
	}
	s.vault = v
	s.remembered = true
	s.restoreHistory()
	t.Cleanup(func() {
		if !s.stopping.Load() {
			s.close()
		}
	})
	// Do not connect this synthetic client or start real recovery.
	return s
}

func TestDeleteCheckpointsBeforeResponseAndSurvivesEncryptedRestart(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("c", 64)
	s := historyDevice(t, root, profile)
	jid := types.NewJID("56001", types.DefaultUserServer)
	s.event(&events.Connected{})
	s.event(sampleEvent(jid, "persistent", 1450000000))
	late := sampleEvent(jid, "remove", 1450000001)
	s.event(late)
	s.saveChanges()
	c := s.book.lookup(jid)
	r := deleteReq(s, c, c.byID["remove"], "me")
	if got := s.deleteMessage(t.Context(), c, r, func(context.Context, appstate.PatchInfo) error { return nil }, nil); got["ok"] != true {
		t.Fatal(got)
	}
	// No close or timer has had an opportunity to checkpoint the new state.
	data, err := s.historyVault().loadHistory()
	defer clear(data)
	if err != nil || len(data) < 2 {
		t.Fatal("missing immediate checkpoint")
	}
	book, err := parseHistory(data[1:])
	if err != nil || !book.deleted(jid, "remove") || book.lookup(jid).byID["remove"] != nil {
		t.Fatal("stale on disk")
	}
	if !s.close() {
		t.Fatal("close")
	}
	s = historyDevice(t, root, profile)
	s.event(late)
	c = s.book.lookup(jid)
	if c == nil || c.byID["remove"] != nil || c.byID["persistent"] == nil || c.Unread != 1 {
		t.Fatal("stale on restart")
	}
	other := historyDevice(t, t.TempDir(), strings.Repeat("d", 64))
	other.event(late)
	if other.book.lookup(jid).byID["remove"] == nil {
		t.Fatal("another profile inherited deletion")
	}
}

func TestRevokeSurvivesEncryptedHistoryRestart(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("b", 64)
	s := historyDevice(t, root, profile)
	jid := types.NewJID("56001", types.DefaultUserServer)
	s.event(&events.Connected{})
	original := sampleEvent(jid, "revoked", 1450000000)
	s.event(original)
	s.saveChanges()
	s.event(senderRevoke(jid, jid, original.Info.ID, 1450000200))
	if !s.close() {
		t.Fatal("close")
	}
	s = historyDevice(t, root, profile)
	data, err := s.historyVault().loadHistory()
	defer clear(data)
	if err != nil || bytes.Contains(data, []byte(original.Message.GetConversation())) {
		t.Fatal("retained revoked text")
	}
	s.event(original)
	chat := s.book.lookup(jid)
	if chat == nil || len(chat.messages) != 1 || !chat.messages[0].Deleted || chat.messages[0].Time != 1450000000 || chat.Unread != 0 {
		t.Fatal("late delivery after restart displaced a marker")
	}
}

func TestMediaSurvivesActualEncryptedHistoryRestart(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("a", 64)
	s := historyDevice(t, root, profile)
	jid := types.NewJID("56001", types.DefaultUserServer)
	ev := sampleEvent(jid, "voice-note", 1450000000)
	key := bytes.Repeat([]byte{7}, 32)
	ev.Message = &waE2E.Message{AudioMessage: &waE2E.AudioMessage{
		PTT: new(true), Mimetype: new("audio/ogg; codecs=opus"), Seconds: new(uint32(4)),
		DirectPath: new(samplePath), FileLength: new(uint64(123)), MediaKey: key,
		FileSHA256: bytes.Repeat([]byte{2}, 32), FileEncSHA256: bytes.Repeat([]byte{3}, 32)}}
	s.event(ev)
	if !s.close() {
		t.Fatal("close")
	}
	disk, err := os.ReadFile(s.vault.historyPath())
	if err != nil || len(disk) == 0 || bytes.Contains(disk, key) || bytes.Contains(disk, []byte(samplePath)) ||
		bytes.Contains(disk, []byte("BwcHBwcHBwcHBw")) {
		t.Fatal("media details were not protected")
	}
	s = historyDevice(t, root, profile)
	chat := s.book.lookup(jid)
	if chat == nil || chat.byID[ev.Info.ID] == nil {
		t.Fatal("missing conversation")
	}
	file := chat.byID[ev.Info.ID].download
	if file == nil || file.path != samplePath || !bytes.Equal(file.key, key) {
		t.Fatal("unable to recover sealed media details")
	}
}

func TestHistoryDeviceResumeCycle(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("a", 64)
	s := historyDevice(t, root, profile)
	j := types.NewJID("56001", types.DefaultUserServer)
	s.event(sampleEvent(j, "one", 1450000000))
	s.saveChanges()
	if s.storageFailed.Load() || s.history.failed.Load() {
		t.Fatal("failed to save")
	}
	s.event(sampleEvent(j, "two", 1450000001))
	if !s.close() {
		t.Fatal("close")
	}
	disk, err := os.ReadFile(s.vault.historyPath())
	if err != nil || len(disk) == 0 || bytes.Contains(disk, []byte("Marta")) || bytes.Contains(disk, []byte("Cześć")) || bytes.Contains(disk, []byte(j.String())) {
		t.Fatal("unprotected cache", err)
	}
	s = historyDevice(t, root, profile)
	if s.recovery != "" || s.history.failed.Load() || s.client.IsConnected() || !s.client.EmitAppStateEventsOnFullSync {
		t.Fatal("restore state")
	}
	s.event(&events.Connected{})
	srv := &server{active: s, localAppData: root}
	rows := srv.execute(request{Op: "snapshot", Limit: 40})["items"].([]summary)
	if len(rows) != 1 || rows[0].Title != "Marta" || rows[0].Unread != 2 || *rows[0].Preview != "two" {
		t.Fatal("chat summary not restored")
	}
	page := srv.execute(request{Op: "history", Chat: j.String()})["items"].([]message)
	if len(page) != 2 || page[0].Text != "Cześć" || page[1].ID != "two" {
		t.Fatal("messages not restored")
	}
	s.event(&events.DeleteForMe{ChatJID: j, MessageID: "one"})
	s.event(&events.DeleteChat{JID: j})
	if srv.close(false)["ok"] != true {
		t.Fatal("close after delete")
	}
	s = historyDevice(t, root, profile)
	if s.history.failed.Load() || len(s.book.chats) != 0 || s.recovery != "" {
		t.Fatal("deleted chat resurrected or recovery scheduled")
	}
	s.close()
	if got := srv.storage(request{Op: "forget", Profile: profile}); got["ok"] != true {
		t.Fatal(got)
	}
	for _, path := range []string{s.vault.historyPath(), s.vault.path} {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatal("forget left private data")
		}
	}
}

func TestHistoryPartialResume(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("a", 64)
	s := historyDevice(t, root, profile)
	j := types.NewJID("21311", types.DefaultUserServer)
	c := s.book.ensure(j, 111)
	c.recovered, c.ReadOnly, c.Title = true, true, "Ola"
	s.recovery = "partial"
	s.checkpointHistory()
	s.restoreHistory()
	if s.recovery != "pending" || len(s.book.chats) != 0 {
		t.Fatal("an incomplete restore permanently hid a conversation")
	}
	c = s.book.ensure(j, 111)
	c.recovered, c.ReadOnly, c.Title = true, true, "Ola"
	c.oldest = &types.MessageInfo{MessageSource: types.MessageSource{Chat: j}, ID: "first", Timestamp: time.Unix(111, 0)}
	s.recovery = "partial"
	s.close()
	s = historyDevice(t, root, profile)
	c = s.book.lookup(j)
	if s.recovery != "partial" || c == nil || !c.ReadOnly || c.oldest == nil || c.oldest.ID != "first" {
		t.Fatal("partial chat list did not survive a reconnect")
	}
}

func TestHistoryCacheBoundToDevice(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("b", 64)
	s := historyDevice(t, root, profile)
	s.event(sampleEvent(types.NewJID("10002", types.DefaultUserServer), "first", 1450000000))
	s.close()
	bytesOnDisk, err := os.ReadFile(s.vault.historyPath())
	if err != nil {
		t.Fatal(err)
	}
	// Two unrelated devices in different directories with an identical profile and JID.
	second := historyDevice(t, t.TempDir(), profile)
	if err := os.WriteFile(second.vault.historyPath(), bytesOnDisk, 0600); err != nil {
		t.Fatal(err)
	}
	second.restoreHistory()
	if len(second.book.chats) != 0 || !second.history.failed.Load() || second.recovery != "pending" {
		t.Fatal("another device's cache accepted")
	}
	bytesOnDisk[len(bytesOnDisk)/2] ^= 1
	if err := os.WriteFile(s.vault.historyPath(), bytesOnDisk, 0600); err != nil {
		t.Fatal(err)
	}
	damaged := historyDevice(t, root, profile)
	if damaged.recovery != "pending" || !damaged.history.failed.Load() || len(damaged.book.chats) != 0 {
		t.Fatal("corrupt cache failed open")
	}
	if _, err := damaged.vault.read(); err != nil {
		t.Fatal("session affected by corrupt cache")
	}
}

func TestHistoryMissingDoesNotInvalidatePairing(t *testing.T) {
	s := historyDevice(t, t.TempDir(), strings.Repeat("a", 64))
	s.restoreHistory()
	if s.history.failed.Load() || s.recovery != "pending" || !s.client.EmitAppStateEventsOnFullSync || !s.saved() {
		t.Fatal("missing legacy history")
	}
	if err := os.Mkdir(s.vault.historyPath()+".new", 0700); err != nil {
		t.Fatal(err)
	}
	s.event(sampleEvent(types.NewJID("30303", types.DefaultUserServer), "new", 1450000000))
	s.saveChanges()
	page := s.execute(t.Context(), request{Op: "snapshot", Limit: 40})
	if page["ok"] != true || page["cache_error"] != true || page["recovery"] != "pending" || len(page["items"].([]summary)) != 1 {
		t.Fatal("failed checkpoint hid a live chat")
	}
	if _, err := s.vault.read(); err != nil {
		t.Fatal("lost session")
	}
}

func TestOlderUsesOnlyOwnDeviceHistoryRequest(t *testing.T) {
	s := testLinkedDevice(t)
	j := types.NewJID("12001", types.DefaultUserServer)
	thread := s.book.ensure(j, 111)
	count := 0
	send := func(ctx context.Context, m *waE2E.Message) (whatsmeow.SendResponse, error) {
		count++
		req := m.GetProtocolMessage().GetPeerDataOperationRequestMessage().GetHistorySyncOnDemandRequest()
		if req.GetChatJID() != j.String() || req.GetOldestMsgID() != "anchor" || req.GetOldestMsgTimestampMS() != 111 || req.GetOldestMsgFromMe() || req.GetOnDemandMsgCount() != 50 {
			t.Fatal("wrong request")
		}
		return whatsmeow.SendResponse{}, nil
	}
	if s.requestOlder(t.Context(), thread, send)["error"] != "unavailable" {
		t.Fatal("fabricated a message key")
	}
	thread.oldest = &types.MessageInfo{MessageSource: types.MessageSource{Chat: j}, ID: "anchor", Timestamp: time.Unix(111, 0)}
	thread.recovered = true
	thread.ReadOnly = true
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if s.requestOlder(ctx, thread, send)["error"] != "timeout" || count != 0 {
		t.Fatal("cancelled request was sent")
	}
	if s.requestOlder(t.Context(), thread, send)["ok"] != true || s.requestOlder(t.Context(), thread, send)["error"] != "busy" {
		t.Fatal("anchor or retry")
	}
	s.event(sampleEvent(j, "later", 150))
	if thread.recovered || thread.oldest != nil {
		t.Fatal("real message will be skipped")
	}
	older := &waHistorySync.HistorySync{SyncType: waHistorySync.HistorySync_ON_DEMAND.Enum(), Conversations: []*waHistorySync.Conversation{{
		ID: new(j.String()), UnreadCount: new(uint32(15)), Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new("anchor")}, MessageTimestamp: new(uint64(111)), Message: &waE2E.Message{Conversation: new("previous")},
		}}},
	}}}
	s.syncHistory(older)
	if thread.Unread != 1 || thread.Time != 150 || len(thread.messages) != 2 || !thread.ReadOnly || thread.messages[0].Unread {
		t.Fatal("on-demand replay replaced live state")
	}
	thread.nextOlder = time.Time{}
	if s.requestOlder(t.Context(), thread, send)["ok"] != true || count != 2 {
		t.Fatal("oldest known item")
	}
	s.event(&events.DeleteChat{JID: j})
	s.syncHistory(older)
	if s.book.lookup(j) != nil || s.requestOlder(t.Context(), thread, send)["error"] != "unavailable" || count != 2 {
		t.Fatal("stale request resurrected deleted chat")
	}
	srv := &server{active: s}
	if srv.execute(request{Op: "older", Chat: j.String(), ID: "supplied"})["error"] != "format" {
		t.Fatal("accepted injected key")
	}
}
