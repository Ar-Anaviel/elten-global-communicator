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
	until  map[types.JID]typingSignal
}

type typingSignal struct {
	expires   time.Time
	recording bool
}

func (t *typingState) current(now time.Time) (typing, recording bool) {
	for id, signal := range t.until {
		if !now.Before(signal.expires) {
			delete(t.until, id)
		} else if signal.recording {
			recording = true
		} else {
			typing = true
		}
	}
	return typing, recording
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
	if event.State != types.ChatPresenceComposing ||
		event.Media != types.ChatPresenceMediaText && event.Media != types.ChatPresenceMediaAudio {
		return
	}
	state.current(now)
	if state.until == nil {
		state.until = make(map[types.JID]typingSignal)
	}
	if len(state.until) < 128 {
		state.until[sender] = typingSignal{now.Add(6 * time.Second), event.Media == types.ChatPresenceMediaAudio}
	}
}

type typingSend func(context.Context, types.JID, types.ChatPresence, types.ChatPresenceMedia) error

func (s *session) sendTyping(ctx context.Context, thread *conversation, req request, send typingSend) response {
	s.mu.Lock()
	if s.phase != "ready" || s.stopping.Load() || s.book.chats[req.Chat] != thread ||
		!validChat(thread.chat) || s.book.locked[thread.chat] || s.selfChat(thread.chat) ||
		req.Op == "recording" && (req.Account == "" || req.Account != s.account || req.Value == nil) {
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
	media := types.ChatPresenceMediaText
	if req.Value != nil && !*req.Value {
		state = types.ChatPresencePaused
	} else if req.Op == "recording" {
		media = types.ChatPresenceMediaAudio
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if err := send(ctx, recipient, state, media); err != nil {
		return networkFailure(err)
	}
	return response{"ok": true}
}
