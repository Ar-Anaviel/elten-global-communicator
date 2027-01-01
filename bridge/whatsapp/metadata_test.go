package main

import (
	"bytes"
	"context"
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"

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

func TestSelectedThreadSnapshotAndReceipts(t *testing.T) {
	s := offline(t)
	group := types.NewJID("111-222", types.GroupServer)
	peer := types.NewJID("99112233", types.HiddenUserServer)
	pn := types.NewJID("123456789", types.DefaultUserServer)
	chat := s.book.ensure(group, 110)
	chat.insert(&item{message: message{ID: "first", Time: 109, Mine: true, Text: "excluded"}, sent: true}, false)
	chat.insert(&item{message: message{ID: "latest", Time: 110, Mine: true, Text: "excluded"}, sent: true}, false)
	other := s.book.ensure(types.NewJID("123", types.DefaultUserServer), 1)
	snapshot := func(selected string) summary {
		r := s.execute(context.Background(), request{Op: "snapshot", Chat: selected, Limit: 40})
		rows := r["items"].([]summary)
		if !rows[0].Group || rows[1].Group || rows[1].States != nil || rows[1].LastMine != nil {
			t.Fatal("unrelated metadata in snapshot")
		}
		return rows[0]
	}
	if snapshot("").States != nil || snapshot("missing").States != nil {
		t.Fatal("states without selection")
	}
	before := snapshot(chat.ID)
	if before.LastMine == nil || !*before.LastMine || before.LastStatus != "SUCCESS" || len(*before.States) != 2 {
		t.Fatal("missing sent state")
	}
	receipt := &events.Receipt{MessageSource: types.MessageSource{Chat: group, Sender: peer}, MessageIDs: []string{"first"}, Type: types.ReceiptTypeDelivered}
	s.event(receipt)
	delivery := snapshot(chat.ID)
	if delivery.Revision <= before.Revision || (*delivery.States)[0].Status != "DELIVERED" || delivery.LastStatus != "SUCCESS" || (*before.States)[0].Status != "SUCCESS" {
		t.Fatal("older receipt or detached snapshot mismatch")
	}
	receipt.Type = types.ReceiptTypeRead
	receipt.Timestamp = time.Unix(250, 0)
	receipt.MessageIDs = []string{"first", "latest"}
	s.event(receipt)
	seen := snapshot(chat.ID)
	if seen.LastStatus != "READ" || seen.Revision <= delivery.Revision {
		t.Fatal("read status missing")
	}
	s.event(receipt)
	if snapshot(chat.ID).Revision != seen.Revision {
		t.Fatal("replayed receipt changed revision")
	}
	s.event(&events.PushName{JID: peer, JIDAlt: pn, NewPushName: "Marta"})
	receipt.Sender = pn
	s.event(receipt)
	s.event(&events.GroupInfo{JID: group, Name: &types.GroupName{Name: "Zespół"}})
	updated := snapshot(chat.ID)
	if updated.Title != "Zespół" || updated.Revision <= seen.Revision || other.Revision != 1 {
		t.Fatal("bad revision or group title")
	}
	info := chat.byID["first"].info()
	if !slices.Equal(info["delivered_at"].([]int64), []int64{0}) {
		t.Fatal("synthesized a delivery timestamp from the read event")
	}
	names := info["readers"].([]reader)
	if len(names) != 1 || names[0].Name != "Marta" || len(info["delivered"].([]string)) != 1 || info["delivered"].([]string)[0] != "Marta" || info["status"] != "SUCCESS" || info["message"].(message).Status != "READ" {
		t.Fatal("bad alias merge or info protocol")
	}
	receipt.Type = types.ReceiptTypeDelivered
	receipt.Timestamp = time.Unix(230, 0)
	s.event(receipt)
	if !slices.Equal(chat.byID["first"].info()["delivered_at"].([]int64), []int64{230}) {
		t.Fatal("missing timestamp after a late delivery receipt")
	}
	if snapshot(chat.ID).LastStatus != "READ" {
		t.Fatal("late delivery downgraded read")
	}
	raw, _ := json.Marshal(updated.States)
	if strings.Contains(string(raw), "excluded") {
		t.Fatal("message body in snapshot")
	}
	var records []map[string]any
	if err := json.Unmarshal(raw, &records); err != nil || len(records) != 2 {
		t.Fatal("bad state array")
	}
	for _, record := range records {
		for key := range record {
			switch key {
			case "id", "sender", "mine", "status", "unread":
			default:
				t.Fatalf("unexpected state field %s", key)
			}
		}
	}
}

func TestSnapshotIncludesOneExactOlderContact(t *testing.T) {
	book := newArchive()
	recent := book.ensure(types.NewJID("111", types.DefaultUserServer), 300)
	group := book.ensure(types.NewJID("222-333", types.GroupServer), 200)
	contact := book.ensure(types.NewJID("444", types.HiddenUserServer), 100)
	pn := types.NewJID("123456789", types.DefaultUserServer)
	book.link(pn, contact.chat)
	contact.insert(&item{message: message{ID: "older", Time: 99}, author: contact.chat}, true)
	contact.insert(&item{message: message{ID: "sent", Time: 100, Mine: true}}, false)

	result := book.snapshot("fixture", 1, contact.ID)
	rows := result["items"].([]summary)
	if len(rows) != 2 || rows[0].ID != recent.ID || rows[0].States != nil || rows[1].ID != contact.ID ||
		rows[1].States == nil || result["more"] != true {
		t.Fatal("selected chat replaced a regular row or hid remaining chats")
	}
	states := *rows[1].States
	if len(states) != 2 || states[0].ID != "older" || !states[0].Unread || states[1].Unread {
		t.Fatal("missing or misplaced unread state")
	}
	contact.acknowledge(contact.byID["older"])
	result = book.snapshot("fixture", 2, contact.ID)
	rows = result["items"].([]summary)
	if len(rows) != 3 || rows[1].ID != group.ID || rows[2].ID != contact.ID || result["more"] != false ||
		(*rows[2].States)[0].Unread || !states[0].Unread {
		t.Fatal("selected chat left a phantom next page or stale unread state")
	}
	encoded, err := json.Marshal(rows[2].States)
	if err != nil || !bytes.Contains(encoded, []byte(`"unread":false`)) {
		t.Fatal("an explicit read flag is needed to distinguish older bridges")
	}
	if rows := book.snapshot("fixture", 2, recent.ID)["items"].([]summary); len(rows) != 2 || rows[0].States == nil || rows[1].States != nil {
		t.Fatal("duplicated a contact already on the page")
	}
	checkSingle := func(selected ...string) {
		t.Helper()
		result := book.snapshot("fixture", 1, selected...)
		page := result["items"].([]summary)
		if len(page) != 1 || page[0].ID != recent.ID || page[0].States != nil || result["more"] != true {
			t.Fatal("invalid selection expanded the snapshot")
		}
	}
	checkSingle()
	checkSingle("missing")
	checkSingle(contact.ID + "\n")
	checkSingle(contact.ID, recent.ID)
	checkSingle(group.ID)
	checkSingle(pn.String())
	for _, excluded := range []*bool{&contact.archived, &contact.disappearing, &contact.ReadOnly} {
		*excluded = true
		checkSingle(contact.ID)
		*excluded = false
	}
	book.block(pn)
	checkSingle(contact.ID)
}

func TestHistoricalAckAndReceiptUpdates(t *testing.T) {
	s := offline(t)
	jid := types.NewJID("777", types.GroupServer)
	peer := types.NewJID("99999991", types.HiddenUserServer)
	web := &waWeb.WebMessageInfo{
		Key:                             &waCommon.MessageKey{ID: new("mine"), FromMe: new(true)},
		OriginalSelfAuthorUserJIDString: new("111@s.whatsapp.net"),
		Message:                         &waE2E.Message{Conversation: new("test")}, MessageTimestamp: new(uint64(100)),
	}
	data := &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{ID: new(jid.String()), Messages: []*waHistorySync.HistorySyncMsg{{Message: web}}}}}
	for _, step := range []struct {
		status waWeb.WebMessageInfo_Status
		want   string
	}{
		{waWeb.WebMessageInfo_PENDING, ""}, {waWeb.WebMessageInfo_SERVER_ACK, "SUCCESS"},
		{waWeb.WebMessageInfo_DELIVERY_ACK, "DELIVERED"}, {waWeb.WebMessageInfo_READ, "READ"}, {waWeb.WebMessageInfo_SERVER_ACK, "READ"},
	} {
		web.Status = new(step.status)
		if step.want == "SUCCESS" {
			web.MessageTimestamp = new(uint64(105))
		}
		s.syncHistory(data)
		rows := s.book.lookup(jid).history(nil)["items"].([]message)
		if len(rows) != 1 || rows[0].Status != step.want || rows[0].Time != int64(web.GetMessageTimestamp()) {
			t.Fatalf("bad history status for %s", step.want)
		}
	}
	entry := s.book.lookup(jid).byID["mine"]
	if len(entry.readers) != 0 || len(entry.delivered) != 0 || len(entry.deliveredAt) != 0 {
		t.Fatal("aggregate status invented a receipt")
	}
	web.UserReceipt = []*waWeb.UserReceipt{{UserJID: new(peer.String()), ReceiptTimestamp: new(int64(111)), PlayedTimestamp: new(int64(133))}}
	data.Pushnames = []*waHistorySync.Pushname{{ID: new(peer.String()), Pushname: new("Jan")}}
	s.syncHistory(data)
	info := entry.info()
	if len(info["readers"].([]reader)) != 0 || info["delivered"].([]string)[0] != "Jan" ||
		!slices.Equal(info["delivered_at"].([]int64), []int64{111}) {
		t.Fatal("missing historical receipt")
	}
	web.UserReceipt[0].ReadTimestamp = new(int64(122))
	s.syncHistory(data)
	if !slices.Equal(entry.info()["readers"].([]reader), []reader{{Name: "Jan", Time: 122}}) {
		t.Fatal("historical playback replaced the read time")
	}
	web.UserReceipt = nil
	web.MessageTimestamp = new(uint64(100))
	s.syncHistory(data)
	if entry.status() != "READ" || entry.Time != 105 || entry.readers[peer.String()].Time != 122 || entry.deliveredAt[peer.String()] != 111 {
		t.Fatal("an older sync overwrote the confirmed time, status or receipts")
	}
}

