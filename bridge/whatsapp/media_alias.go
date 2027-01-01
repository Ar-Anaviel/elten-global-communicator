package main

import (
	"context"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// A phone response can use a different address from a cached conversation.
// Consult only the local device store, outside s.mu. Never learn an alias
// from the response itself or use it to merge two conversations.
type mediaAlias struct {
	left, right types.JID
	conflict    bool
}

func (s *session) phoneMediaAlias(ctx context.Context, chat, author types.JID, event *events.Message) mediaAlias {
	if event == nil {
		return mediaAlias{}
	}
	return s.lookupMediaAlias(ctx, chat, author, event.Info.Chat.ToNonAD(), event.Info.Sender.ToNonAD())
}

func (s *session) lookupMediaAlias(ctx context.Context, chat, author, replyChat, replyAuthor types.JID) mediaAlias {
	left, right := chat, replyChat
	if left == right {
		left, right = author, replyAuthor
	}
	if ctx.Err() != nil || s.client.Store.LIDs == nil ||
		!user(left) || !user(right) || left.Server == right.Server || s.self(left) || s.self(right) {
		return mediaAlias{}
	}
	alt, err := s.client.Store.GetAltJID(ctx, left)
	if err != nil || ctx.Err() != nil || !alt.IsEmpty() && alt != right {
		return mediaAlias{conflict: true}
	}
	back, err := s.client.Store.GetAltJID(ctx, right)
	if err != nil || ctx.Err() != nil || !back.IsEmpty() && back != left {
		return mediaAlias{conflict: true}
	}
	if alt == right && back == left {
		return mediaAlias{left: left, right: right}
	}
	// A partial mapping contradicts the reciprocal identity we require.
	return mediaAlias{conflict: !alt.IsEmpty() || !back.IsEmpty()}
}

// Called with s.mu held. Both the chat and the author must match, even
// when the message ID, caption and media metadata are identical.
func (s *session) sameMediaPeer(left, right types.JID, alias mediaAlias) bool {
	if alias.conflict || s.book.locked[left] || s.book.locked[right] {
		return false
	}
	if left == right {
		return true
	}
	if !user(left) || !user(right) || left.Server == right.Server || s.self(left) != s.self(right) {
		return false
	}
	a, b := s.book.aliases[left], s.book.aliases[right]
	if !a.IsEmpty() || !b.IsEmpty() {
		return a == right && b == left
	}
	return s.self(left) || alias.left == left && alias.right == right || alias.left == right && alias.right == left
}

func (s *session) restoreMediaCopy(thread *conversation, old, fresh *item, chat types.JID, alias mediaAlias) {
	chat = chat.ToNonAD()
	if fresh == nil || !user(fresh.author) || fresh.Mine != s.self(fresh.author) ||
		!s.canDownloadMedia(thread, old) || !s.sameMediaPeer(thread.chat, chat, alias) ||
		!s.sameMediaPeer(old.author, fresh.author, alias) {
		return
	}
	if other := s.book.chats[chat.String()]; other != nil && other != thread {
		return
	}
	thread.restoreDownload(old, fresh)
}
