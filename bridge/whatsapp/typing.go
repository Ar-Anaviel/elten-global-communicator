package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Only the selected conversation needs state, and only until pause/expiry.
// Do not subscribe to presence or announce the user as globally available.
type typingState struct {
	active string
	until  map[types.JID]time.Time
}

func (t *typingState) any(now time.Time) bool {
	for id, expiry := range t.until {
		if !now.Before(expiry) {
			delete(t.until, id)
		}
	}
	return len(t.until) > 0
}

func (t *typingState) stop(id, alt types.JID) {
	delete(t.until, id.ToNonAD())
	delete(t.until, alt.ToNonAD())
}

func (s *session) chatPresence(event *events.ChatPresence, now time.Time) {
	src := event.MessageSource
	sender := src.Sender.ToNonAD()
	if src.IsFromMe || !user(sender) || s.self(sender) || !validChat(src.Chat) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	state := &s.book.typing
	if state.active == "" || s.phase != "ready" || s.stopping.Load() {
		return
	}
	thread := s.book.lookup(src.Chat)
	if thread == nil || state.active != thread.ID || s.book.locked[thread.chat] {
		return
	}
	if !thread.Group && sender != thread.chat && s.book.aliases[sender] != thread.chat {
		return
	}
	state.stop(sender, s.book.aliases[sender])
	if event.State != types.ChatPresenceComposing || event.Media != types.ChatPresenceMediaText {
		return
	}
	state.any(now)
	if state.until == nil {
		state.until = make(map[types.JID]time.Time)
	}
	if len(state.until) < 128 {
		state.until[sender] = now.Add(6 * time.Second)
	}
}

type typingSend func(context.Context, types.JID, types.ChatPresence, types.ChatPresenceMedia) error

func (s *session) sendTyping(ctx context.Context, thread *conversation, req request, send typingSend) response {
	s.mu.Lock()
	if s.phase != "ready" || s.stopping.Load() || s.book.chats[req.Chat] != thread ||
		!validChat(thread.chat) || s.book.locked[thread.chat] || s.self(thread.chat) {
		s.mu.Unlock()
		return fail("unavailable")
	}
	if thread.ReadOnly {
		s.mu.Unlock()
		return fail("readonly")
	}
	recipient := thread.chat
	s.mu.Unlock()
	state := types.ChatPresenceComposing
	if req.Value != nil && !*req.Value {
		state = types.ChatPresencePaused
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if err := send(ctx, recipient, state, types.ChatPresenceMediaText); err != nil {
		return networkFailure(err)
	}
	return response{"ok": true}
}