func TestTextSendServerTimeAndReceipts(t *testing.T) {
	s := offline(t)
	self, peer := parseAddress("111@s.whatsapp.net"), parseAddress("222@s.whatsapp.net")
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	chat := s.book.ensure(peer, 120)
	chat.insert(&item{message: message{ID: "other", Time: 120, Text: "other"}, author: peer}, true)
	req := request{Op: "send", Chat: chat.ID, Text: "test"}
	ack := whatsmeow.SendResponse{ID: "mine", Chat: peer, Sender: self}
	run := func() response {
		return s.send(t.Context(), chat, req, func(_ context.Context, _ types.JID, _ *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
			return ack, nil
		})
	}
	if run()["error"] != "uncertain" || len(chat.messages) != 1 {
		t.Fatal("missing server time accepted or replaced with the local clock")
	}
	// A linked device's copy and receipts beat our direct server response.
	early := &item{message: message{ID: ack.ID, Mine: true, Text: req.Text, Time: 110}, author: self, sent: true}
	early.deliveryReceipt(peer.String(), "Jan", 136)
	early.readReceipt(peer.String(), "Jan", 141)
	chat.insert(early, false)
	ack.Timestamp = time.Unix(130, 0)
	if run()["ok"] != true || len(chat.messages) != 2 || chat.messages[1] != early || chat.Time != 130 ||
		chat.Preview != nil || chat.Unread != 0 || chat.byID["other"].Unread || early.status() != "READ" {
		t.Fatal("server response did not correct the timeline in place")
	}
	restored, _ := historyCycle(t, &s.book)
	entry := restored.lookup(peer).byID[ack.ID]
	if entry.Time != 130 || entry.status() != "READ" || entry.readers[peer.String()].Time != 141 || entry.deliveredAt[peer.String()] != 136 {
		t.Fatal("server response or history persistence lost receipts")
	}
}

