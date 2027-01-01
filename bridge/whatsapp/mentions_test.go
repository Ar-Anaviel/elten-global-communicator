package main

import (
	"bytes"
	"context"
	"slices"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
)

func taggedText(text string, peers ...string) *waE2E.Message {
	return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &text, ContextInfo: &waE2E.ContextInfo{MentionedJID: peers}}}
}

func TestMentionScopeAndBoundaries(t *testing.T) {
	a := newArchive()
	pn, lid := parseAddress("48111111111@s.whatsapp.net"), parseAddress("9988@lid")
	a.link(pn, lid)
	a.put(pn, profile{saved: "Zośka Nowak", push: "Zofia"})
	a.put(parseAddress("27@lid"), profile{push: "Marta"})
	for _, tc := range []struct{ text, id, want string }{
		{"@9988, @9988!", "9988@lid", "@Zośka Nowak, @Zośka Nowak!"},
		{"(@48111111111) @+48111111111.", "9988@lid", "(@Zośka Nowak) @Zośka Nowak."},
		{"@9988 @9988@lid", "48111111111@s.whatsapp.net", "@Zośka Nowak @Zośka Nowak"},
		{"@48111111111@c.us", "9988:2@lid", "@Zośka Nowak"},
		{"@27:2@lid, @27", "27@lid", "@Marta, @Marta"},
		{"@27 @9988", "27@lid", "@Marta @9988"},
		{"@27", "27@g.us", "@27"},
		{"@27", "", "@27"},
		{"@27", "27@s.whatsapp.net", "@Kontakt"},
		{"@9988@lid", "77@lid", "@9988@lid"},
		{"@9988@s.whatsapp.net", "9988@lid", "@9988@s.whatsapp.net"},
		{"@99880 @9988abc mail@9988.pl @9988.pl https://example.org/@9988 x@9988 9988 @9988_foo", "9988@lid", "@99880 @9988abc mail@9988.pl @9988.pl https://example.org/@9988 x@9988 9988 @9988_foo"},
	} {
		e := &item{message: message{Text: tc.text}, mentions: messageMentions(tc.text, &waE2E.ContextInfo{MentionedJID: []string{tc.id}})}
		a.resolveMentions(e.mentions)
		if e.view().Text != tc.want || e.Text != tc.text {
			t.Fatalf("%q -> %q, want %q", tc.text, e.view().Text, tc.want)
		}
	}
}

func TestMentionLiveHistoryAccountAndCache(t *testing.T) {
	s := offline(t)
	self := parseAddress("71@s.whatsapp.net")
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	group, other := parseAddress("555@g.us"), parseAddress("51@s.whatsapp.net")
	lid := parseAddress("87654@lid")
	s.book.put(lid, profile{saved: "Local label"})
	for i, mine := range []bool{false, true} {
		id := []string{"incoming", "outgoing"}[i]
		event := sampleEvent(group, id, 100+int64(i))
		event.Info.IsFromMe = mine
		event.Info.Sender = other
		if mine {
			event.Info.Sender = self
		}
		event.Message = taggedText("Hej @87654!", lid.String())
		s.incoming(event)
	}
	thread := s.book.lookup(group)
	page := s.execute(t.Context(), request{Op: "history", Chat: thread.ID})["items"].([]message)
	if len(page) != 2 || page[0].Text != "Hej @Local label!" || page[1].Text != page[0].Text || !page[1].Mine {
		t.Fatal(page)
	}
	quote := thread.replyContext(new("incoming"))
	if quote.GetQuotedMessage().GetConversation() != "Hej @87654!" || len(quote.GetMentionedJID()) != 0 {
		t.Fatal("quote leaked a label or created a new ping")
	}
	if got := s.book.snapshot("me", 1)["items"].([]summary)[0].PreviewText; got != page[0].Text {
		t.Fatal(got)
	}
	restored, data := historyCycle(t, &s.book)
	if bytes.Contains(data, []byte("Local label")) {
		t.Fatal("local mention labels must not enter the cache")
	}
	restored.put(lid, profile{saved: "Nowy podpis"})
	restored.refreshNames()
	if got := restored.lookup(group).byID["outgoing"].view().Text; got != "Hej @Nowy podpis!" {
		t.Fatal(got)
	}
	if thread.byID["outgoing"].view().Text != page[1].Text {
		t.Fatal("crossed accounts")
	}
	if _, err := parseHistory(bytes.ReplaceAll(data, []byte("87654@lid"), []byte("87654@g.us"))); err == nil {
		t.Fatal("accepted non-user mention")
	}
	old := thread.byID["incoming"]
	// Simulate the size and data of a pre-mention history record.
	thread.size -= len(old.mentions) * mentionCost
	old.mentions = nil
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{
		ID: new(group.String()), Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new("incoming"), Participant: new(other.String()), RemoteJID: new(group.String()), FromMe: new(false)}, Participant: new(other.String()), MessageTimestamp: new(uint64(100)), Message: taggedText("Hej @87654!", lid.String()),
		}}}}}})
	if thread.size != thread.messages[0].contentSize()+thread.messages[1].contentSize() {
		t.Fatal("unaccounted mention metadata after history refresh")
	}
	if old.view().Text != "Hej @Local label!" || len(thread.messages) != 2 {
		t.Fatal("matching history page failed to restore old metadata")
	}
}

