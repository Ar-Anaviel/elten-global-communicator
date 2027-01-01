package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"strings"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

type phoneTarget struct {
	token, account string
	expires        time.Time
	pn, lid        types.JID
	original       *conversation
	contact        profile
}

type phoneLookup func(context.Context, []string) ([]types.IsOnWhatsAppResponse, error)
type blockedLookup func(context.Context, string) (*types.Blocklist, error)

type lookupLabel struct {
	title   string
	expires time.Time
	active  bool
}

func (thread *conversation) canShowLookupTitle() bool {
	return thread.chat.Server == types.HiddenUserServer && !thread.ReadOnly && !thread.archived &&
		!thread.disappearing && !thread.privateHistory && !thread.sharingLimited
}

// Call with s.mu held. Neither lookup nor a failed send may create an empty
// chat, evict another history or associate an unconfirmed alias.
func (s *session) checkTarget(p *phoneTarget) (*conversation, string) {
	if s.phase != "ready" || s.stopping.Load() || s.account == "" || p.account != s.account {
		return nil, "offline"
	}
	a := &s.book
	if a.locked[p.pn] || a.locked[p.lid] || s.self(p.pn) || s.self(p.lid) {
		return nil, "denied"
	}
	var found *conversation
	for _, j := range []types.JID{p.pn, p.lid} {
		if alt := a.aliases[j]; !alt.IsEmpty() && alt != p.pn && alt != p.lid {
			return nil, "unavailable"
		}
		if thread := a.chats[j.String()]; thread != nil {
			if thread.ReadOnly {
				return nil, "readonly"
			}
			if found != nil && found != thread {
				return nil, "unavailable"
			}
			found = thread
		}
	}
	if p.original != nil && p.original != found {
		return nil, "unavailable"
	}
	if found == nil && len(a.chats) >= maxChats {
		return nil, "busy"
	}
	return found, ""
}

// A cached alias alone cannot prove who owns a reassigned phone number.
func verifiedPhone(ctx context.Context, account, phone string, lookup phoneLookup) (*phoneTarget, response) {
	if !internationalNumber.MatchString(phone) {
		return nil, fail("format")
	}
	rows, err := lookup(ctx, []string{"+" + phone})
	if err != nil {
		return nil, networkFailure(err)
	}
	if len(rows) != 1 || !rows[0].IsIn {
		return nil, fail("unavailable")
	}
	row := rows[0]
	pn := types.NewJID(phone, types.DefaultUserServer)
	lid := row.JID
	if row.PhoneNumber != pn || (row.Query != "" && strings.TrimPrefix(row.Query, "+") != phone) ||
		lid.Server != types.HiddenUserServer || !user(lid) || lid != lid.ToNonAD() {
		return nil, fail("unavailable")
	}
	p := &phoneTarget{account: account, pn: pn, lid: lid}
	if row.VerifiedName != nil {
		p.contact.business = cleanName(row.VerifiedName.Details.GetVerifiedName())
	}
	return p, nil
}

func (s *session) probePhone(ctx context.Context, phone string, lookup phoneLookup) response {
	s.mu.Lock()
	if s.probed != nil && s.probed.original != nil {
		s.probed.original.lookupTitle = nil
	}
	s.probed = nil
	ready := s.phase == "ready" && !s.stopping.Load()
	account := s.account
	s.mu.Unlock()
	if !ready || account == "" {
		return fail("offline")
	}
	p, failure := verifiedPhone(ctx, account, phone, lookup)
	if failure != nil {
		return failure
	}
	pn, lid := p.pn, p.lid
	verified := p.contact.business
	p.contact, _ = s.localProfile(pn, lid)
	p.contact.business = cleanName(verified, p.contact.business)
	var token [32]byte
	rand.Read(token[:])
	p.token = hex.EncodeToString(token[:])
	s.mu.Lock()
	defer s.mu.Unlock()
	original, reason := s.checkTarget(p)
	if reason != "" {
		return fail(reason)
	}
	p.original = original
	p.expires = time.Now().Add(5 * time.Minute)
	s.probed = p
	name := cleanName(p.contact.saved, s.book.name(pn), s.book.name(lid), p.contact.business, p.contact.push)
	title := firstLabel(name, "+"+phone)
	result := response{"ok": true, "recipient": p.token, "title": title, "phone": phone}
	// Use the exact snapshot key, which can be either the phone number or
	// the LID. A new contact has no chat until the first send succeeds.
	if original != nil {
		result["chat"] = original.ID
		if original.Title == "" && original.chat == p.lid && original.canShowLookupTitle() && s.book.aliases[p.lid].IsEmpty() {
			original.lookupTitle = &lookupLabel{title: title, expires: p.expires}
		}
	}
	return result
}

