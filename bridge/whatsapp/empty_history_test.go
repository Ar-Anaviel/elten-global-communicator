package main

import (
	"bytes"
	"context"
	"encoding/json"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/types"
)

func TestEmptyGroupSnapshotKeepsUnseenCountAndReportsOnlyRealAnchors(t *testing.T) {
	s := offline(t)
	s.phase = "ready"
	group := parseAddress("1234-5678@g.us")
	raw := &waHistorySync.Conversation{ID: new(group.String()), LastMsgTimestamp: new(uint64(120)), UnreadCount: new(uint32(1))}
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw}})
	thread := s.book.lookup(group)
	if thread == nil || len(thread.messages) != 0 {
		t.Fatal("expected metadata only")
	}
	check := func(available, manual bool) {
		t.Helper()
		result := s.execute(t.Context(), request{Op: "snapshot", Chat: thread.ID, Limit: 5})
		rows := result["items"].([]summary)
		if len(rows) != 1 || rows[0].CanRequestOlder == nil || *rows[0].CanRequestOlder != available || rows[0].MarkedUnread != manual || rows[0].Unread != 1 {
			t.Fatal("incorrect history or reminder state")
		}
		wire, err := json.Marshal(rows)
		if err != nil || !bytes.Contains(wire, []byte(`"can_request_older":`)) || bytes.Contains(wire, []byte(`"marked_unread":`)) != manual {
			t.Fatal("missing or misleading flags in the bridge response")
		}
	}
	check(false, false)
	if r := s.execute(t.Context(), request{Op: "history", Chat: thread.ID}); r["ok"] != true || len(r["items"].([]message)) != 0 || thread.Unread != 1 {
		t.Fatal("an empty page changed the unread count")
	}
	sent := 0
	send := func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
		sent++
		return whatsmeow.SendResponse{}, nil
	}
	if s.requestOlder(t.Context(), thread, send)["error"] != "unavailable" || sent != 0 {
		t.Fatal("invented a history boundary")
	}
	thread.oldest = &types.MessageInfo{MessageSource: types.MessageSource{Chat: parseAddress("222@g.us")}, ID: "older", Timestamp: time.Unix(100, 0)}
	check(false, false)
	thread.oldest.Chat = group
	thread.disappearing = true
	check(false, false)
	thread.disappearing = false
	check(true, false)
	if s.requestOlder(t.Context(), thread, send)["ok"] != true || s.requestOlder(t.Context(), thread, send)["error"] != "busy" || sent != 1 {
		t.Fatal("missing or repeated request")
	}
	check(true, false) // The temporary retry delay is not a permanent lack of history.
	thread.setRead(false)
	check(true, false) // A real unread message takes precedence over a reminder.
	thread.Unread = 0
	check(true, true)
	thread.insert(&item{message: message{ID: "new", Time: 130, Text: "test"}, author: parseAddress("456@lid")}, true)
	row := s.execute(t.Context(), request{Op: "snapshot", Limit: 5})["items"].([]summary)[0]
	if row.CanRequestOlder != nil || row.MarkedUnread || row.Unread != 1 {
		t.Fatal("stale empty state after arrival")
	}
}