func TestMentionForwardEditAndCaption(t *testing.T) {
	s := offline(t)
	self, group, lid := parseAddress("11@s.whatsapp.net"), parseAddress("6789@g.us"), parseAddress("9999@lid")
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	s.book.put(lid, profile{saved: "Local label"})
	event := sampleEvent(group, "mine", time.Now().Unix())
	event.Info.Sender = self
	event.Info.IsFromMe = true
	event.Message = taggedText("Hej @9999", lid.String())
	s.incoming(event)
	thread := s.book.lookup(group)
	dest := s.book.ensure(parseAddress("1234@s.whatsapp.net"), 100)
	e := thread.byID["mine"]
	ack := whatsmeow.SendResponse{ID: "forward1", Timestamp: time.Now(), Sender: self, Chat: dest.chat}
	req := request{Op: "forward", Chat: thread.ID, Target: dest.ID, ID: e.ID, Text: e.view().Text}
	result := s.forwardMessage(t.Context(), thread, req, nil, nil, func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
		text, _, info := content(m)
		if text != "Hej @9999" || len(info.GetMentionedJID()) != 0 {
			t.Fatal("forward leaked local labels or mentions")
		}
		return ack, nil
	})
	if result["ok"] != true {
		t.Fatal(result)
	}
	ack.ID, ack.Chat = "edit", group
	email, ok := e.editText("new@example.org, @Local label! copy user2@sub.example.net")
	if !ok || email.GetExtendedTextMessage().GetText() != "new@example.org, @9999! copy user2@sub.example.net" {
		t.Fatal("e-mail text prevented a safe edit")
	}
	sent := 0
	edit := func(text string) response {
		return s.changeMessage(t.Context(), thread, request{Op: "edit", Chat: thread.ID, ID: e.ID, Text: text}, func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
			sent++
			wire, _, info := content(m.GetEditedMessage().GetMessage().GetProtocolMessage().GetEditedMessage())
			if wire != "Cześć @9999!" || !slices.Equal(info.GetMentionedJID(), []string{lid.String()}) {
				t.Fatal("edit lost mention or leaked a local label")
			}
			return ack, nil
		})
	}
	if edit("Cześć @Someone Else!")["error"] != "mention_edit" || sent != 0 {
		t.Fatal("unexpected send")
	}
	if r := edit("Cześć @Local label!"); r["ok"] != true || sent != 1 || e.view().Text != "Cześć @Local label!" {
		t.Fatal(r)
	}
	if thread.size != e.contentSize() {
		t.Fatal("incorrect mention budget after edit")
	}
	if !thread.applyEdit(e, "Bez wzmianki", e.editMS+1) || thread.size != len(e.Text) || len(e.mentions) > 0 {
		t.Fatal("old mention metadata survived a remote edit")
	}
	photo := sampleEvent(group, "photo", time.Now().Unix())
	photo.Info.Sender = lid
	photo.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: new("Dla @9999"), ContextInfo: &waE2E.ContextInfo{MentionedJID: []string{lid.String()}}}}
	s.incoming(photo)
	if got := thread.byID["photo"].view().Text; got != "Dla @Local label" {
		t.Fatal(got)
	}
	dup := &item{message: message{Text: "@9999 i @7777"}, mentions: []mention{{jid: lid, label: "Jan"}, {jid: parseAddress("7777@lid"), label: "Jan"}}}
	if _, ok := dup.editText("@Jan i @Jan!"); ok {
		t.Fatal("ambiguous person accepted")
	}
	if _, ok := dup.editText(strings.Repeat("@Jan", maxMentions)); ok {
		t.Fatal("extra labels accepted")
	}
}
