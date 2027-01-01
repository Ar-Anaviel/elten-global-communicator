package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"strings"
	"time"

	"go.mau.fi/whatsmeow/types"
)

type groupMember struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	Role            string `json:"role"`
	Self            bool   `json:"self"`
	jid, lid, phone types.JID
}

type groupSelection struct {
	account, name, ticket                string
	thread                               *conversation
	revision                             uint64
	expires                              time.Time
	members                              []groupMember
	canAdd, canRename, canMention, admin bool
}

func groupToken() string {
	var token [16]byte
	rand.Read(token[:])
	return hex.EncodeToString(token[:])
}

func (s *session) groupThread(r request) *conversation {
	t := s.book.chats[r.Chat]
	if s.phase != "ready" || s.stopping.Load() || s.account != r.Account || s.groupInfo == nil ||
		t == nil || !t.Group || t.ID != r.Chat || t.chat.Server != types.GroupServer || historyAddress(t.ID) != t.chat ||
		t.archived || t.privateHistory || s.book.locked[t.chat] || cleanName(t.Title) == "" {
		return nil
	}
	return t
}

func (s *session) groupMember(p types.GroupParticipant, info *types.GroupInfo) (groupMember, bool) {
	lid, phone, ok := groupIdentity(p)
	if !ok || !lid.IsEmpty() && !phone.IsEmpty() && (s.self(lid) != s.self(phone) ||
		!s.book.aliases[lid].IsEmpty() && s.book.aliases[lid] != phone ||
		!s.book.aliases[phone].IsEmpty() && s.book.aliases[phone] != lid) {
		return groupMember{}, false
	}
	m := groupMember{jid: p.JID, lid: lid, phone: phone, Role: "member", Self: s.self(p.JID)}
	if p.IsSuperAdmin || m.matches(info.OwnerJID) || m.matches(info.OwnerPN) {
		m.Role = "owner"
	} else if p.IsAdmin {
		m.Role = "admin"
	}
	if !m.Self && !s.book.locked[lid] && !s.book.locked[phone] && !s.book.locked[s.book.aliases[p.JID]] {
		m.Name = cleanName(s.book.name(p.JID), s.book.name(phone), s.book.name(lid))
		if internationalNumber.MatchString(phone.User) {
			m.Name = strings.TrimPrefix(m.Name+", +"+phone.User, ", ")
		}
	}
	return m, true
}

func (m groupMember) matches(id types.JID) bool {
	return !id.IsEmpty() && (id == m.lid || id == m.phone)
}

func (s *session) groupRoster(t *conversation, info *types.GroupInfo) *groupSelection {
	if !completeGroup(t.chat, info) || cleanName(info.Name) != t.Title || len(info.Participants) > 4096 {
		return nil
	}
	g := &groupSelection{thread: t, account: s.account, name: t.Title, revision: t.groupRevision}
	seen := make(map[types.JID]bool)
	self := false
	for _, p := range info.Participants {
		m, ok := s.groupMember(p, info)
		if !ok || m.Self && self {
			return nil
		}
		for _, j := range []types.JID{m.lid, m.phone} {
			if !j.IsEmpty() {
				if seen[j] || seen[s.book.aliases[j]] && !m.matches(s.book.aliases[j]) {
					return nil
				}
				seen[j] = true
			}
		}
		if m.Self {
			self, g.admin = true, p.IsAdmin || p.IsSuperAdmin
		}
		g.members = append(g.members, m)
	}
	if !self {
		return nil
	}
	g.canAdd = g.admin || info.MemberAddMode == types.GroupMemberAddModeAllMember && !info.IsJoinApprovalRequired
	g.canRename = g.admin || !info.IsLocked
	g.canMention = !t.ReadOnly && !info.IsEphemeral && (!info.IsAnnounce || g.admin)
	return g
}

func (g *groupSelection) selected(id string) groupMember {
	for _, m := range g.members {
		if m.ID == id {
			m.ID = ""
			return m
		}
	}
	return groupMember{}
}

func (g *groupSelection) allowed(r request, m groupMember, p *phoneTarget) bool {
	switch r.Action {
	case "leave":
		return true
	case "rename":
		return g.canRename && r.Text != g.name
	case "add":
		if !g.canAdd || p == nil {
			return false
		}
		for _, old := range g.members {
			if old.matches(p.lid) || old.matches(p.pn) {
				return false
			}
		}
		return true
	}
	if m.Self || m.Name == "" {
		return false
	}
	found := false
	for _, current := range g.members {
		current.ID = ""
		if strings.EqualFold(strings.Join(strings.Fields(current.Name), " "), strings.Join(strings.Fields(m.Name), " ")) {
			if current != m || found {
				return false
			}
			found = true
		}
	}
	if !found {
		return false
	}
	if r.Action == "mention" {
		return g.canMention && len(m.jid.User) <= 20
	}
	return g.admin && m.Role != "owner" && (r.Action == "remove" || r.Action == "promote" && m.Role == "member" ||
		r.Action == "demote" && m.Role == "admin")
}

func (s *session) loadGroup(ctx context.Context, r request) (*groupSelection, response) {
	s.mu.Lock()
	t := s.groupThread(r)
	if t == nil {
		s.mu.Unlock()
		return nil, fail("unavailable")
	}
	revision, name := t.groupRevision, t.Title
	s.mu.Unlock()
	info, err := s.groupInfo(ctx, t.chat)
	if err != nil {
		return nil, networkFailure(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if ctx.Err() != nil || s.groupThread(r) != t || t.groupRevision != revision || t.Title != name {
		return nil, fail("unavailable")
	}
	g := s.groupRoster(t, info)
	if g == nil {
		return nil, fail("unavailable")
	}
	if r.Op == "group_change" {
		return g, nil
	}
	g.ticket, g.expires = groupToken(), time.Now().Add(10*time.Minute)
	for i := range g.members {
		g.members[i].ID = groupToken()
	}
	s.groupChoice = g
	return nil, response{"ok": true, "account": g.account, "chat": t.ID, "name": g.name, "ticket": g.ticket,
		"members": g.members, "admin": g.admin, "can_add": g.canAdd, "can_rename": g.canRename, "can_mention": g.canMention}
}
