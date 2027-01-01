package main

import (
	"encoding/json"
	"strings"
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestAttachmentDescriptions(t *testing.T) {
	s := offline(t)
	peer := types.NewJID("111", types.DefaultUserServer)
	cases := []struct {
		kind    string
		message *waE2E.Message
		seconds uint32
	}{
		{"photo", &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: new("podpis"), FileLength: new(uint64(77))}}, 0},
		{"video", &waE2E.Message{VideoMessage: &waE2E.VideoMessage{FileLength: new(uint64(77)), Seconds: new(uint32(30))}}, 30},
		{"clip", &waE2E.Message{PtvMessage: &waE2E.VideoMessage{FileLength: new(uint64(77)), Seconds: new(uint32(9))}}, 9},
		{"animation", &waE2E.Message{VideoMessage: &waE2E.VideoMessage{FileLength: new(uint64(77)), GifPlayback: new(true)}}, 0},
		{"sticker", &waE2E.Message{StickerMessage: &waE2E.StickerMessage{FileLength: new(uint64(77)), IsAnimated: new(true)}}, 0},
		{"audio", &waE2E.Message{AudioMessage: &waE2E.AudioMessage{FileLength: new(uint64(77)), Seconds: new(uint32(32))}}, 32},
		{"voice", &waE2E.Message{AudioMessage: &waE2E.AudioMessage{FileLength: new(uint64(77)), Seconds: new(uint32(11)), PTT: new(true)}}, 11},
		{"document", &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{FileLength: new(uint64(77)), FileName: new("C:\\private/secret\\Żółć\u202e.\r\npdf"), URL: new("https://example.invalid/secret"), DirectPath: new("secret"), MediaKey: []byte("secret"), Title: new("secret"), Caption: new("dokument")}}, 0},
	}
	for _, c := range cases {
		e := sampleEvent(peer, c.kind, 100)
		e.Message = c.message
		s.event(e)
		if c.kind == "clip" {
			c.kind = "video"
		}
		m := s.execute(t.Context(), request{Op: "info", Chat: peer.String(), ID: e.Info.ID})["message"].(message)
		if !m.Attachment || m.Media == nil || m.Media.Kind != c.kind || m.Media.Bytes != 77 || m.Media.Seconds != c.seconds || m.Voice {
			t.Fatal(c.kind, m)
		}
		if c.kind == "document" && (m.Media.Name != "Żółć.pdf" || m.Text != "dokument") {
			t.Fatal(m)
		}
	}
	chat := s.book.lookup(peer)
	order := s.execute(t.Context(), request{Op: "history", Chat: chat.ID})["items"].([]message)
	if len(order) != len(cases) || order[0].Text != "podpis" {
		t.Fatal("history")
	}
	encoded, _ := json.Marshal(order)
	for _, forbidden := range []string{"private", "secret", "https://", "\u202e", "c2VjcmV0"} {
		if strings.Contains(string(encoded), forbidden) {
			t.Fatal(forbidden)
		}
	}
	for len(chat.messages) > 0 {
		chat.discard(chat.messages[0])
	}
	if chat.size != 0 {
		t.Fatal("media budget leak")
	}
}

func TestAttachmentPrivacy(t *testing.T) {
	peer := types.NewJID("111", types.DefaultUserServer)
	for _, hide := range []func(*events.Message){
		func(e *events.Message) { e.IsViewOnce = true },
		func(e *events.Message) { e.IsViewOnceV2 = true },
		func(e *events.Message) { e.IsViewOnceV2Extension = true },
		func(e *events.Message) { e.IsEphemeral = true },
		func(e *events.Message) { e.Message.ImageMessage.ViewOnce = new(true) },
		func(e *events.Message) {
			e.Message.ImageMessage.ContextInfo = &waE2E.ContextInfo{Expiration: new(uint32(30))}
		},
		func(e *events.Message) { e.Message.ViewOnceMessage = &waE2E.FutureProofMessage{} },
		func(e *events.Message) { e.Message.ViewOnceMessageV2 = &waE2E.FutureProofMessage{} },
		func(e *events.Message) { e.Message.ViewOnceMessageV2Extension = &waE2E.FutureProofMessage{} },
		func(e *events.Message) { e.Message.EphemeralMessage = &waE2E.FutureProofMessage{} },
		func(e *events.Message) {
			e.Message = &waE2E.Message{VideoMessage: &waE2E.VideoMessage{ViewOnce: new(true)}}
		},
		func(e *events.Message) {
			e.Message = &waE2E.Message{PtvMessage: &waE2E.VideoMessage{ViewOnce: new(true)}}
		},
		func(e *events.Message) {
			e.Message = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{ViewOnce: new(true), Text: new("hidden")}}
		},
		func(e *events.Message) { e.SourceWebMsg = &waWeb.WebMessageInfo{EphemeralDuration: new(uint32(30))} },
		func(e *events.Message) {
			e.SourceWebMsg = &waWeb.WebMessageInfo{EphemeralExpirationTimestamp: new(uint64(200))}
		},
		func(e *events.Message) {
			e.RawMessage = &waE2E.Message{DeviceSentMessage: &waE2E.DeviceSentMessage{Message: &waE2E.Message{ViewOnceMessageV2: &waE2E.FutureProofMessage{}}}}
		},
	} {
		e := sampleEvent(peer, "image", 100)
		e.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: new("secret")}}
		hide(e)
		if decode(e) != nil {
			t.Fatal("protected content appeared in history")
		}
	}
}

func TestDocumentMetadataLimits(t *testing.T) {
	for _, name := range []string{"../..", "https://example.invalid/path", "www.example.invalid", "token=secret", "x.pdf?secret", "a%2fb.pdf", strings.Repeat("ą", 121), "\u2066\x00"} {
		if documentName(name) != "" {
			t.Fatal(name)
		}
	}
	if documentName("folder/zażółć\u2069.txt") != "zażółć.txt" {
		t.Fatal("document name")
	}
	raw, _ := json.Marshal(mediaDetails("audio", 1<<53, 1<<31))
	if string(raw) != `{"kind":"audio"}` {
		t.Fatal(string(raw))
	}
}
