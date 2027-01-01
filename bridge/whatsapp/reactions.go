package main

import (
	"cmp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const (
	maxReactionPeers   = 1024
	maxQueuedReactions = 128
	maxPageReactions   = 5000
)

type peerReaction struct {
	Emoji, Name string
	Stamp       int64
}

type reactionRow struct {
	Emoji string `json:"emoji"`
	Name  string `json:"name"`
	Mine  bool   `json:"mine"`
}

type reactionEvent struct {
	Chat  string `json:"chat"`
	ID    string `json:"id"`
	Name  string `json:"name"`
	Emoji string `json:"emoji"`
	Mine  bool   `json:"mine"`
}

type reactionRef struct {
	chat, id string
	peer     types.JID
	emoji    string
}

func validReaction(emoji string) bool {
	return len(emoji) <= 128 && utf8.ValidString(emoji) &&
		strings.IndexFunc(emoji, func(r rune) bool { return unicode.IsControl(r) || unicode.In(r, unicode.Bidi_Control) }) < 0
}

func (entry *item) setPeerReaction(id string, next peerReaction) bool {
	old, known := entry.reactions[id]
	if next.Stamp <= old.Stamp || !validReaction(next.Emoji) || !known && len(entry.reactions) >= maxReactionPeers {
		return false
	}
	if entry.reactions == nil {
		entry.reactions = make(map[string]peerReaction)
	}
	entry.reactions[id] = next
	return old.Emoji != next.Emoji
}

func (entry *item) reactionRows() []reactionRow {
	rows := make([]reactionRow, 0, len(entry.reactions)+1)
	for _, peer := range entry.reactions {
		if peer.Emoji != "" {
			rows = append(rows, reactionRow{Emoji: peer.Emoji, Name: peer.Name})
		}
	}
	slices.SortFunc(rows, func(a, b reactionRow) int {
		return cmp.Or(cmp.Compare(a.Name, b.Name), cmp.Compare(a.Emoji, b.Emoji))
	})
	if entry.Reaction != "" {
		rows = append(rows, reactionRow{Emoji: entry.Reaction, Mine: true})
	}
	return rows
}

func (s *session) historyReactions(entry *item, chat types.JID, web *waWeb.WebMessageInfo, resolve func(types.JID)) {
	for _, reaction := range web.GetReactions() {
		key := reaction.GetKey()
		if key == nil || key.FromMe == nil || key.GetFromMe() || !validID(key.GetID()) || reaction.Text == nil ||
			s.stopping.Load() || len(entry.reactions) >= maxReactionPeers {
			continue
		}
		peer := chat
		if chat.Server == types.GroupServer {
			peer = parseAddress(key.GetParticipant())
		}
		if !user(peer) || s.self(peer) {
			continue
		}
		resolve(peer)
		s.mu.Lock()
		remote := parseAddress(key.GetRemoteJID())
		if key.GetRemoteJID() == "" || remote == chat || s.book.aliases[chat] == remote && user(remote) {
			sender := s.book.recipient(peer)
			entry.setPeerReaction(sender.String(), peerReaction{reaction.GetText(), cleanName(s.book.name(sender)), reaction.GetSenderTimestampMS()})
		}
		s.mu.Unlock()
	}
}

func (s *session) incomingReaction(event *events.Message) {
	info := event.Info
	peer := info.Sender.ToNonAD()
	if !user(peer) || info.IsFromMe != s.self(peer) || protectedEvent(event) {
		return
	}
	reaction := event.Message.GetReactionMessage()
	if reaction == nil {
		var err error
		reaction, err = s.client.DecryptReaction(s.ctx, event)
		if err != nil {
			return
		}
	}
	key := reaction.GetKey()
	if key == nil || key.FromMe == nil || reaction.Text == nil || !validID(key.GetID()) {
		return
	}
	if !info.IsFromMe {
		p, alt := s.localProfile(peer, info.SenderAlt)
		p.push = firstLabel(cleanName(info.PushName), p.push)
		s.rememberContact(peer, alt, p)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	a := &s.book
	thread := a.lookup(info.Chat)
	if thread == nil || thread.disappearing || thread.archived {
		return
	}
	remote := parseAddress(key.GetRemoteJID())
	if key.GetRemoteJID() != "" && a.lookup(remote) != thread &&
		(thread.Group || info.IsFromMe || !user(remote) || !s.self(remote)) {
		return
	}
	entry := thread.byID[key.GetID()]
	if entry == nil || entry.Deleted {
		return
	}
	if thread.Group {
		author := parseAddress(key.GetParticipant())
		if key.GetFromMe() {
			author = peer
		}
		if !user(author) || a.recipient(author) != a.recipient(entry.author) && !(entry.Mine && s.self(author)) {
			return
		}
	}
	stamp := reaction.GetSenderTimestampMS()
	if stamp == 0 {
		stamp = info.Timestamp.UnixMilli()
	}
	if info.IsFromMe {
		if entry.Mine == key.GetFromMe() {
			thread.applyReaction(entry, reaction.GetText(), stamp)
		}
		return
	}
	sender := a.recipient(peer)
	if !thread.Group && sender != a.recipient(thread.chat) {
		return
	}
	r := peerReaction{reaction.GetText(), cleanName(a.name(sender)), stamp}
	if !entry.setPeerReaction(sender.String(), r) {
		return
	}
	thread.Revision++
	a.reactionQueue = slices.DeleteFunc(a.reactionQueue, func(ref reactionRef) bool {
		return ref.chat == thread.ID && ref.id == entry.ID && a.recipient(ref.peer) == sender
	})
	if r.Emoji == "" || event.SourceWebMsg != nil {
		return
	}
	if len(a.reactionQueue) >= maxQueuedReactions {
		a.reactionQueue = slices.Delete(a.reactionQueue, 0, 1)
	}
	a.reactionQueue = append(a.reactionQueue, reactionRef{thread.ID, entry.ID, sender, r.Emoji})
}

func (a *archive) drainReactions() []reactionEvent {
	out := make([]reactionEvent, 0, len(a.reactionQueue))
	for _, ref := range a.reactionQueue {
		thread := a.chats[ref.chat]
		if thread == nil || thread.archived || thread.disappearing {
			continue
		}
		entry := thread.byID[ref.id]
		if entry == nil {
			continue
		}
		r := entry.reactions[a.recipient(ref.peer).String()]
		if r.Emoji == "" || r.Emoji != ref.emoji {
			continue
		}
		out = append(out, reactionEvent{Chat: ref.chat, ID: ref.id, Name: r.Name, Emoji: r.Emoji, Mine: entry.Mine})
	}
	a.reactionQueue = nil
	return out
}
