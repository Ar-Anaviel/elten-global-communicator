package main

import (
	"context"
	"crypto/rand"
	"slices"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
)

// Only an explicit single-chat action may use this snapshot. No message ID
// is available, so no individual receipt can be sent. syncedAt is the
// WhatsApp conversation watermark stored with the count, never wall time.
type emptyReadTarget struct {
	token                 string
	owner                 types.JID
	stamp, activity, mark int64
	revision              uint64
	unread                int
	manual, recoverable   bool
}

// Called with s.mu held.
func (s *session) emptyReadState(t *conversation) (emptyReadTarget, bool) {
	owner := s.client.Store.GetJID()
	if owner.IsEmpty() || s.phase != "ready" || s.stopping.Load() || !s.allowPhoneHistory(t) ||
		t.ID != t.chat.String() || !validChat(t.chat) || len(t.messages) != 0 || t.Preview != nil ||
		t.unreadCount() <= 0 || t.syncedAt <= 0 || t.syncedAt < t.Time || t.syncedAt >= time.Now().Unix() {
		return emptyReadTarget{}, false
	}
	return emptyReadTarget{owner: owner, stamp: t.syncedAt, activity: t.Time, mark: t.readMarkMS,
		revision: t.Revision, unread: t.Unread, manual: t.manualUnread, recoverable: s.canRecoverUnread(t)}, true
}

func (s *session) emptyReadToken(t *conversation) string {
	state, ok := s.emptyReadState(t)
	if !ok {
		t.emptyRead = nil
		return ""
	}
	if t.emptyRead != nil {
		state.token = t.emptyRead.token
		if state == *t.emptyRead {
			return state.token
		}
	}
	state.token = rand.Text()
	t.emptyRead = &state
	return state.token
}

func (s *session) markEmptyRead(ctx context.Context, thread *conversation, req request) response {
	s.mu.Lock()
	defer s.mu.Unlock()
	changed := response{"ok": true, "changed": true}
	before, ok := s.emptyReadState(thread)
	before.token = req.ID
	if !ok || ctx.Err() != nil || req.Chat != thread.ID || thread.emptyRead == nil || before != *thread.emptyRead {
		return changed
	}
	thread.emptyRead = nil
	patch := appstate.BuildMarkChatAsRead(thread.chat, true, time.Unix(before.stamp, 0), nil)
	patch.Timestamp = time.Now()
	ms := patch.Timestamp.UnixMilli()
	if ms <= before.mark {
		return changed
	}
	thread.localEmptyReadMS = ms
	s.mu.Unlock()
	err := s.sendReadState(ctx, patch)
	s.mu.Lock()
	after, ok := s.emptyReadState(thread)
	after.token = req.ID
	if !ok || before != after || ctx.Err() != nil {
		return changed
	}
	if err != nil {
		return networkFailure(err)
	}
	thread.readMarkMS = ms
	thread.setRead(true)
	return response{"ok": true, "unread": 0}
}

// WhatsApp expects one receipt per sender, with the newest ID first. Retain
// the original entries so a deletion and re-insertion cannot change the range.
func pendingReceipts(rows []*item) map[types.JID][]*item {
	senders := make(map[types.JID][]*item)
	for _, entry := range slices.Backward(rows) {
		if entry.Unread && !entry.Mine {
			senders[entry.author] = append(senders[entry.author], entry)
		}
	}
	return senders
}

func (s *session) markPlayed(ctx context.Context, thread *conversation, req request, privacy func(context.Context) types.PrivacySettings) response {
	s.mu.Lock()
	entry := thread.byID[req.ID]
	owner := s.client.Store.GetJID()
	current := func() bool {
		return ctx.Err() == nil && s.phase == "ready" && !s.stopping.Load() && req.Account != "" && req.Account == s.account &&
			s.client.Store.GetJID() == owner && s.book.chats[req.Chat] == thread && thread.byID[req.ID] == entry &&
			s.canDownloadMedia(thread, entry) && !entry.Mine && entry.Media.Kind == "voice"
	}
	if !current() {
		s.mu.Unlock()
		return fail("unavailable")
	}
	chat, sender := thread.chat, entry.author
	s.mu.Unlock()

	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	// MarkRead only applies the read-receipt preference to ordinary reads.
	// Never send a played receipt if the user's preference is unknown.
	if privacy(ctx).ReadReceipts != types.PrivacySettingAll {
		return response{"ok": true, "sent": false}
	}
	s.mu.Lock()
	valid := current() && thread.chat == chat && entry.author == sender
	s.mu.Unlock()
	if !valid {
		return fail("unavailable")
	}
	if err := s.markRead(ctx, []types.MessageID{req.ID}, time.Now(), chat, sender, types.ReceiptTypePlayed); err != nil {
		return networkFailure(err)
	}
	return response{"ok": true, "sent": true}
}

// Keep only the failed chat mutation, never a copy of the message or its
// receipts. A new arrival, a replaced row or another device's marker wins.
type pendingReadMarker struct {
	id             string
	sentMS, markMS int64
	missing        int
}

// Called with s.mu held. The same millisecond stamp also identifies our
// original echo if it arrives after the retry has already been sent.
func (thread *conversation) pendingMarker() *pendingReadMarker {
	p := thread.pendingRead
	if p == nil {
		return nil
	}
	last := thread.byID[p.id]
	if last == nil || last.Deleted || last.localReadMS != p.sentMS || len(thread.messages) == 0 ||
		thread.messages[len(thread.messages)-1] != last || last.Time < thread.syncedAt ||
		thread.readMarkMS != p.markMS || thread.manualUnread || thread.Unread != p.missing {
		thread.pendingRead = nil
		return nil
	}
	return p
}

