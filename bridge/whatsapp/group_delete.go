package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func groupIdentity(p types.GroupParticipant) (lid, phone types.JID, ok bool) {
	lid, phone = p.LID, p.PhoneNumber
	if p.JID.Server == types.HiddenUserServer && lid.IsEmpty() {
		lid = p.JID
	} else if p.JID.Server == types.DefaultUserServer && phone.IsEmpty() {
		phone = p.JID
	}
	ok = p.Error == 0 && p.AddRequest == nil && !p.JID.IsEmpty() && (p.JID == lid || p.JID == phone) &&
		(lid == types.EmptyJID || lid.Server == types.HiddenUserServer && historyAddress(lid.String()) == lid) &&
		(phone == types.EmptyJID || phone.Server == types.DefaultUserServer && historyAddress(phone.String()) == phone)
	return
}

func completeGroup(group types.JID, info *types.GroupInfo) bool {
	return info != nil && info.JID == group && !info.Suspended && !info.IsParent && info.LinkedParentJID.IsEmpty() &&
		!info.IsDefaultSubGroup && !info.IsIncognito && (info.ParticipantCount == 0 || info.ParticipantCount == len(info.Participants))
}

// Require the exact account and author in the server's current group
// membership. A known alias must not contradict either participant.
func (s *session) mayModerate(group, author types.JID, info *types.GroupInfo) bool {
	if !completeGroup(group, info) {
		return false
	}
	var admin, other bool
	for _, p := range info.Participants {
		lid, phone, ok := groupIdentity(p)
		isMe := user(p.JID) && s.self(p.JID) || user(lid) && s.self(lid) || user(phone) && s.self(phone)
		isAuthor := author == p.JID || author == lid || author == phone
		if !isMe && !isAuthor {
			continue
		}
		if !ok || isMe && isAuthor || isMe && admin || isAuthor && other ||
			!lid.IsEmpty() && !phone.IsEmpty() && (s.self(lid) != s.self(phone) ||
				!s.book.aliases[lid].IsEmpty() && s.book.aliases[lid] != phone ||
				!s.book.aliases[phone].IsEmpty() && s.book.aliases[phone] != lid) {
			return false
		}
		if isMe {
			if !p.IsAdmin && !p.IsSuperAdmin {
				return false
			}
			admin = true
		} else {
			other = true
		}
	}
	return admin && other
}

// Called with s.mu held, returning with the same lock held. Neither the
// preflight nor the final check is cached. The roster query runs unlocked.
func (s *session) groupDeletion(ctx context.Context, t *conversation, e *item, r request) (bool, bool) {
	if !t.Group || t.chat.Server != types.GroupServer || e.Mine {
		return false, false
	}
	if s.groupInfo == nil || t.ReadOnly || !withinRevokeWindow(e, time.Now()) {
		return true, false
	}
	chat, revision := t.chat, t.groupRevision
	s.mu.Unlock()
	query, cancel := context.WithTimeout(ctx, 4*time.Second)
	info, err := s.groupInfo(query, chat)
	s.mu.Lock()
	defer cancel()
	now := time.Now()
	me, _ := s.deleteRights(t, e, now)
	if !me || s.account != r.Account || t.chat != chat || t.byID[r.ID] != e || s.deleteRevision(t, e) != r.DeleteRevision || ctx.Err() != nil {
		return false, false
	}
	if err != nil || query.Err() != nil || t.ReadOnly || t.groupRevision != revision || !withinRevokeWindow(e, now) || !s.mayModerate(chat, e.author, info) {
		return true, false
	}
	// BuildMessageKey compares user parts without the JID server. Reject
	// an ambiguous numeric ID rather than issuing a sender revoke.
	key := s.client.BuildMessageKey(chat, e.author, e.ID)
	return true, !key.GetFromMe() && key.GetParticipant() == e.author.String()
}
