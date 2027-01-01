package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type pinSettings struct {
	store.ChatSettingsStore
	values map[types.JID]types.LocalChatSettings
}

func (p pinSettings) GetChatSettings(_ context.Context, jid types.JID) (types.LocalChatSettings, error) {
	return p.values[jid], nil
}

func pinEvent(jid types.JID, value bool, stamp time.Time) *events.Pin {
	return &events.Pin{JID: jid, Timestamp: stamp, Action: &waSyncAction.PinAction{Pinned: &value}}
}

func TestPinSnapshotHistoryEvents(t *testing.T) {
	s := offline(t)
	pn := types.NewJID("111", types.DefaultUserServer)
	lid := types.NewJID("333", types.HiddenUserServer)
	other := types.NewJID("123-456", types.GroupServer)
	read := func(jid types.JID) *bool {
		for _, row := range s.book.snapshot("account", 10)["items"].([]summary) {
			if row.ID == jid.String() {
				return row.Pinned
			}
		}
		t.Fatal("missing chat")
		return nil
	}
	raw := &waHistorySync.Conversation{ID: new(pn.String()), LidJID: new(lid.String()), Pinned: new(uint32(0))}
	group := &waHistorySync.Conversation{ID: new(other.String())}
	syncData := func() {
		s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw, group}})
	}
	s.event(pinEvent(lid, true, time.Unix(50, 0)))
	if len(s.book.chats) != 0 {
		t.Fatal("pin created a new chat")
	}
	syncData()
	if !*read(pn) || read(other) != nil {
		t.Fatal("alias or missing field")
	}
	out, _ := json.Marshal(s.book.snapshot("account", 10))
	if !strings.Contains(string(out), `"pinned":null`) {
		t.Fatal("unknown pin was collapsed")
	}
	group.Pinned = new(uint32(0))
	syncData()
	if *read(other) {
		t.Fatal("explicit unpin ignored")
	}
	group.Pinned = new(uint32(2))
	syncData()
	if !*read(other) {
		t.Fatal("pin rank ignored")
	}
	previous := read(pn)
	s.event(pinEvent(pn, false, time.Unix(100, 0)))
	s.event(pinEvent(lid, true, time.Unix(99, 0)))
	raw.Pinned = new(uint32(5))
	syncData()
	if *read(pn) || !*previous || !*read(other) {
		t.Fatal("stale pin or shared snapshot")
	}
	s.event(&events.Archive{JID: pn, Timestamp: time.Unix(120, 0), Action: &waSyncAction.ArchiveChatAction{Archived: new(true)}})
	s.event(pinEvent(lid, true, time.Unix(119, 0)))
	if read(pn) != nil {
		t.Fatal("archived chat exposed pin")
	}
	s.book.block(lid)
	s.event(pinEvent(lid, true, time.Unix(130, 0)))
	syncData()
	if s.book.lookup(pn) != nil || s.book.pendingPins[lid] != nil {
		t.Fatal("locked target restored")
	}
}

func TestPinSettingsStoreDoesNotInferFalseFromMute(t *testing.T) {
	s := offline(t)
	peer := types.NewJID("111", types.DefaultUserServer)
	thread := s.book.ensure(peer, 20)
	values := map[types.JID]types.LocalChatSettings{peer: {Found: true, MutedUntil: time.Now()}}
	s.client.Store.ChatSettings = pinSettings{values: values}
	syncState := func() { s.event(&events.AppStateSyncComplete{Name: appstate.WAPatchRegularLow}) }
	syncState()
	if thread.visible() != nil {
		t.Fatal("unrelated field became an unpin")
	}
	values[peer] = types.LocalChatSettings{Found: true, Pinned: true}
	syncState()
	if !*thread.visible() {
		t.Fatal("positive pin ignored")
	}
	s.event(pinEvent(peer, false, time.Unix(500, 0)))
	syncState()
	if *thread.visible() {
		t.Fatal("cached pin replaced event")
	}
}

func TestPinWriteOnlyRequestedChat(t *testing.T) {
	srv := server{}
	for _, bad := range []request{
		{Op: "pin", Chat: "a"}, {Op: "pin", Value: new(true)}, {Op: "pin", Chat: "a", Value: new(false), Text: "ignore"},
	} {
		if srv.execute(bad)["error"] != "format" {
			t.Fatal("bad request accepted")
		}
	}
	s := offline(t)
	s.phase = "ready"
	j := types.NewJID("100-200", types.GroupServer)
	thread := s.book.ensure(j, 100)
	thread.ReadOnly = true
	other := s.book.ensure(types.NewJID("222", types.DefaultUserServer), 110)
	other.pinValue = new(true)
	req := request{Op: "pin", Chat: thread.ID, Value: new(true)}
	count := 0
	var during func(appstate.PatchInfo)
	var result error
	run := func() response {
		return s.changePin(t.Context(), thread, req, func(_ context.Context, p appstate.PatchInfo) error {
			count++
			if p.Type != appstate.WAPatchRegularLow || len(p.Mutations) != 1 || p.Timestamp.IsZero() {
				t.Fatal("extra patch")
			}
			m := p.Mutations[0]
			if len(m.Index) != 2 || m.Index[0] != appstate.IndexPin || m.Index[1] != j.String() ||
				m.Value.GetPinAction() == nil || m.Value.GetPinAction().Pinned == nil || m.Value.GetPinAction().GetPinned() != *req.Value ||
				m.Value.GetArchiveChatAction() != nil {
				t.Fatal("changed archive or wrong chat")
			}
			if during != nil {
				during(p)
			}
			return result
		})
	}
	if run()["error"] != "unavailable" || count != 0 {
		t.Fatal("unknown state")
	}
	thread.pinValue = new(false)
	if run()["ok"] != true || !*thread.visible() || !*other.visible() {
		t.Fatal("did not pin")
	}
	if run()["error"] != "unavailable" || count != 1 {
		t.Fatal("redundant write")
	}
	req.Value = new(false)
	result = whatsmeow.ErrIQForbidden
	if run()["error"] != "denied" || !*thread.visible() {
		t.Fatal("local state changed on refusal")
	}
	result = nil
	during = func(p appstate.PatchInfo) { s.event(pinEvent(j, false, p.Timestamp)) }
	if run()["ok"] != true || *thread.visible() {
		t.Fatal("concurrent acknowledgement")
	}
	req.Value = new(true)
	during = func(p appstate.PatchInfo) { s.event(pinEvent(j, false, p.Timestamp.Add(time.Millisecond))) }
	if run()["error"] != "uncertain" || *thread.visible() {
		t.Fatal("overrode newer update")
	}
	during = nil
	result = context.DeadlineExceeded
	if run()["error"] != "uncertain" || thread.visible() != nil {
		t.Fatal("timeout claimed certainty")
	}
	result = nil
	s.event(pinEvent(j, false, time.Now().Add(50*time.Millisecond)))
	during = func(p appstate.PatchInfo) {
		s.book.forget(thread)
		s.book.ensure(j, 300)
	}
	if run()["error"] != "uncertain" || s.book.lookup(j).visible() != nil || !*other.visible() {
		t.Fatal("overwrote replacement")
	}
}