func TestDelayedEditPreservesNewerReads(t *testing.T) {
	a := newArchive()
	chat := a.ensure(parseAddress("777@g.us"), 100)
	entry := &item{message: message{ID: "mine", Mine: true, Time: 100, Text: "before"}, sent: true}
	chat.insert(entry, false)
	entry.readReceipt("111@lid", "Jan", 110)
	entry.readReceipt("222@lid", "Ada", 130)
	chat.applyEdit(entry, "after", 120050)
	if entry.status() != "READ" || len(entry.readers) != 1 || entry.readers["222@lid"].Time != 130 {
		t.Fatal("delayed edit discarded a receipt for the new text")
	}
}

func TestDeliveryTimestampsStayWithRecipients(t *testing.T) {
	s := offline(t)
	group := parseAddress("777@g.us")
	chat := s.book.ensure(group, 100)
	entry := &item{message: message{ID: "mine", Mine: true, Time: 100, Text: "hello"}, sent: true}
	chat.insert(entry, false)
	deliver := func(id, name string, at int64) {
		peer := parseAddress(id)
		s.book.put(peer, profile{saved: name})
		s.event(&events.Receipt{MessageSource: types.MessageSource{Chat: group, Sender: peer},
			MessageIDs: []string{"mine"}, Type: types.ReceiptTypeDelivered, Timestamp: time.Unix(at, 0)})
	}
	deliver("1111@lid", "Zosia", 143)
	deliver("2222@lid", "Ada", 141)
	deliver("3333@lid", "Ada", 120)
	deliver("4444@lid", "Jan", 0)
	deliver("1111@lid", "Zosia", 135)
	rev := chat.Revision
	for _, stamp := range []int64{135, 192, 0, -1} {
		deliver("1111@lid", "Zosia", stamp)
	}
	info := entry.info()
	if chat.Revision != rev || !slices.Equal(info["delivered"].([]string), []string{"Ada", "Ada", "Jan", "Zosia"}) ||
		!slices.Equal(info["delivered_at"].([]int64), []int64{120, 141, 0, 135}) || len(entry.readers) != 0 {
		t.Fatal("delivery order or timestamp changed on duplicate receipts")
	}
}

