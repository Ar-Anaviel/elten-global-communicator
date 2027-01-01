package main

import (
	"context"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestChangesFormat(t *testing.T) {
	srv := &server{}
	for _, line := range []string{
		`{"op":"react","chat":"a","id":"b"}`, `{"op":"react","chat":"a","id":"b","emoji":"hello"}`,
		`{"op":"react","chat":"a","id":"b","emoji":null}`, `{"op":"edit","id":"b","text":"x"}`,
		`{"op":"edit","chat":"a","id":"b","text":" "}`, `{"op":"edit","chat":"a","id":"b","text":"x","reply_to":"c"}`,
	} {
		req, ok := parseRequest([]byte(line))
		if !ok || srv.execute(req)["error"] != "format" {
			t.Fatal(line)
		}
	}
	for _, emoji := range []string{"👍", "❤️", "😂", "😮", "😢", "🙏", ""} {
		if srv.execute(request{Op: "react", Chat: "a", ID: "b", Emoji: &emoji})["error"] != "offline" {
			t.Fatal(emoji)
		}
	}
}

func TestChangeMessage(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	thread := s.book.ensure(types.NewJID("g", types.GroupServer), 0)
	author := types.NewJID("2", types.DefaultUserServer)
	now := time.Now().Unix()
	mine := &item{message: message{ID: "original", Text: "before", Mine: true, Time: now, ReplyTo: new("peer")}, author: self, sent: true}
	peer := &item{message: message{ID: "peer", Text: "hello", Time: now}, author: author}
	thread.insert(peer, true)
	thread.insert(mine, false)
	req := request{Op: "edit", Chat: thread.ID, ID: mine.ID, Text: "after"}
	bits := s.execute(t.Context(), request{Op: "history", Chat: thread.ID})["items"].([]message)
	if !bits[0].CanReact || bits[0].CanEdit || !bits[1].CanEdit {
		t.Fatal(bits)
	}
	if !editable(mine, time.Unix(now+899, 0)) || editable(mine, time.Unix(now+900, 0)) || editable(mine, time.Unix(now-1, 0)) {
		t.Fatal("edit window")
	}
	var last *waE2E.Message
	var calls int
	ack := whatsmeow.SendResponse{ID: "envelope", Sender: self, Timestamp: time.Now(), Chat: thread.chat}
	var during func()
	run := func() response {
		return s.changeMessage(t.Context(), thread, req, func(_ context.Context, to types.JID, msg *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
			if to != thread.chat {
				t.Fatal(to)
			}
			last = msg
			calls++
			if during != nil {
				during()
			}
			return ack, nil
		})
	}
	reject := func() {
		before := calls
		if run()["ok"] != false || before != calls {
			t.Fatal("unexpected send")
		}
	}
	req.ID = "missing"
	reject()
	req.ID = peer.ID
	reject()
	req.ID = mine.ID
	thread.ReadOnly = true
	reject()
	thread.ReadOnly = false
	mine.Attachment = true
	reject()
	mine.Attachment = false
	mine.Time = now - 900
	reject()
	mine.Time = now
	mine.sent = false
	reject()
	mine.sent = true
	mine.author = author
	reject()
	mine.author = self
	ack.ID = ""
	if run()["error"] != "uncertain" || mine.Edited {
		t.Fatal("missing acknowledgement")
	}
	ack.ID = "envelope"
	if run()["id"] != mine.ID || !mine.Edited || mine.Text != "after" || *mine.ReplyTo != "peer" || thread.size != 10 || thread.Unread != 1 {
		t.Fatal(mine)
	}
	protocol := last.GetEditedMessage().GetMessage().GetProtocolMessage()
	if protocol.GetKey().GetID() != mine.ID || !protocol.GetKey().GetFromMe() || protocol.GetEditedMessage().GetConversation() != "after" {
		t.Fatal("incorrect edit")
	}
	req = request{Op: "react", Chat: thread.ID, ID: peer.ID, Emoji: new("")}
	reject()
	peer.author = types.EmptyJID
	req.Emoji = new("😢")
	reject()
	peer.author = author
	for _, emoji := range []string{"👍", "❤️", ""} {
		req.Emoji = &emoji
		if run()["id"] != peer.ID || peer.Reaction != emoji || !peer.Unread {
			t.Fatal(emoji)
		}
		r := last.GetReactionMessage()
		if r.GetKey().GetID() != peer.ID || r.GetKey().GetParticipant() != author.String() || r.GetKey().GetFromMe() || r.Text == nil || r.GetText() != emoji {
			t.Fatal("incorrect reaction")
		}
	}
	reaction := s.client.BuildReaction(thread.chat, author, peer.ID, "🙏")
	reaction.ReactionMessage.SenderTimestampMS = new(peer.reactionMS + 1000)
	event := &events.Message{Message: reaction}
	event.Info.Chat = thread.chat
	event.Info.Sender = author
	s.incoming(event)
	if peer.Reaction != "" {
		t.Fatal("received someone else's reaction as own")
	}
	event.Info.Sender = self
	event.Info.IsFromMe = true
	s.incoming(event)
	reaction.ReactionMessage.SenderTimestampMS = new(peer.reactionMS - 1)
	reaction.ReactionMessage.Text = new("😮")
	s.incoming(event)
	if s.execute(t.Context(), request{Op: "info", Chat: thread.ID, ID: peer.ID})["message"].(message).Reaction != "🙏" {
		t.Fatal("stale reaction")
	}
	req.ID = mine.ID
	req.Emoji = new("😂")
	during = func() { thread.discard(mine) }
	if run()["error"] != "uncertain" || mine.Reaction != "" || thread.byID[mine.ID] != nil {
		t.Fatal("target removed in flight")
	}
}
