package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

// Called with s.mu held, both before requesting history and on receipt.
func (s *session) allowPhoneHistory(thread *conversation) bool {
	return thread != nil && s.book.chats[thread.ID] == thread && !thread.archived &&
		!thread.disappearing && !thread.privateHistory && !s.book.locked[thread.chat] &&
		!s.book.locked[s.book.aliases[thread.chat]]
}

// Called with s.mu held. Both the inbox and the request must use a real
// boundary from this chat, never a message key supplied by the caller.
func (s *session) olderAnchor(thread *conversation) (types.MessageInfo, bool) {
	if s.phase != "ready" || s.stopping.Load() || !s.allowPhoneHistory(thread) {
		return types.MessageInfo{}, false
	}
	var anchor types.MessageInfo
	if len(thread.messages) > 0 {
		oldest := thread.messages[0]
		anchor.ID = oldest.ID
		anchor.IsFromMe = oldest.Mine
		anchor.Chat = thread.chat
		anchor.Timestamp = time.Unix(oldest.Time, 0)
	} else if thread.oldest != nil {
		anchor = *thread.oldest
	}
	return anchor, validID(anchor.ID) && validChat(anchor.Chat) && s.book.lookup(anchor.Chat) == thread && unixTime(anchor.Timestamp.Unix()) != 0
}

// A peer request goes to our own primary device only.
func (s *session) requestOlder(ctx context.Context, thread *conversation, send func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error)) response {
	if ctx.Err() != nil {
		return fail("timeout")
	}
	s.mu.Lock()
	anchor, ok := s.olderAnchor(thread)
	if !ok {
		s.mu.Unlock()
		return fail("unavailable")
	}
	if time.Now().Before(thread.nextOlder) {
		s.mu.Unlock()
		return fail("busy")
	}
	thread.nextOlder = time.Now().Add(20 * time.Second)
	s.mu.Unlock()
	if _, err := send(ctx, s.client.BuildHistorySyncRequest(&anchor, 50)); err != nil {
		result := networkFailure(err)
		if result["error"] == "offline" && s.status() == "ready" {
			return fail("service")
		}
		return result
	}
	return response{"ok": true}
}
