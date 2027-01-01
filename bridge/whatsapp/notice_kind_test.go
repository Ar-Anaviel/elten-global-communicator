package main

import (
	"encoding/json"
	"strings"
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func TestNoticeKindFollowsVisibleIncomingPreview(t *testing.T) {
	book := newArchive()
	chat := types.NewJID("group", types.GroupServer)
	me := types.NewJID("123", types.DefaultUserServer)
	lid := types.NewJID("456", types.HiddenUserServer)
	self := func(jid types.JID) bool { return jid == me || jid == lid }
	thread := book.ensure(chat, 100)
	thread.insert(&item{message: message{ID: "mine", Mine: true, Time: 100, Text: "private original"}}, false)
	thread.insert(&item{message: message{ID: "theirs", Time: 101, Text: "other"}}, false)
	for _, test := range []struct {
		id, quote, peer, mention, want string
	}{
		{"mention-pn", "mine", "", me.String(), "mention"},
		{"mention-lid", "", "", lid.String(), "mention"},
		{"reply", "mine", "", "", "reply"},
		{"other", "theirs", me.String(), "", "voice"},
		{"older", "outside-page", lid.String(), "", "reply"},
		{"unknown", "outside-page", "", "another@s.whatsapp.net", "voice"},
		{"voice", "", "", "", "voice"},
	} {
		t.Run(test.id, func(t *testing.T) {
			e := sampleEvent(chat, test.id, 102)
			e.Message = &waE2E.Message{AudioMessage: &waE2E.AudioMessage{PTT: new(true), ContextInfo: &waE2E.ContextInfo{
				StanzaID: &test.quote, Participant: &test.peer, MentionedJID: []string{test.mention},
			}}}
			entry := decodeFor(e, self)
			thread.insert(entry, true)
			row := book.snapshot("example", 1)["items"].([]summary)[0]
			raw, _ := json.Marshal(row)
			if row.NoticeKind != test.want || row.Preview == nil || *row.Preview != e.Info.ID ||
				strings.Contains(string(raw), "private original") || strings.Contains(string(raw), lid.String()) {
				t.Fatal("unexpected preview", row.NoticeKind)
			}
			thread.discard(entry)
		})
	}
	e := sampleEvent(chat, "picture", 103)
	e.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: new("caption")}}
	thread.insert(decodeFor(e, self), true)
	if row := book.snapshot("example", 1)["items"].([]summary)[0]; row.NoticeKind != "media" || row.PreviewText != "caption" {
		t.Fatal("captioned photo lost its category")
	}
	e.Info.ID = "hidden"
	e.Message.ImageMessage.ViewOnce = new(true)
	if decodeFor(e, self) != nil {
		t.Fatal("view-once content became eligible")
	}
	e.Message.ImageMessage.ViewOnce = nil
	e.Info.IsFromMe = true
	thread.insert(decodeFor(e, self), true)
	e = sampleEvent(chat, "text", 104)
	e.Message.Conversation = new("@everyone")
	for _, next := range []*item{nil, decodeFor(e, self)} {
		thread.insert(next, true)
		raw, _ := json.Marshal(book.snapshot("example", 1)["items"].([]summary)[0])
		if strings.Contains(string(raw), "notice_kind") {
			t.Fatal("own or plain-text message acquired a notice category")
		}
	}
}
