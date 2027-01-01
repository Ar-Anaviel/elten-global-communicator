package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func supportedReaction(emoji string) bool {
	switch emoji {
	case "", "👍", "❤️", "😂", "😮", "😢", "🙏":
		return true
	}
	return false
}

// The consumer client documents a shorter limit than whatsmeow.EditWindow.
func editable(entry *item, now time.Time) bool {
	age := now.Sub(time.Unix(entry.Time, 0))
	return entry.Mine && !entry.Attachment && entry.sent && entry.Time > 0 &&
		entry.Text != "" && age >= 0 && age < min(15*time.Minute, whatsmeow.EditWindow)
}

func (s *session) targetOK(thread *conversation, entry *item) bool {
	return entry != nil && !entry.Deleted && s.identifiedTarget(thread, entry)
}

func (s *session) identifiedTarget(thread *conversation, entry *item) bool {
	if entry == nil || !validChat(thread.chat) || !user(entry.author) || !validID(entry.ID) ||
		!user(s.client.Store.GetJID().ToNonAD()) || entry.Mine != s.self(entry.author) ||
		entry.Mine && !entry.sent && !entry.Deleted || s.book.locked[thread.chat] {
		return false
	}
	return entry.Mine || thread.chat.Server == types.GroupServer || entry.author == thread.chat || s.book.aliases[entry.author] == thread.chat
}

func (s *session) actions(thread *conversation, row *message) {
	entry := thread.byID[row.ID]
	row.SelfChat = s.selfChat(thread.chat)
	row.Downloadable = s.canDownloadMedia(thread, entry)
	if row.Downloadable && entry.Media.Kind == "voice" {
		row.Voice = true
		row.Duration = entry.Media.Seconds
	}
	row.CanReact = !thread.ReadOnly && s.targetOK(thread, entry)
	now := time.Now()
	row.CanEdit = row.CanReact && editable(entry, now)
	row.CanDeleteMe, row.CanDeleteEveryone = s.deleteRights(thread, entry, now)
	if row.CanDeleteMe {
		row.DeleteRevision = s.deleteRevision(thread, entry)
	}
	row.Forwardable = s.canForward(thread, entry)
	if row.Forwardable && entry.Attachment {
		row.ForwardToken = entry.mediaToken()
	}
}

func (thread *conversation) applyEdit(entry *item, text string, stamp int64, mentions ...mention) bool {
	if stamp <= entry.editMS {
		return stamp == entry.editMS && entry.Edited && entry.Text == text
	}
	previous := entry.contentSize()
	entry.editMS, entry.Edited, entry.Text, entry.mentions = stamp, true, text, mentions
	thread.size += entry.contentSize() - previous
	entry.invalidateOlderReads()
	thread.Revision++
	thread.trim()
	return true
}

// A read receipt for the new text can arrive before the edit itself.
func (entry *item) invalidateOlderReads() {
	if entry.editMS == 0 || entry.status() != "READ" {
		return
	}
	entry.Status = "DELIVERED"
	for id, r := range entry.readers {
		if r.Time*1000 < entry.editMS {
			delete(entry.readers, id)
		}
	}
}

func (entry *item) setReaction(emoji string, stamp int64) bool {
	if stamp <= entry.reactionMS || !validReaction(emoji) {
		return false
	}
	entry.Reaction, entry.reactionMS = emoji, stamp
	return true
}

func (thread *conversation) applyReaction(entry *item, emoji string, stamp int64) bool {
	if !entry.setReaction(emoji, stamp) {
		return stamp == entry.reactionMS && entry.Reaction == emoji
	}
	thread.Revision++
	return true
}

type messageSender func(context.Context, types.JID, *waE2E.Message, ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error)

func (s *session) validOwnAck(ack whatsmeow.SendResponse) bool {
	return validID(ack.ID) && unixTime(ack.Timestamp.Unix()) != 0 && user(ack.Sender) && s.self(ack.Sender) && validChat(ack.Chat)
}

func (s *session) validMessageAck(ctx context.Context, chat types.JID, ack whatsmeow.SendResponse) bool {
	if !s.validOwnAck(ack) {
		return false
	}
	if ack.Chat == chat {
		return true
	}
	// whatsmeow may address a private chat using its linked identifier.
	if chat.Server != types.DefaultUserServer || ack.Chat.Server != types.HiddenUserServer || s.client.Store.LIDs == nil {
		return false
	}
	lid, err := s.client.Store.LIDs.GetLIDForPN(ctx, chat)
	return err == nil && lid == ack.Chat
}

func (s *session) changeMessage(ctx context.Context, thread *conversation, req request, send messageSender) response {
	s.mu.Lock()
	entry := thread.byID[req.ID]
	if s.phase != "ready" || s.stopping.Load() || s.book.chats[req.Chat] != thread || thread.ID != req.Chat || !s.targetOK(thread, entry) {
		s.mu.Unlock()
		return fail("unavailable")
	}
	if thread.ReadOnly {
		s.mu.Unlock()
		return fail("readonly")
	}
	var msg *waE2E.Message
	var stamp int64
	var mentions []mention
	if req.Op == "edit" {
		if !editable(entry, time.Now()) || req.Text == entry.displayText() {
			s.mu.Unlock()
			return fail("denied")
		}
		edited, ok := entry.editText(req.Text)
		if !ok {
			s.mu.Unlock()
			return fail("mention_edit")
		}
		text, _, info := content(edited)
		req.Text = text
		mentions = messageMentions(text, info)
		msg = s.client.BuildEdit(thread.chat, entry.ID, edited)
		protocol := msg.GetEditedMessage().GetMessage().GetProtocolMessage()
		stamp = protocol.GetTimestampMS()
		if stamp <= entry.editMS && entry.editMS-stamp < 100 {
			stamp = entry.editMS + 1
			protocol.TimestampMS = &stamp
		}
	} else {
		if req.Emoji == nil || !supportedReaction(*req.Emoji) || (*req.Emoji == "" && entry.Reaction == "") {
			s.mu.Unlock()
			return fail("unavailable")
		}
		msg = s.client.BuildReaction(thread.chat, entry.author, entry.ID, *req.Emoji)
		reaction := msg.GetReactionMessage()
		if reaction.GetKey().GetFromMe() != entry.Mine {
			s.mu.Unlock()
			return fail("unavailable")
		}
		stamp = reaction.GetSenderTimestampMS()
		if stamp <= entry.reactionMS && entry.reactionMS-stamp < 100 {
			stamp = entry.reactionMS + 1
			reaction.SenderTimestampMS = &stamp
		}
	}
	if (req.Op == "edit" && stamp < entry.editMS) || (req.Op == "react" && stamp < entry.reactionMS) {
		s.mu.Unlock()
		return fail("unavailable")
	}
	s.mu.Unlock()

	ack, err := send(ctx, thread.chat, msg)
	if err != nil || !s.validMessageAck(ctx, thread.chat, ack) {
		return fail("uncertain")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.phase != "ready" || s.stopping.Load() || s.book.chats[req.Chat] != thread || thread.byID[req.ID] != entry {
		return fail("uncertain")
	}
	var ok bool
	if req.Op == "edit" {
		s.book.resolveMentions(mentions)
		ok = thread.applyEdit(entry, req.Text, stamp, mentions...)
	} else {
		ok = thread.applyReaction(entry, *req.Emoji, stamp)
	}
	if !ok {
		return fail("uncertain")
	}
	return response{"ok": true, "id": entry.ID}
}
