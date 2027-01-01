package main

import (
	"context"
	"strings"
	"time"
	"unicode/utf8"

	"egc.local/sessionvault/messagetext"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

type groupClient interface {
	GetBlocklist(context.Context, string) (*types.Blocklist, error)
	CreateGroup(context.Context, whatsmeow.ReqCreateGroup) (*types.GroupInfo, error)
	LeaveGroup(context.Context, types.JID) error
	SetGroupName(context.Context, types.JID, string) error
	UpdateGroupParticipants(context.Context, types.JID, []types.JID, whatsmeow.ParticipantChange) ([]types.GroupParticipant, error)
	SendMessage(context.Context, types.JID, *waE2E.Message, ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error)
}

func (r request) groupOperation() bool {
	return r.Op == "group_members" || r.Op == "group_change"
}

func (r request) groupFields() map[string]bool {
	want := map[string]bool{"op": true, "account": true}
	if r.Op == "group_members" {
		want["chat"] = true
		return want
	}
	want["action"] = true
	if r.Action != "create" {
		want["chat"], want["ticket"] = true, true
	}
	switch r.Action {
	case "create", "add":
		want["recipient"] = true
	case "promote", "demote", "remove", "mention":
		want["id"] = true
	}
	if r.Action == "create" || r.Action == "rename" || r.Action == "mention" {
		want["text"] = true
	}
	return want
}

func (r request) validGroupRequest() bool {
	if !callToken.MatchString(r.Account) || !r.groupOperation() {
		return false
	}
	if r.Op == "group_members" {
		return historyAddress(r.Chat).Server == types.GroupServer && r == (request{Op: r.Op, Account: r.Account, Chat: r.Chat})
	}
	expected := request{Op: r.Op, Account: r.Account, Action: r.Action}
	if r.Action != "create" {
		if !callToken.MatchString(r.Ticket) || historyAddress(r.Chat).Server != types.GroupServer {
			return false
		}
		expected.Chat, expected.Ticket = r.Chat, r.Ticket
	}
	switch r.Action {
	case "create", "add":
		if !validRecipient.MatchString(r.Recipient) {
			return false
		}
		expected.Recipient = r.Recipient
	case "promote", "demote", "remove", "mention":
		if !callToken.MatchString(r.ID) {
			return false
		}
		expected.ID = r.ID
	case "leave", "rename":
	default:
		return false
	}
	if r.Action == "create" || r.Action == "rename" {
		if r.Text == "" || cleanName(r.Text) != r.Text || utf8.RuneCountInString(r.Text) > 25 {
			return false
		}
		expected.Text = r.Text
	} else if r.Action == "mention" {
		if strings.TrimSpace(r.Text) == "" || !messagetext.Fits(r.Text, messagetext.WhatsApp) {
			return false
		}
		expected.Text = r.Text
	}
	return expected == r
}

func groupFailure(err error) response {
	reason := networkFailure(err)
	switch reason["error"] {
	case "denied", "unavailable", "format", "busy", "expired":
		return reason
	}
	return fail("uncertain")
}

func (m groupMember) confirms(p types.GroupParticipant) bool {
	lid, phone, ok := groupIdentity(p)
	return ok && m.matches(p.JID) && (lid.IsEmpty() || m.lid.IsEmpty() || lid == m.lid) &&
		(phone.IsEmpty() || m.phone.IsEmpty() || phone == m.phone)
}

func (s *session) createGroup(ctx context.Context, r request, p *phoneTarget, client groupClient) response {
	s.mu.Lock()
	full := len(s.book.chats) >= maxChats
	s.mu.Unlock()
	if full {
		return fail("busy")
	}
	info, err := client.CreateGroup(ctx, whatsmeow.ReqCreateGroup{Name: r.Text, Participants: []types.JID{p.lid}})
	if err != nil {
		return groupFailure(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if info == nil || info.JID.Server != types.GroupServer || historyAddress(info.JID.String()) != info.JID ||
		info.Name != r.Text || s.account != r.Account || s.phase != "ready" || s.stopping.Load() ||
		!info.OwnerJID.IsEmpty() && !s.self(info.OwnerJID) || !info.OwnerPN.IsEmpty() && !s.self(info.OwnerPN) ||
		info.IsParent || !info.LinkedParentJID.IsEmpty() || s.book.locked[info.JID] {
		return fail("uncertain")
	}
	member := groupMember{lid: p.lid, phone: p.pn}
	added := false
	for _, row := range info.Participants {
		if member.confirms(row) {
			added = true
		}
	}
	if s.book.chats[info.JID.String()] == nil && len(s.book.chats) < maxChats {
		s.book.ensure(info.JID, time.Now().Unix())
	}
	s.book.setGroupName(info.JID, r.Text)
	return response{"ok": true, "account": r.Account, "chat": info.JID.String(), "action": r.Action, "added": added}
}

func (s *session) changeGroup(ctx context.Context, r request, client groupClient) response {
	if !r.validGroupRequest() || r.Op != "group_change" {
		return fail("format")
	}
	s.mu.Lock()
	old := s.groupChoice
	if r.Action != "create" {
		if old == nil || old.ticket != r.Ticket || old.account != r.Account || s.groupThread(r) != old.thread ||
			old.thread.Title != old.name || !time.Now().Before(old.expires) {
			s.mu.Unlock()
			return fail("unavailable")
		}
		s.groupChoice = nil
	}
	s.mu.Unlock()
	var p *phoneTarget
	if r.Recipient != "" {
		var failure response
		p, failure = s.confirmedPhone(ctx, r, client.GetBlocklist)
		if failure != nil {
			return failure
		}
		if r.Action == "create" {
			return s.createGroup(ctx, r, p, client)
		}
	}
	member := old.selected(r.ID)
	if !old.allowed(r, member, p) {
		return fail("denied")
	}
	g, failure := s.loadGroup(ctx, r)
	if failure != nil {
		return failure
	}
	if g.thread != old.thread || g.name != old.name || !g.allowed(r, member, p) {
		return fail("unavailable")
	}
	s.mu.Lock()
	t := g.thread
	current := s.groupThread(r) == t && t.groupRevision == g.revision && t.Title == g.name && time.Now().Before(old.expires)
	if p != nil {
		_, reason := s.checkTarget(p)
		current = current && reason == "" && time.Now().Before(p.expires)
		member = groupMember{jid: p.lid, lid: p.lid, phone: p.pn}
	}
	s.mu.Unlock()
	if !current || ctx.Err() != nil {
		return fail("unavailable")
	}
	result := response{"ok": true, "account": r.Account, "chat": r.Chat, "action": r.Action, "ticket": r.Ticket}
	var err error
	switch r.Action {
	case "mention":
		r.Text = "@" + member.jid.User + " " + r.Text
		if !messagetext.Fits(r.Text, messagetext.WhatsApp) {
			return fail("format")
		}
		msg := &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &r.Text,
			ContextInfo: &waE2E.ContextInfo{MentionedJID: []string{member.jid.String()}}}}
		sent := s.submitText(ctx, t, r, msg, client.SendMessage, &member)
		if sent["ok"] != true {
			return sent
		}
		result["id"] = sent["id"]
		return result
	case "rename":
		err = client.SetGroupName(ctx, t.chat, r.Text)
	case "leave":
		err = client.LeaveGroup(ctx, t.chat)
	default:
		var rows []types.GroupParticipant
		rows, err = client.UpdateGroupParticipants(ctx, t.chat, []types.JID{member.jid}, whatsmeow.ParticipantChange(r.Action))
		if err == nil {
			if len(rows) != 1 || !member.matches(rows[0].JID) {
				return fail("uncertain")
			}
			if rows[0].Error != 0 || rows[0].AddRequest != nil {
				return fail("denied")
			}
			if !member.confirms(rows[0]) {
				return fail("uncertain")
			}
		}
	}
	if err != nil {
		return groupFailure(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.groupThread(r) != t {
		return fail("uncertain")
	}
	t.groupRevision++
	if r.Action == "rename" && t.Title == g.name {
		s.book.setGroupName(t.chat, r.Text)
	} else if r.Action == "leave" {
		t.ReadOnly = true
		t.Revision++
	}
	return result
}