func TestDeliveryMergesAliasAndHistory(t *testing.T) {
	a := newArchive()
	group, lid, pn := parseAddress("777@g.us"), parseAddress("3333@lid"), parseAddress("4444@s.whatsapp.net")
	chat := a.ensure(group, 110)
	entry := &item{message: message{ID: "mine", Mine: true, Time: 110, Text: "hello"}}
	chat.insert(entry, false)
	entry.deliveryReceipt(lid.String(), "", 120)
	entry.deliveryReceipt(pn.String(), "Adam", 130)
	a.link(lid, pn)
	a.put(pn, profile{saved: "Adam"})
	a.refreshNames()
	if len(entry.deliveredAt) != 1 || entry.deliveredAt[pn.String()] != 120 || len(entry.delivered) != 1 {
		t.Fatal("lost earliest timestamp or duplicated recipient after linking")
	}
	update := &item{message: entry.message}
	update.deliveryReceipt(pn.String(), "Adam", 118)
	update.readReceipt(pn.String(), "Adam", 140)
	chat.insert(update, false)
	if entry.deliveredAt[pn.String()] != 118 || entry.readers[pn.String()].Time != 140 {
		t.Fatal("historical merge failed")
	}
}

func TestPlaybackDoesNotSupplyReadTime(t *testing.T) {
	s := offline(t)
	peer := parseAddress("721@s.whatsapp.net")
	chat := s.book.ensure(peer, 100)
	entry := &item{message: message{ID: "mine", Mine: true, Time: 100, Media: mediaDetails("voice", 100, 4)},
		author: parseAddress("999@s.whatsapp.net"), sent: true}
	chat.insert(entry, false)
	event := &events.Receipt{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, MessageIDs: []string{"mine"},
		Type: types.ReceiptTypePlayed, Timestamp: time.Unix(160, 0)}
	s.event(event)
	if entry.status() != "READ" || len(entry.readers) != 0 {
		t.Fatal("played timestamp reported as a read timestamp")
	}
	event.Type, event.Timestamp = types.ReceiptTypeRead, time.Unix(120, 0)
	s.event(event)
	b, data := historyCycle(t, &s.book)
	if b.lookup(peer).byID["mine"].readers[peer.String()].Time != 120 {
		t.Fatal("missing verified voice read timestamp")
	}
	legacy, err := parseHistory(bytes.Replace(data, []byte(`,"VoiceReadTimes":true`), nil, 1))
	if err != nil || len(legacy.lookup(peer).byID["mine"].readers) != 0 || legacy.lookup(peer).byID["mine"].status() != "READ" {
		t.Fatal("legacy playback and read timestamps are indistinguishable")
	}
}

