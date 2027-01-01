package main

import (
	"context"
	"slices"
	"time"

	"go.mau.fi/whatsmeow/types"
)

// s.mu is held. A snapshot only advertises local eligibility. It must not
// query the network or create a call. Fetch membership after confirmation.
func (s *session) outgoingVoiceGroup(account, chat string) *conversation {
	t := s.book.chats[chat]
	if s.phase != "ready" || s.account != account || !callToken.MatchString(account) || s.stopping.Load() ||
		s.voice.engine == nil || s.groupInfo == nil || s.client == nil || s.client.Store == nil ||
		s.client.Store.GetLID().Server != types.HiddenUserServer || s.client.Store.GetLID().IsEmpty() ||
		t == nil || !t.Group || t.ID != chat || t.chat.Server != types.GroupServer || historyAddress(chat) != t.chat ||
		t.archived || t.privateHistory || t.ReadOnly || s.book.locked[t.chat] || cleanName(t.Title) == "" {
		return nil
	}
	return t
}

// Require the entire current roster, including exactly one local identity.
// Never silently trim a group to the first 31 recipients or fall back to a
// private call. Use only LIDs supplied for this group by WhatsApp.
func (s *session) groupDialTargets(group types.JID, info *types.GroupInfo) []string {
	if info == nil || info.JID != group || info.Suspended || info.IsParent || !info.LinkedParentJID.IsEmpty() ||
		info.IsDefaultSubGroup || info.IsIncognito || info.IsAnnounce || len(info.Participants) < 3 ||
		len(info.Participants) > 32 || info.ParticipantCount != 0 && info.ParticipantCount != len(info.Participants) {
		return nil
	}
	self := s.client.Store.GetLID().ToNonAD()
	seen := make(map[types.JID]bool, len(info.Participants)*2)
	targets := make([]string, 0, len(info.Participants)-1)
	for _, p := range info.Participants {
		lid, phone, ok := groupIdentity(p)
		if !ok || lid.IsEmpty() || seen[lid] ||
			s.book.locked[lid] || s.book.locked[s.book.aliases[lid]] {
			return nil
		}
		seen[lid] = true
		if !phone.IsEmpty() {
			if seen[phone] ||
				s.book.locked[phone] || s.self(phone) != (lid == self) ||
				!s.book.aliases[lid].IsEmpty() && s.book.aliases[lid] != phone ||
				!s.book.aliases[phone].IsEmpty() && s.book.aliases[phone] != lid {
				return nil
			}
			seen[phone] = true
		}
		if lid != self {
			targets = append(targets, lid.String())
		}
	}
	if !seen[self] {
		return nil
	}
	return targets
}

func (s *session) dialVoiceGroup(q request, attempt *voiceAttempt) voiceLink {
	s.mu.Lock()
	thread := s.outgoingVoiceGroup(q.Account, q.Chat)
	if thread == nil {
		s.mu.Unlock()
		return nil
	}
	group, name, revision := thread.chat, cleanName(thread.Title), thread.groupRevision
	s.mu.Unlock()

	ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
	defer cancel()
	info, err := s.groupInfo(ctx, group)
	if err != nil || ctx.Err() != nil || info == nil || cleanName(info.Name) != name {
		return nil
	}
	// Device discovery may race with a logout, chat lock or a replaced
	// thread. Repeat this gate immediately before transmitting the offer.
	check := func() []string {
		s.voice.mu.Lock()
		current := s.voice.active == attempt
		s.voice.mu.Unlock()
		s.mu.Lock()
		defer s.mu.Unlock()
		if !current || ctx.Err() != nil || s.outgoingVoiceGroup(q.Account, q.Chat) != thread ||
			thread.groupRevision != revision || cleanName(thread.Title) != name {
			return nil
		}
		return s.groupDialTargets(group, info)
	}
	targets := check()
	if len(targets) < 2 {
		return nil
	}
	link := s.voice.engine.dialGroup(ctx, group, targets, func() bool {
		return slices.Equal(check(), targets)
	})
	if source, ok := link.(voiceRosterSource); ok {
		attempt.roster = &voiceRoster{source: source, account: q.Account, group: group, thread: thread}
	}
	return link
}
