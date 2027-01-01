package main

import (
	"slices"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// The open thread can include older pages absent from the latest history
// response. Give their markers the same fresh, scoped permission as info.
func (s *session) markerPermissions(t *conversation, states *[]messageState) {
	if states == nil {
		return
	}
	now := time.Now()
	for i := range *states {
		state := &(*states)[i]
		if !state.Deleted {
			continue
		}
		entry := t.byID[state.ID]
		if me, _ := s.deleteRights(t, entry, now); me {
			state.CanDeleteMe = true
			state.DeleteRevision = s.deleteRevision(t, entry)
		}
	}
}

// Local removal and a revoke for everyone have different outcomes. Keep
// their fingerprints in separate domains of the same bounded index. The
// extra zero cannot occur in an actual message ID. A local removal wins.
func revokeKey(chat types.JID, e *item, author types.JID) string {
	who := "peer"
	if e.Mine {
		who = "self"
	} else if chat.Server == types.GroupServer {
		who = author.String()
	}
	return deletionKey(chat, e.ID+"\x00"+who)
}

func (a *archive) revoked(chat types.JID, e *item) bool {
	if len(a.deletions.seen) == 0 {
		return false
	}
	for _, j := range []types.JID{chat, a.aliases[chat]} {
		if j.IsEmpty() {
			continue
		}
		if a.deletions.seen[revokeKey(j, e, e.author)] {
			return true
		}
		if alt := a.aliases[e.author]; j.Server == types.GroupServer && !alt.IsEmpty() && a.deletions.seen[revokeKey(j, e, alt)] {
			return true
		}
	}
	return false
}

// Replacing the object also invalidates pending transfers, replies and
// edits which still refer to the original object. Never reuse its body.
func (e *item) marker() *item {
	return &item{message: message{Deleted: true, ID: e.ID, Time: e.Time, Mine: e.Mine, Sender: e.Sender}, author: e.author}
}

func (t *conversation) replaceRevoked(old *item) {
	if old == nil || old.Deleted {
		return
	}
	i := slices.Index(t.messages, old)
	if i < 0 {
		return
	}
	t.clearUnread(old)
	t.size -= old.contentSize()
	marker := old.marker()
	t.messages[i], t.byID[old.ID] = marker, marker
	t.Revision++
	t.refreshPreview()
}

// A protocol message carries the time of the revoke, not the original
// message. A missing original must wait for its own history row.
func (a *archive) markRevoked(chat types.JID, target *item) {
	if !validChat(chat) || !validID(target.ID) || !user(target.author) || a.deleted(chat, target.ID) {
		return
	}
	if chat.Server == types.GroupServer {
		a.excludeMissingID(chat, target.ID, 0)
	}
	for _, j := range []types.JID{chat, a.aliases[chat]} {
		if j.IsEmpty() {
			continue
		}
		a.deletions.add(revokeKey(j, target, target.author))
		if alt := a.aliases[target.author]; j.Server == types.GroupServer && !target.Mine && !alt.IsEmpty() {
			a.deletions.add(revokeKey(j, target, alt))
		}
		if t := a.chats[j.String()]; t != nil {
			if old := t.byID[target.ID]; old != nil && a.revoked(j, old) {
				t.replaceRevoked(old)
			}
		}
	}
}

// Only an admin revoke identified as such by the transport can refer
// to another participant. No membership or account lookup is required.
func (s *session) receiveRevoke(event *events.Message) {
	info := event.Info
	chat, sender := info.Chat.ToNonAD(), info.Sender.ToNonAD()
	protocol := event.Message.GetProtocolMessage()
	key := protocol.GetKey()
	if protocol == nil || protocol.Type == nil || protocol.GetType() != waE2E.ProtocolMessage_REVOKE ||
		!validChat(chat) || !user(sender) || s.self(sender) != info.IsFromMe || !validID(key.GetID()) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	group := chat.Server == types.GroupServer
	remote := parseAddress(key.GetRemoteJID())
	if key.GetRemoteJID() != "" && remote != chat && (remote.IsEmpty() || remote != s.book.aliases[chat]) &&
		(group || info.IsFromMe || !user(remote) || !s.self(remote)) {
		return
	}
	if !group && !info.IsFromMe && s.book.recipient(sender) != s.book.recipient(chat) {
		return
	}
	author := sender
	if info.Edit == types.EditAttributeAdminRevoke {
		author = parseAddress(key.GetParticipant())
		if !group || !info.IsGroup || remote != chat || key.FromMe == nil || key.GetFromMe() || !user(author) ||
			s.book.recipient(author) == s.book.recipient(sender) {
			return
		}
	} else if info.Edit != types.EditAttributeEmpty && info.Edit != types.EditAttributeSenderRevoke ||
		key.GetParticipant() != "" && s.book.recipient(parseAddress(key.GetParticipant())) != s.book.recipient(sender) {
		return
	}
	target := &item{message: message{ID: key.GetID(), Mine: s.self(author)}, author: author}
	s.book.markRevoked(chat, target)
}

// A verified history stub is the original row, with its own timestamp
// and participant. Its body can still contain stale text or media.
func (s *session) historyRevoke(chat types.JID, web *waWeb.WebMessageInfo) bool {
	key := web.GetKey()
	if web.GetMessageStubType() != waWeb.WebMessageInfo_REVOKE && web.GetMessageStubType() != waWeb.WebMessageInfo_ADMIN_REVOKE &&
		web.GetRevokeMessageTimestamp() == 0 {
		return false
	}
	if key.GetRemoteJID() != chat.String() || !validID(key.GetID()) {
		return true
	}
	event, err := s.client.ParseWebMessage(chat, web)
	if err != nil || event == nil {
		return true
	}
	author := event.Info.Sender.ToNonAD()
	if !user(author) || s.self(author) != key.GetFromMe() {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.book.lookup(chat)
	if t == nil || s.book.deleted(chat, key.GetID()) {
		return true
	}
	entry := &item{message: message{ID: key.GetID(), Mine: key.GetFromMe(), Time: unixTime(int64(web.GetMessageTimestamp()))}, author: author}
	s.book.markRevoked(chat, entry)
	if key.FromMe != nil && t.byID[entry.ID] == nil && entry.Time > 0 && !t.disappearing {
		if !entry.Mine {
			if s.book.people[author].push == "" {
				s.book.put(author, profile{push: cleanName(web.GetPushName())})
			}
			entry.Sender = s.book.name(author)
		}
		t.insert(entry.marker(), false)
	}
	return true
}
