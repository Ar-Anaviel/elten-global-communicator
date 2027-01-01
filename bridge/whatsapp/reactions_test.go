package main

import (
	"bytes"
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func sampleReaction(chat, sender, target types.JID, emoji string, stamp int64) *events.Message {
	key := &waCommon.MessageKey{RemoteJID: new(chat.String()), ID: new("target"), FromMe: new(sender == target)}
	if chat.Server == types.GroupServer && !key.GetFromMe() {
		key.Participant = new(target.String())
	}
	return &events.Message{
		Info:    types.MessageInfo{MessageSource: types.MessageSource{Chat: chat, Sender: sender}, Timestamp: time.UnixMilli(stamp), PushName: "Ola"},
		Message: &waE2E.Message{ReactionMessage: &waE2E.ReactionMessage{Key: key, Text: &emoji, SenderTimestampMS: &stamp}},
	}
}

func TestIncomingReactionEventIsSeparateAndDoesNotReplay(t *testing.T) {
	s := offline(t)
	me := parseAddress("112233@s.whatsapp.net")
	s.client.Store.ID = &me
	t.Cleanup(func() { s.client.Store.ID = nil })
	chat := parseAddress("223344@s.whatsapp.net")
	thread := s.book.ensure(chat, 100)
	entry := &item{message: message{ID: "target", Time: 100, Mine: true, Text: "Cześć!"}, author: me, sent: true}
	thread.insert(entry, false)
	rev := thread.Revision
	r := sampleReaction(chat, chat, me, "👍", 200000)
	r.Message.ReactionMessage.Key.RemoteJID = new(me.String())
	s.event(r)
	s.event(r)
	s.event(sampleReaction(chat, chat, me, "👍", 200100))
	if thread.Revision <= rev || thread.Unread != 0 || len(thread.messages) != 1 || thread.Preview != nil || entry.Reaction != "" {
		t.Fatal("reaction inserted as message or not refreshed")
	}
	snapshot := func() []reactionEvent {
		return s.execute(t.Context(), request{Op: "snapshot", Chat: thread.ID, Limit: 40})["reaction_events"].([]reactionEvent)
	}
	want := reactionEvent{Chat: thread.ID, ID: entry.ID, Name: "Ola", Emoji: "👍", Mine: true}
	if got := snapshot(); !slices.Equal(got, []reactionEvent{want}) {
		t.Fatal(got)
	}
	s.event(r)
	if len(snapshot()) != 0 {
		t.Fatal("replayed")
	}
	s.event(sampleReaction(chat, chat, me, "🫶", 201000))
	s.event(r)
	want.Emoji = "🫶"
	if got := snapshot(); !slices.Equal(got, []reactionEvent{want}) {
		t.Fatal(got)
	}
	if got := entry.info()["message"].(message).Reactions; !slices.Equal(got, []reactionRow{{Emoji: "🫶", Name: "Ola"}}) {
		t.Fatal(got)
	}
	s.event(sampleReaction(chat, chat, me, "❤️", 202000))
	s.event(sampleReaction(chat, chat, me, "", 203000))
	s.event(r)
	if len(snapshot()) != 0 || len(entry.view().Reactions) != 0 {
		t.Fatal("stale or removed reaction")
	}
	s.event(sampleReaction(chat, chat, me, "❤️", 204000))
	thread.discard(entry)
	if len(snapshot()) != 0 {
		t.Fatal("deleted target notified")
	}
}

func TestReactionsToOwnGroupMessageAcrossLocalDeviceIdentities(t *testing.T) {
	s := offline(t)
	me := parseAddress("111@s.whatsapp.net")
	lid := parseAddress("222@lid")
	s.client.Store.ID, s.client.Store.LID = &me, lid
	t.Cleanup(func() { s.client.Store.ID, s.client.Store.LID = nil, types.EmptyJID })
	group := parseAddress("456-789@g.us")
	chat := s.book.ensure(group, 0)
	peer := parseAddress("123@s.whatsapp.net")
	entry := &item{message: message{ID: "target", Time: 100, Mine: true, Text: "Cześć!"}, author: me, sent: true}
	chat.insert(entry, false)
	s.event(sampleReaction(group, peer, lid, "🙏", 200000))
	if got := s.book.drainReactions(); len(got) != 1 || !got[0].Mine {
		t.Fatal(got)
	}
	own := sampleReaction(group, lid, lid, "❤️", 201000)
	own.Info.IsFromMe = true
	s.event(own)
	if len(s.book.drainReactions()) != 0 || len(entry.view().Reactions) != 2 || entry.Reaction != "❤️" {
		t.Fatal("own reaction lost or announced")
	}
	own.Message.ReactionMessage.Text = new("")
	own.Message.ReactionMessage.SenderTimestampMS = new(int64(202000))
	s.event(own)
	if len(s.book.drainReactions()) != 0 || len(entry.view().Reactions) != 1 || entry.Reaction != "" {
		t.Fatal("own removal lost or announced")
	}
}

func TestGroupReactionsOnOtherPeoplesMessagesAndAliases(t *testing.T) {
	s := offline(t)
	group := parseAddress("456-789@g.us")
	author := parseAddress("101@s.whatsapp.net")
	alice := parseAddress("1255987@lid")
	pn := parseAddress("48123567890@s.whatsapp.net")
	bob := parseAddress("103@s.whatsapp.net")
	s.book.put(author, profile{saved: "Alicja"})
	thread := s.book.ensure(group, 0)
	entry := &item{message: message{ID: "target", Time: 100, Text: "Opis", Media: mediaDetails("photo", 121, 0), Sender: "Alicja", Attachment: true}, author: author}
	thread.insert(entry, true)
	thread.applyReaction(entry, "🙏", 202000)
	s.event(sampleReaction(group, alice, author, "❤️", 201000))
	s.event(&events.PushName{JID: alice, JIDAlt: pn, NewPushName: "Oliwia"})
	b := sampleReaction(group, bob, author, "❤️", 204000)
	b.Info.PushName = "Jan"
	s.event(b)
	if got := entry.view().Reactions; !slices.Equal(got, []reactionRow{{Name: "Jan", Emoji: "❤️"}, {Name: "Oliwia", Emoji: "❤️"}, {Mine: true, Emoji: "🙏"}}) {
		t.Fatal(got)
	}
	page := s.book.snapshot("account", 40)
	ev := page["reaction_events"].([]reactionEvent)
	if len(ev) != 2 || ev[0].Name != "Oliwia" || ev[1].Name != "Jan" || ev[0].Mine || ev[0].ID != "target" {
		t.Fatal(ev)
	}
	encoded, err := json.Marshal(ev)
	if err != nil || bytes.Contains(encoded, []byte("Opis")) || bytes.Contains(encoded, []byte("photo")) {
		t.Fatal("original content in reaction event")
	}
	row := page["items"].([]summary)[0]
	if row.Unread != 1 || row.PreviewText != "Opis" || row.PreviewKind != "photo" || row.LastSender != "Alicja" || *row.Preview != "target" {
		t.Fatal(row)
	}
	s.event(sampleReaction(group, pn, author, "", 206000))
	if len(s.book.drainReactions()) != 0 || len(entry.view().Reactions) != 2 {
		t.Fatal("alias generated a duplicate")
	}
	raw, _ := json.Marshal(thread.history(nil))
	if bytes.Contains(raw, []byte("@lid")) || bytes.Contains(raw, []byte("@s.whatsapp.net")) || bytes.Contains(raw, []byte(pn.User)) {
		t.Fatal("identifier exposed")
	}
}

func TestHistoricalReactionDetailsMergeAndRestoreSilently(t *testing.T) {
	s := offline(t)
	group := parseAddress("1234-321@g.us")
	peer := parseAddress("9876543@lid")
	s.book.put(peer, profile{saved: "Michał"})
	heard := &waWeb.Reaction{Key: &waCommon.MessageKey{ID: new("r"), FromMe: new(false), Participant: new(peer.String())}, Text: new("😂"), SenderTimestampMS: new(int64(202000))}
	mine := &waWeb.Reaction{Key: &waCommon.MessageKey{ID: new("mine"), FromMe: new(true)}, Text: new("🙏"), SenderTimestampMS: new(int64(203000))}
	web := &waWeb.WebMessageInfo{
		Key: &waCommon.MessageKey{ID: new("target"), FromMe: new(true)}, OriginalSelfAuthorUserJIDString: new("111@s.whatsapp.net"),
		Message: &waE2E.Message{Conversation: new("test")}, MessageTimestamp: new(uint64(100)), Reactions: []*waWeb.Reaction{heard, mine},
	}
	data := &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{ID: new(group.String()), Messages: []*waHistorySync.HistorySyncMsg{{Message: web}}}}}
	s.syncHistory(data)
	s.syncHistory(data)
	thread := s.book.lookup(group)
	if got := thread.byID["target"].view().Reactions; !slices.Equal(got, []reactionRow{{Name: "Michał", Emoji: "😂"}, {Mine: true, Emoji: "🙏"}}) {
		t.Fatal(got)
	}
	if len(s.book.drainReactions()) != 0 {
		t.Fatal("history generated a notification")
	}
	s.event(sampleReaction(group, peer, parseAddress("111@s.whatsapp.net"), "🫶", 204000))
	s.syncHistory(data)
	book, raw := historyCycle(t, &s.book)
	if bytes.Contains(raw, []byte("reaction_events")) || len(book.drainReactions()) != 0 {
		t.Fatal("persisted notices")
	}
	got := book.lookup(group).byID["target"].view()
	if got.Reaction != "🙏" || len(got.Reactions) != 2 || got.Reactions[0].Emoji != "🫶" || got.Reactions[0].Name != "Michał" {
		t.Fatal(got)
	}
}

