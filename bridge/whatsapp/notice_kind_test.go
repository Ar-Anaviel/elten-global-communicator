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

func TestMutedMentionNeedsVisibleCurrentIdentity(t *testing.T) {
	s, c, _, peer := deleteFixture(t, true)
	c.muteUntil = -1
	own := s.client.Store.GetJID()
	lid := s.client.Store.GetLID()
	s.book.link(own, lid)
	check := func(want bool) {
		t.Helper()
		row := s.execute(t.Context(), request{Op: "snapshot", Limit: 5})["items"].([]summary)[0]
		if row.MentionVerified != want {
			t.Fatalf("unexpected mention decision for %s", *row.Preview)
		}
	}
	for _, test := range []struct {
		id, text, tag string
		want          bool
	}{
		{"plain", "@10 hello", "", false},
		{"another", "@10 hello", peer.author.String(), false},
		{"no token", "hello", own.String(), false},
		{"unrelated", "@12 hello", own.String(), false},
		{"phone", "@10 hello", own.String(), true},
		{"lid", "@11 hello", lid.String(), true},
		{"alias", "@10 hello", lid.String(), true},
	} {
		e := sampleEvent(c.chat, test.id, c.Time+1)
		e.Info.Sender = peer.author
		e.Message = taggedText(test.text, test.tag)
		s.incoming(e)
		check(test.want)
	}
	c.privateHistory = true
	check(false)
	c.privateHistory = false
	s.book.locked[peer.author] = true
	check(false)
	delete(s.book.locked, peer.author)
	s.book.aliases[lid] = peer.author
	check(false)
	s.book.aliases[lid] = own
	c.byID["alias"].live = false
	check(false)
	c.byID["alias"].live = true
	c.byID["alias"].Unread = false
	check(false)
}
