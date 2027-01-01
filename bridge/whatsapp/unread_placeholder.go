package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Only an explicit ciphertext placeholder qualifies. A count, a quoted ID,
// an unsupported payload or a metadata-only row is not a request key.
// The placeholder and its retry delay live only in the current session.
type unreadPlaceholder struct {
	id     string
	author types.JID
	stamp  int64
	next   time.Time
}

func (p *unreadPlaceholder) matches(e *item) bool {
	return p != nil && e != nil && !e.Mine && p.id == e.ID && p.stamp == e.Time && p.author == e.author
}

// Never offer a previously deleted or intentionally unavailable ID, even
// when an older history page arrives after the deletion. The empty key is
// the group's clear-through time. Nothing here is written to the cache.
func (s *session) excludePlaceholder(chat types.JID, id string, through int64) {
	chat = chat.ToNonAD()
	if chat.Server != types.GroupServer || !validChat(chat) || through == 0 && !validID(id) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.book.excludeMissingID(chat, id, through)
}

func (a *archive) excludeMissingID(chat types.JID, id string, through int64) {
	if a.placeholderExclusions == nil {
		a.placeholderExclusions = make(map[types.JID]map[string]int64)
	}
	rows := a.placeholderExclusions[chat]
	if rows == nil && len(a.placeholderExclusions) < maxChats {
		rows = make(map[string]int64)
		a.placeholderExclusions[chat] = rows
	}
	if rows != nil {
		if id == "" || len(rows) >= maxMessages {
			if through <= 0 {
				through = time.Now().Unix()
			}
			rows[""] = max(rows[""], through)
		} else {
			rows[id] = 1
		}
	}
	if t := a.lookup(chat); t != nil && t.missingUnread != nil {
		p := t.missingUnread
		if id == p.id || id == "" && (through <= 0 || p.stamp <= through) {
			t.dropPlaceholder(p.id)
		}
	}
}

func (a *archive) excludedPlaceholder(group types.JID, id string, stamp int64) bool {
	rows := a.placeholderExclusions[group]
	return rows == nil && len(a.placeholderExclusions) >= maxChats || rows[id] != 0 || stamp <= rows[""] || a.deleted(group, id)
}

// The group and participant must be unambiguous in the actual web message,
// even if ParseWebMessage was given the enclosing conversation separately.
func placeholderSender(group types.JID, web *waWeb.WebMessageInfo) types.JID {
	key := web.GetKey()
	if group.Server != types.GroupServer || key.GetRemoteJID() != group.String() ||
		key.FromMe == nil || key.GetFromMe() || !validID(key.GetID()) || web.GetIgnore() ||
		web.GetRevokeMessageTimestamp() != 0 || web.GetQuarantinedMessage() != nil ||
		web.GetKeepInChat() != nil || web.GetClearMedia() || web.GetIsGroupHistoryMessage() ||
		web.GetEphemeralOffToOn() || web.GetBroadcast() || web.GetStatusAlreadyViewed() ||
		protectedEvent(&events.Message{SourceWebMsg: web}) {
		return types.EmptyJID
	}
	sender := parseAddress(web.GetParticipant())
	if web.GetParticipant() == "" {
		sender = parseAddress(key.GetParticipant())
	} else if key.GetParticipant() != "" && sender != parseAddress(key.GetParticipant()) {
		return types.EmptyJID
	}
	if !user(sender) {
		return types.EmptyJID
	}
	return sender
}

// Called only for an authoritative unread snapshot while s.mu is held.
func (s *session) trackUnreadPlaceholder(t *conversation, raw *waHistorySync.Conversation) {
	p := s.unreadCandidate(t, raw)
	if p != nil {
		// unreadIDs cannot assign an unread bit to a row with no visible item.
		t.Unread = 1
		if old := t.missingUnread; old != nil && old.id == p.id && old.author == p.author && old.stamp == p.stamp {
			return // Preserve an in-flight lookup and its retry delay.
		}
	}
	if t.missingUnread != p {
		t.missingUnread = p
		t.Revision++
	}
}

