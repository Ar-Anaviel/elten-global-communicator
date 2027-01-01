package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
)

// Historical values have no action timestamp. Never let a delayed page
// replace a live change or a confirmed local write.
type pinState struct {
	pinValue    *bool
	pinTime     time.Time
	archived    bool
	archiveTime time.Time
}

func (p *pinState) visible() *bool {
	if p.archived {
		return nil
	}
	return p.pinValue
}

func (p *pinState) pin(value bool, stamp time.Time) {
	if stamp.IsZero() {
		stamp = time.Now().Truncate(time.Millisecond)
	}
	if !stamp.Before(p.pinTime) {
		p.pinValue, p.pinTime = new(value), stamp
	}
}

func (p *pinState) setArchived(value bool, stamp time.Time) {
	if stamp.IsZero() {
		stamp = time.Now().Truncate(time.Millisecond)
	}
	if !stamp.Before(p.archiveTime) {
		p.archived, p.archiveTime = value, stamp
		if value && !stamp.Before(p.pinTime) {
			p.pinValue = nil
			p.pinTime = stamp
		}
	}
}

// App state can precede chat history. Keep pending metadata separate so
// that a sync event alone cannot create a chat or displace a visible one.
func (a *archive) pinFor(jid types.JID) *pinState {
	j := jid.ToNonAD()
	if !validChat(j) || a.locked[j] {
		return nil
	}
	if t := a.lookup(j); t != nil {
		return &t.pinState
	}
	if p := a.pendingPins[j]; p != nil {
		return p
	}
	if len(a.pendingPins) >= maxChats {
		return nil
	}
	if a.pendingPins == nil {
		a.pendingPins = make(map[types.JID]*pinState)
	}
	p := &pinState{}
	a.pendingPins[j] = p
	return p
}

func (a *archive) attachPins(t *conversation) {
	for _, addr := range []types.JID{t.chat, a.aliases[t.chat]} {
		p := a.pendingPins[addr]
		if p == nil {
			continue
		}
		delete(a.pendingPins, addr)
		if p.pinValue != nil && !p.pinTime.Before(t.pinTime) {
			t.pinValue, t.pinTime = p.pinValue, p.pinTime
		}
		if !p.archiveTime.IsZero() {
			t.setArchived(p.archived, p.archiveTime)
		} else if p.archived && t.archiveTime.IsZero() {
			t.archived = true
		}
	}
}

// During a full sync whatsmeow populates its local settings store without
// emitting each Pin. A default false in that table may just mean a mute.
func (s *session) refreshPins() {
	settings := s.client.Store.ChatSettings
	if settings == nil {
		return
	}
	s.mu.Lock()
	targets := make(map[types.JID]*conversation)
	for _, t := range s.book.chats {
		targets[t.chat] = t
		if alt := s.book.aliases[t.chat]; user(alt) {
			targets[alt] = t
		}
	}
	s.mu.Unlock()
	for j, t := range targets {
		if s.stopping.Load() || s.ctx.Err() != nil {
			return
		}
		row, err := settings.GetChatSettings(s.ctx, j)
		if err != nil || !row.Found || !(row.Pinned || row.Archived) {
			continue
		}
		s.mu.Lock()
		if s.book.lookup(j) == t {
			if t.pinTime.IsZero() && row.Pinned {
				t.pinValue = new(true)
			}
			if t.archiveTime.IsZero() && row.Archived {
				t.archived = true
			}
		}
		s.mu.Unlock()
	}
}

type sendPatch func(context.Context, appstate.PatchInfo) error

func (s *session) changePin(ctx context.Context, t *conversation, req request, send sendPatch) response {
	s.mu.Lock()
	same := func() bool {
		return s.phase == "ready" && !s.stopping.Load() && s.book.chats[req.Chat] == t &&
			validChat(t.chat) && req.Chat == t.chat.String() && !s.book.locked[t.chat] && !t.archived
	}
	old := t.visible()
	if !same() || old == nil || req.Value == nil || *old == *req.Value {
		s.mu.Unlock()
		return fail("unavailable")
	}
	desired := *req.Value
	patch := appstate.BuildPin(t.chat, desired)
	patch.Timestamp = time.Now().Truncate(time.Millisecond)
	if t.pinTime.After(patch.Timestamp.Add(time.Second)) {
		s.mu.Unlock()
		return fail("unavailable")
	}
	if !patch.Timestamp.After(t.pinTime) {
		patch.Timestamp = t.pinTime.Truncate(time.Millisecond).Add(time.Millisecond)
	}
	s.mu.Unlock()
	err := send(ctx, patch)
	s.mu.Lock()
	defer s.mu.Unlock()
	if !same() {
		return fail("uncertain")
	}
	if err != nil {
		failure := networkFailure(err)
		// The library may fail re-fetching state after a successful server write.
		if failure["error"] == "timeout" || failure["error"] == "service" || failure["error"] == "offline" {
			if t.pinValue == old {
				t.pinValue = nil
				t.pinTime = patch.Timestamp
			}
			return fail("uncertain")
		}
		return failure
	}
	if t.pinValue != old {
		if t.pinValue == nil || *t.pinValue != desired {
			return fail("uncertain")
		}
	} else {
		t.pin(desired, patch.Timestamp)
		if *t.pinValue != desired {
			return fail("uncertain")
		}
	}
	return response{"ok": true}
}
