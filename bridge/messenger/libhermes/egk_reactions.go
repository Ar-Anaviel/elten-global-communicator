// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"slices"
	"sync"
	"time"
)

type pendingReaction struct {
	thread, message, actor, emoji string
}

type reactionFeed struct {
	sync.Mutex
	since   int64
	pending []pendingReaction
}

// Both Messenger sockets can deliver the same update. Only keep the final
// change per person and message between two snapshots, without persisting
// notifications or copies of message text.
func (c *Core) recordReaction(thread, message, actor, emoji string, ts int64) {
	if message == "" || actor == "" || actor == "0" || len(emoji) > 128 {
		return
	}
	f := &c.reactions
	f.Lock()
	defer f.Unlock()
	m := c.store.GetMessage(message)
	if m != nil && (m.ThreadID != thread || m.IsUnsent || m.IsSystem) {
		return
	}
	if ts <= 0 {
		// LSDeleteReaction carries no timestamp.
		ts = time.Now().UnixMilli()
	}
	previous := c.store.Reaction(message, actor)
	c.store.SetReaction(message, actor, emoji, ts)
	if actor == c.selfID() || f.since == 0 || ts < f.since ||
		emojiPresentation(previous) == emojiPresentation(emoji) || c.store.Reaction(message, actor) != emoji {
		return
	}
	f.pending = slices.DeleteFunc(f.pending, func(r pendingReaction) bool {
		return r.message == message && r.actor == actor
	})
	if emoji == "" {
		return
	}
	if len(f.pending) >= 128 {
		f.pending = slices.Delete(f.pending, 0, 1)
	}
	f.pending = append(f.pending, pendingReaction{thread, message, actor, emojiPresentation(emoji)})
}

// Resolve visibility at delivery. The original message stays in the chat.
func (c *Core) DrainReactions() []Fields {
	f := &c.reactions
	f.Lock()
	defer f.Unlock()
	if f.since == 0 {
		f.since = time.Now().Unix() * 1000
	}
	out := make([]Fields, 0, len(f.pending))
	self := c.selfID()
	for _, r := range f.pending {
		m := c.store.GetMessage(r.message)
		if self == "" || r.actor == self || m == nil || m.ThreadID != r.thread || m.IsUnsent || m.IsSystem ||
			!c.Visible(r.thread) || emojiPresentation(c.store.Reaction(r.message, r.actor)) != r.emoji {
			continue
		}
		out = append(out, Fields{"chat": r.thread, "id": r.message, "mine": m.SenderID == self,
			"name": c.reactionName(r.thread, r.actor), "emoji": r.emoji})
	}
	f.pending = nil
	return out
}

func (c *Core) reactionName(thread, actor string) string {
	if name := personLabel(c.store.ContactName(actor)); name != "" {
		return name
	}
	var nickname string
	_ = c.store.db.QueryRow("SELECT nickname FROM participants WHERE thread_id=? AND user_id=?", thread, actor).Scan(&nickname)
	return personLabel(nickname)
}