func (s *session) unreadCandidate(t *conversation, raw *waHistorySync.Conversation) *unreadPlaceholder {
	if !t.Group || t.ReadOnly || t.sharingLimited || !s.allowPhoneHistory(t) ||
		len(t.messages) != 0 || t.manualUnread || raw.GetUnreadCount() != 1 || t.syncedAt <= 0 ||
		raw.GetLastMsgTimestamp() != uint64(t.syncedAt) {
		return nil
	}
	// Groups may contain older service rows. Require a unique newest row,
	// independent of their order, and reject conflicting copies of its ID.
	var web *waWeb.WebMessageInfo
	for _, row := range raw.GetMessages() {
		w := row.GetMessage()
		if w.GetMessageTimestamp() < raw.GetLastMsgTimestamp() {
			continue
		}
		if web != nil || w.GetMessageTimestamp() > raw.GetLastMsgTimestamp() {
			return nil
		}
		web = w
	}
	if web.GetMessageStubType() != waWeb.WebMessageInfo_CIPHERTEXT || web.GetMessage() != nil ||
		len(web.GetMessageStubParameters()) != 0 || web.GetStatus() >= waWeb.WebMessageInfo_READ {
		return nil
	}
	author := placeholderSender(t.chat, web)
	id := web.GetKey().GetID()
	if author.IsEmpty() || s.self(author) || s.book.excludedPlaceholder(t.chat, id, t.syncedAt) {
		return nil
	}
	for _, row := range raw.GetMessages() {
		if other := row.GetMessage(); other != web && other.GetKey().GetID() == id {
			return nil
		}
	}
	return &unreadPlaceholder{id: id, author: author, stamp: t.syncedAt}
}

func (t *conversation) dropPlaceholder(id string) {
	if p := t.missingUnread; p != nil && p.id == id {
		t.missingUnread = nil
		t.Unread = max(0, t.Unread-1)
		t.Revision++
	}
}

func (s *session) canRecoverUnread(t *conversation) bool {
	if s.phase != "ready" || s.stopping.Load() || !s.allowPhoneHistory(t) || !t.Group ||
		t.ReadOnly || t.sharingLimited || t.manualUnread || t.Unread != 1 || len(t.messages) != 0 {
		return false
	}
	p := t.missingUnread
	return p != nil && p.stamp == t.syncedAt && p.stamp >= t.Time &&
		!s.client.Store.GetJID().IsEmpty() && !s.client.BuildMessageKey(t.chat, p.author, p.id).GetFromMe() &&
		!s.book.excludedPlaceholder(t.chat, p.id, p.stamp)
}

func (s *session) recoverUnread(ctx context.Context, t *conversation) response {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ctx.Err() != nil || !s.canRecoverUnread(t) {
		return fail("unavailable")
	}
	p := t.missingUnread
	if s.mediaReplies != nil || time.Now().Before(p.next) {
		return fail("busy")
	}
	owner := s.client.Store.GetJID()
	p.next = time.Now().Add(20 * time.Second)
	event, _, reason := s.phoneCopy(ctx, t.chat, p.author, p.id, mediaPhoneTimeout)
	if ctx.Err() != nil || owner != s.client.Store.GetJID() || s.book.chats[t.ID] != t {
		return fail("unavailable")
	}
	if p.matches(t.byID[p.id]) && s.allowPhoneHistory(t) {
		return response{"ok": true} // A normal delivery won the race.
	}
	if t.missingUnread != p || !s.canRecoverUnread(t) {
		return fail("unavailable")
	}
	if event == nil {
		return fail(reason)
	}
	web := event.SourceWebMsg
	if event.Info.Chat != t.chat || event.Info.ID != p.id || event.Info.Sender.ToNonAD() != p.author ||
		event.Info.IsFromMe || event.Info.Timestamp.Unix() != p.stamp || web.GetKey().GetID() != p.id ||
		int64(web.GetMessageTimestamp()) != p.stamp || web.GetKey().GetRemoteJID() != t.chat.String() {
		return fail("media_mismatch")
	}
	entry := decodeFor(event, s.self)
	if !p.matches(entry) || placeholderSender(t.chat, web) != p.author ||
		web.GetMessageStubType() != waWeb.WebMessageInfo_UNKNOWN || web.GetMessage() == nil ||
		event.Message.GetProtocolMessage() != nil {
		// The requested row itself is restricted or unsupported. Do not
		// offer to fetch it again or expose its payload.
		s.book.excludeMissingID(t.chat, p.id, 0)
		return fail("media_mismatch")
	}
	entry.Sender = s.book.name(entry.author)
	s.book.resolveMentions(entry.mentions)
	t.insert(entry, false)
	if t.byID[p.id] != entry {
		return fail("unavailable")
	}
	if web.GetStatus() >= waWeb.WebMessageInfo_READ {
		t.clearUnread(entry)
	}
	s.book.applyPendingReads(t)
	return response{"ok": true}
}
