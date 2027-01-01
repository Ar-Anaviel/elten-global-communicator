package main

import (
	"context"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func TestNativePoll(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	peer := types.NewJID("333", types.DefaultUserServer)
	thread := s.book.ensure(peer, 10)
	req := request{Op: "send_poll", Chat: thread.ID, Text: "Kiedy?", Options: &[]string{"Dziś", "Jutro"}, Value: new(false)}
	for _, invalid := range [][]string{nil, {"A"}, {"A", " a "}, {"A", "B\nC"}, {"A", strings.Repeat("x", 101)}} {
		bad := req
		bad.Options = &invalid
		if bad.validPoll() {
			t.Fatal("invalid options accepted")
		}
	}
	for _, multiple := range []bool{false, true} {
		req.Value = &multiple
		id := "single"
		if multiple {
			id = "multiple"
		}
		send := func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
			poll := m.GetPollCreationMessage()
			text, _, _ := content(m)
			if to != peer || poll.GetName() != req.Text || len(poll.GetOptions()) != 2 ||
				!strings.Contains(text, "2. Jutro") || (poll.GetSelectableOptionsCount() == 0) != multiple {
				t.Fatal("incorrect native poll")
			}
			return whatsmeow.SendResponse{ID: id, Chat: to, Sender: self, Timestamp: time.Now()}, nil
		}
		if result := s.send(t.Context(), thread, req, send); result["ok"] != true || !strings.Contains(thread.byID[id].Text, "Kiedy?") {
			t.Fatal("poll not confirmed", result)
		}
	}
}