func TestEditInvalidatesOnlyOlderReadReceipts(t *testing.T) {
	s := offline(t)
	peer := parseAddress("721@s.whatsapp.net")
	chat := s.book.ensure(peer, 100)
	entry := &item{message: message{ID: "mine", Mine: true, Time: 100, Text: "before", Status: "READ"},
		author: parseAddress("999@s.whatsapp.net"), sent: true}
	chat.insert(entry, false)
	entry.deliveryReceipt(peer.String(), "Jan", 105)
	entry.readReceipt(peer.String(), "Jan", 110)
	chat.applyEdit(entry, "after", 120050)
	previous := &item{message: message{ID: "mine", Mine: true, Time: 100, Text: "before", Status: "READ"}}
	previous.readReceipt(peer.String(), "Jan", 110)
	chat.insert(previous, false)
	event := &events.Receipt{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, MessageIDs: []string{"mine"},
		Type: types.ReceiptTypeRead, Timestamp: time.Unix(110, 0)}
	s.event(event)
	if entry.status() != "DELIVERED" || entry.deliveredAt[peer.String()] != 105 || len(entry.readers) > 0 {
		t.Fatal("old receipts marked edited text read")
	}
	event.Timestamp = time.Unix(130, 0)
	s.event(event)
	chat.applyEdit(entry, "after", 120050)
	b, data := historyCycle(t, &s.book)
	restored := b.lookup(peer).byID["mine"]
	if restored.status() != "READ" || restored.readers[peer.String()].Time != 130 {
		t.Fatal("new read receipt lost after duplicate edit or history restore")
	}
	stale, err := parseHistory(bytes.Replace(data, []byte(`"time":130`), []byte(`"time":110`), 1))
	if err != nil || stale.lookup(peer).byID["mine"].status() != "DELIVERED" {
		t.Fatal("stale read receipt restored from history")
	}
}

type fixtureContacts struct {
	store.ContactStore
	target types.JID
	name   string
}

func (c *fixtureContacts) GetContact(_ context.Context, j types.JID) (types.ContactInfo, error) {
	return types.ContactInfo{Found: j == c.target, FullName: c.name}, nil
}

type fixtureAliases struct {
	store.LIDStore
	pn  types.JID
	lid types.JID
}

func (m fixtureAliases) GetPNForLID(_ context.Context, j types.JID) (types.JID, error) {
	if j == m.lid {
		return m.pn, nil
	}
	return types.EmptyJID, nil
}

func (m fixtureAliases) GetLIDForPN(_ context.Context, j types.JID) (types.JID, error) {
	if j == m.pn {
		return m.lid, nil
	}
	return types.EmptyJID, nil
}