func TestReactionsIgnoreUnknownProtectedOrMismatchedTargets(t *testing.T) {
	s := offline(t)
	group := parseAddress("1234-321@g.us")
	author := parseAddress("123@s.whatsapp.net")
	peer := parseAddress("234@s.whatsapp.net")
	other := parseAddress("345@s.whatsapp.net")
	thread := s.book.ensure(group, 100)
	entry := &item{message: message{ID: "target", Time: 100, Text: strings.Repeat("🎵", 300)}, author: author}
	thread.insert(entry, true)
	for i, mutate := range []func(*events.Message){
		func(r *events.Message) { r.Message.ReactionMessage.Key.ID = new("absent") },
		func(r *events.Message) { r.Message.ReactionMessage.Key.RemoteJID = new("999@g.us") },
		func(r *events.Message) { r.Message.ReactionMessage.Key.Participant = new(other.String()) },
		func(r *events.Message) { r.Message.ReactionMessage.Text = new("abc\u202e") },
		func(r *events.Message) { r.Message.ReactionMessage.Text = new(strings.Repeat("🎵", 100)) },
		func(r *events.Message) { r.IsEphemeral = true },
		func(r *events.Message) { r.Info.IsFromMe = true },
		func(r *events.Message) { r.IsViewOnce = true },
	} {
		r := sampleReaction(group, peer, author, "👍", int64(200000+i))
		mutate(r)
		s.event(r)
		if len(entry.view().Reactions) > 0 || len(s.book.drainReactions()) != 0 {
			t.Fatalf("invalid sample %d", i)
		}
	}
	row := s.book.snapshot("sample", 40)["items"].([]summary)[0]
	if !utf8.ValidString(row.PreviewText) || len(row.PreviewText) > 1024 {
		t.Fatal("unsafe preview")
	}
}