func (s *session) confirmedPhone(ctx context.Context, req request, blocked blockedLookup) (*phoneTarget, response) {
	s.mu.Lock()
	p := s.probed
	s.probed = nil
	if p == nil || p.token != req.Recipient || req.Account != "" && req.Account != p.account || !time.Now().Before(p.expires) {
		s.mu.Unlock()
		return nil, fail("unavailable")
	}
	_, reason := s.checkTarget(p)
	s.mu.Unlock()
	if reason != "" {
		return nil, fail(reason)
	}
	list, err := blocked(ctx, "")
	if err != nil {
		return nil, networkFailure(err)
	}
	if list == nil {
		return nil, fail("unavailable")
	}
	for _, row := range list.Items {
		if row.Active && (row.LID.ToNonAD() == p.lid || row.PN.ToNonAD() == p.pn || row.LID.ToNonAD() == p.pn) {
			return nil, fail("denied")
		}
	}
	// IsOnWhatsApp stores the mapping before returning. If it changed after
	// confirmation, require a fresh lookup rather than redirecting the message.
	if s.client.Store.LIDs == nil {
		return nil, fail("unavailable")
	}
	lid, err := s.client.Store.LIDs.GetLIDForPN(ctx, p.pn)
	if err != nil || lid != p.lid {
		return nil, fail("unavailable")
	}
	s.mu.Lock()
	thread, reason := s.checkTarget(p)
	p.original = thread
	s.mu.Unlock()
	if reason != "" {
		return nil, fail(reason)
	}
	if ctx.Err() != nil || !time.Now().Before(p.expires) {
		return nil, fail("unavailable")
	}
	return p, nil
}

func (s *session) startChat(ctx context.Context, req request, blocked blockedLookup, send messageSender) response {
	p, failure := s.confirmedPhone(ctx, req, blocked)
	if failure != nil {
		return failure
	}
	result, err := send(ctx, p.lid, &waE2E.Message{Conversation: &req.Text})
	stamp := unixTime(result.Timestamp.Unix())
	if err != nil || result.Chat != p.lid || !validID(result.ID) || stamp == 0 || !user(result.Sender) || !s.self(result.Sender) {
		return fail("uncertain")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	thread, reason := s.checkTarget(p)
	if reason != "" {
		return fail("uncertain")
	}
	if thread != nil {
		if old := thread.byID[result.ID]; old != nil && (!old.Mine || old.Text != req.Text) {
			return fail("uncertain")
		}
	}
	a := &s.book
	a.link(p.pn, p.lid)
	if thread == nil {
		a.put(p.pn, p.contact)
		thread = a.ensure(p.lid, stamp)
		if thread == nil {
			return fail("uncertain")
		}
	} else if thread.Title == "" {
		thread.Title = a.name(p.pn)
	}
	thread.confirmSent(&item{message: message{ID: result.ID, Text: req.Text, Time: stamp, Mine: true}, author: result.Sender.ToNonAD(), sent: true})
	return response{"ok": true, "chat": thread.ID, "id": result.ID}
}