func (s *session) changeRead(ctx context.Context, thread *conversation, req request) response {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.book.chats[req.Chat] != thread || s.phase != "ready" || len(thread.messages) == 0 {
		return fail("unavailable")
	}
	read := req.Op != "unread"
	automatic := req.Op == "read_message"
	end := len(thread.messages)
	if automatic {
		// The order shown in history is authoritative, including ties within
		// one second. A sent message can bound a read but never gets a receipt.
		end = slices.Index(thread.messages, thread.byID[req.ID]) + 1
		if end == 0 {
			return fail("unavailable")
		}
	} else if read && thread.messages[end-1].ID != req.ID {
		return fail("unavailable")
	}
	target := thread.messages[end-1]
	current := func() bool {
		return s.book.chats[req.Chat] == thread && s.phase == "ready" && thread.byID[target.ID] == target
	}
	reply := func() response { return response{"ok": true, "unread": thread.unreadCount()} }
	pending := thread.pendingMarker()
	retry := automatic && pending != nil && pending.id == target.ID
	atEnd := end == len(thread.messages) && target.Time >= thread.syncedAt
	if automatic && req.Value != nil && *req.Value && !retry {
		// A marker-only retry must never become a fresh read of a changed range.
		if atEnd && target.localReadMS != 0 && target.localReadMS == thread.readMarkMS && thread.unreadCount() == 0 {
			return reply()
		}
		result := reply()
		result["sync_failed"], result["changed"] = true, true
		return result
	}
	if automatic && thread.Unread == 0 && !retry {
		// A manual reminder alone is not an unread incoming message.
		return reply()
	}
	if !target.Mine && target.author.IsEmpty() {
		return fail("unavailable")
	}

	// A partial sync may include only the tail of the unread messages. Clear
	// the unseen count only on a confirmed marker for the actual last row.
	missing := 0
	if retry {
		missing = pending.missing
	} else if read {
		previousMark := thread.readMarkMS
		senders := pendingReceipts(thread.messages[:end])
		known := 0
		for sender, entries := range senders {
			if sender.IsEmpty() {
				return fail("unavailable")
			}
			known += len(entries)
		}
		if atEnd {
			missing = max(0, thread.Unread-known)
		}
		for sender, entries := range senders {
			ids := make([]types.MessageID, 0, len(entries))
			for _, entry := range entries {
				if thread.byID[entry.ID] != entry {
					return fail("unavailable")
				}
				if entry.Unread {
					ids = append(ids, entry.ID)
				}
			}
			if len(ids) == 0 {
				continue
			}
			s.mu.Unlock()
			err := s.markRead(ctx, ids, time.Now(), thread.chat, sender)
			s.mu.Lock()
			if err != nil {
				return networkFailure(err)
			}
			if !current() {
				return fail("unavailable")
			}
			for _, entry := range entries {
				if thread.byID[entry.ID] == entry {
					if previousMark == thread.readMarkMS {
						thread.acknowledge(entry)
					} else {
						thread.clearUnread(entry)
					}
				}
			}
		}
		if previousMark != thread.readMarkMS || automatic && !atEnd && (thread.Unread > 0 || len(senders) == 0) {
			return reply()
		}
	}

	// Receipts alone do not update the chat marker on all devices. Never
	// advance this boundary to a message received during a network call.
	author := target.author
	if target.Mine {
		author = types.EmptyJID
	}
	key := s.client.BuildMessageKey(thread.chat, author, target.ID)
	patch := appstate.BuildMarkChatAsRead(thread.chat, read, time.Unix(target.Time, 0), key)
	patch.Timestamp = time.Now()
	if retry {
		patch.Timestamp = time.UnixMilli(pending.sentMS)
	}
	beforeMark := thread.readMarkMS
	if read {
		target.localReadMS = patch.Timestamp.UnixMilli()
	}
	if automatic {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
	}
	s.mu.Unlock()
	err := s.sendReadState(ctx, patch)
	s.mu.Lock()
	if !current() {
		return fail("unavailable")
	}
	if retry && thread.pendingRead == nil && thread.readMarkMS == pending.sentMS {
		return reply()
	}
	if err != nil {
		if !automatic {
			return networkFailure(err)
		}
		// Keep any receipts that succeeded, even if the chat marker failed.
		result := reply()
		result["sync_failed"] = true
		if atEnd {
			thread.pendingRead = &pendingReadMarker{target.ID, patch.Timestamp.UnixMilli(), beforeMark, missing}
			result["retry_marker"] = thread.pendingMarker() != nil
		}
		return result
	}
	if patch.Timestamp.UnixMilli() < thread.readMarkMS {
		return reply()
	}
	thread.readMarkMS = patch.Timestamp.UnixMilli()
	thread.pendingRead = nil
	if !read {
		if thread.messages[len(thread.messages)-1] == target {
			thread.setRead(false)
		}
	} else if missing > 0 || !automatic {
		thread.confirmRead(missing)
	}
	return reply()
}

func (thread *conversation) confirmRead(missing int) {
	// Do not call setRead(true) here. New messages may have arrived while
	// updating the marker, and a linked device may have adjusted the count.
	known := 0
	for _, entry := range thread.messages {
		if entry.Unread {
			known++
		}
	}
	remaining := max(known, thread.Unread-missing)
	if remaining != thread.Unread || thread.manualUnread {
		thread.Unread = remaining
		thread.manualUnread = false
		thread.Revision++
	}
	thread.readChanged = true
}