func TestPrivateAndGroupNames(t *testing.T) {
	s := offline(t)
	lid := types.NewJID("998877665", types.HiddenUserServer)
	pn := types.NewJID("123456789", types.DefaultUserServer)
	group := types.NewJID("1122-3344", types.GroupServer)
	event := sampleEvent(lid, "incoming", 10)
	event.Info.PushName = lid.String()
	s.incoming(event)
	thread := s.book.lookup(lid)
	if thread.Title != "" || thread.messages[0].Sender != "" {
		t.Fatal("exposed hidden identifier")
	}
	event = sampleEvent(group, "group-message", 20)
	event.Info.Sender = lid
	event.Info.PushName = lid.User
	s.incoming(event)
	g := s.book.lookup(group)
	if g.Title != "" || g.messages[0].Sender != "" {
		t.Fatal("group default exposed raw ids")
	}
	contacts := &fixtureContacts{target: pn}
	s.client.Store.Contacts = contacts
	s.client.Store.LIDs = fixtureAliases{pn: pn, lid: lid}
	s.event(&events.AppStateSyncComplete{Name: appstate.WAPatchCriticalUnblockLow})
	if s.book.lookup(pn) != thread || thread.Title != "+123456789" || g.messages[0].Sender != "+123456789" {
		t.Fatal("wrong PN fallback")
	}
	contacts.name = "Anna"
	s.event(&events.AppStateSyncComplete{Name: appstate.WAPatchCriticalUnblockLow})
	s.event(&events.PushName{JID: lid, NewPushName: "Pseudonim"})
	s.event(&events.JoinedGroup{GroupInfo: types.GroupInfo{JID: group, GroupName: types.GroupName{Name: "Ekipa"}}})
	if thread.Title != "Anna" || g.Title != "Ekipa" || g.messages[0].Sender != "Anna" {
		t.Fatal("wrong name precedence")
	}
	s.event(&events.Contact{JID: pn, Action: &waSyncAction.ContactAction{FullName: new("Anna B.")}})
	row := s.book.snapshot("test", 40, g.ID)["items"].([]summary)[0]
	if row.LastMine == nil || *row.LastMine || row.LastSender != "Anna B." || row.LastStatus != "" || (*row.States)[0].Sender != "Anna B." {
		t.Fatal("group author missing")
	}
}

func TestLockedThreadsAndTheirAliasesStayHidden(t *testing.T) {
	s := offline(t)
	lid := types.NewJID("99112233", types.HiddenUserServer)
	pn := types.NewJID("123456789", types.DefaultUserServer)
	other := types.NewJID("999888777", types.DefaultUserServer)
	s.incoming(sampleEvent(pn, "prior", 10))
	locked := &waHistorySync.Conversation{ID: new(lid.String()), Locked: new(true), Archived: new(true)}
	data := &waHistorySync.HistorySync{
		PhoneNumberToLidMappings: []*waHistorySync.PhoneNumberToLIDMapping{{PnJID: new(pn.String()), LidJID: new(lid.String())}},
		Conversations:            []*waHistorySync.Conversation{{ID: new(pn.String())}, locked, {ID: new(other.String())}},
	}
	s.syncHistory(data)
	s.incoming(sampleEvent(lid, "late", 30))
	s.incoming(sampleEvent(pn, "alias", 35))
	s.incoming(sampleEvent(other, "normal", 40))
	if s.book.lookup(lid) != nil || s.book.lookup(pn) != nil || len(s.book.chats) != 1 || len(s.book.lookup(other).messages) != 1 {
		t.Fatal("locked conversation resurfaced or unrelated thread lost")
	}
}

func TestLateLockUsesLocalMappingAndBlocksFollowingMessages(t *testing.T) {
	s := offline(t)
	lid := types.NewJID("9900001", types.HiddenUserServer)
	pn := types.NewJID("123456789", types.DefaultUserServer)
	s.incoming(sampleEvent(pn, "prior", 10))
	s.client.Store.LIDs = fixtureAliases{pn: pn, lid: lid}
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{ID: new(lid.String()), Locked: new(true)}}})
	if len(s.book.chats) != 0 {
		t.Fatal("old PN visible after lock on LID")
	}
	s.incoming(sampleEvent(pn, "next", 20))
	if len(s.book.chats) != 0 {
		t.Fatal("blocked PN resurrected")
	}
}
