package main

import (
	"encoding/json"
	"strings"
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func TestLongMessageRoundTrip(t *testing.T) {
	srv := &server{}
	for _, text := range []string{strings.Repeat("界", 65_536), strings.Repeat("🥨", 32_768)} {
		for _, fields := range []map[string]string{
			{"op": "send", "chat": "a"},
			{"op": "edit", "chat": "a", "id": "m"},
			{"op": "forward", "chat": "a", "id": "m", "target": "b"},
			{"op": "start_chat", "recipient": strings.Repeat("a", 64)},
		} {
			fields["text"] = text
			line, err := json.Marshal(fields)
			req, ok := parseRequest(line)
			if err != nil || !ok || req.Text != text || srv.execute(req)["error"] != "offline" {
				t.Fatal("valid long message rejected", req.Op)
			}
			req.Text += "a"
			if srv.execute(req)["error"] != "format" {
				t.Fatal("oversized message accepted", req.Op)
			}
		}
		event := sampleEvent(types.NewJID("111", types.DefaultUserServer), "long", 75)
		event.Message = &waE2E.Message{Conversation: &text}
		if got := decodeFor(event, nil); got == nil || got.Text != text {
			t.Fatal("long message truncated by history")
		}
	}
}
