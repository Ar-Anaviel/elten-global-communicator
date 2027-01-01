package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func (s *session) ringingDesktop(id, account string) bool {
	s.calls.mu.Lock()
	defer s.calls.mu.Unlock()
	for _, offer := range s.calls.offers {
		if offer.id == id && !offer.done && !offer.rejecting && time.Since(offer.start) < ringLifetime {
			s.mu.Lock()
			defer s.mu.Unlock()
			return !s.stopping.Load() && s.phase == "ready" && s.account == account
		}
	}
	return false
}

type desktopContact struct {
	thread  *conversation
	pn, lid types.JID
}

// Called with s.mu held. Only expose eligibility, never the resolved number,
// in the snapshot. No network request is made just to populate the menu.
func (s *session) desktopTarget(account, chat string) desktopContact {
	thread := s.book.chats[chat]
	if s.phase != "ready" || s.account != account || s.stopping.Load() ||
		s.client == nil || s.client.Store == nil || thread == nil || thread.ID != chat ||
		!user(thread.chat) || thread.archived || thread.ReadOnly || thread.privateHistory ||
		thread.sharingLimited || thread.disappearing || s.book.locked[thread.chat] {
		return desktopContact{}
	}
	pn := s.book.recipient(thread.chat)
	lid := s.book.aliases[pn]
	if pn.Server != types.DefaultUserServer || !internationalNumber.MatchString(pn.User) ||
		lid.Server != types.HiddenUserServer || !user(lid) || s.book.aliases[lid] != pn ||
		(thread.chat != lid && thread.chat != pn) || s.self(pn) || s.self(lid) ||
		s.book.locked[pn] || s.book.locked[lid] {
		return desktopContact{}
	}
	return desktopContact{thread: thread, pn: pn, lid: lid}
}

// Only an explicit user command may activate the official app. The incoming
// route carries no contact data. Neither route answers, dials or sends text.
func (s *session) callDesktop(ctx context.Context, req request, lookup phoneLookup, open func(string) error) response {
	phone := ""
	if req.ID != "" {
		if !s.ringingDesktop(req.ID, req.Account) {
			return fail("unavailable")
		}
	} else {
		// IsOnWhatsApp can update the client's identity mappings. Capture
		// the historical owner before looking up the current one.
		s.mu.Lock()
		expected := s.desktopTarget(req.Account, req.Chat)
		s.mu.Unlock()
		if expected.thread == nil {
			return fail("unavailable")
		}
		target, failure := verifiedPhone(ctx, req.Account, expected.pn.User, lookup)
		if failure != nil {
			return failure
		}
		if target.lid != expected.lid || target.pn != expected.pn {
			return fail("unavailable")
		}
		target.original = expected.thread
		s.mu.Lock()
		current, reason := s.checkTarget(target)
		latest := s.desktopTarget(req.Account, req.Chat)
		s.mu.Unlock()
		if reason != "" || current != expected.thread || latest != expected {
			return fail("unavailable")
		}
		phone = expected.pn.User
	}
	if ctx.Err() != nil || s.stopping.Load() {
		return fail("offline")
	}
	if open(phone) != nil {
		return fail("unsupported")
	}
	return response{"ok": true, "opened": true}
}
