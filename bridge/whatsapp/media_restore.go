package main

import (
	"bytes"
	"context"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Older rows may only have display metadata. Also allow one lookup after
// the server reports an expired download path from the encrypted history.
func (e *item) canRequestMedia() bool {
	if !e.cachedMedia || e.Media == nil || e.Media.wireSize() == 0 {
		return false
	}
	switch e.Media.Kind {
	case "document":
		return documentMIME(e.Media.Name) != ""
	case "voice", "audio", "video", "animation", "sticker", "photo":
		return true
	}
	return false
}

func (t *conversation) restoreDownload(old, fresh *item) bool {
	if !old.canRequestMedia() || t.archived || t.disappearing ||
		fresh == nil || fresh.download == nil || fresh.Media == nil || *old.Media != *fresh.Media ||
		old.ID != fresh.ID || old.Time != fresh.Time || old.Mine != fresh.Mine ||
		old.Edited || fresh.Edited || old.Text != fresh.Text {
		return false
	}
	previous := old.download
	if previous != nil && !bytes.Equal(previous.digest, fresh.download.digest) {
		return false
	}
	size := old.contentSize()
	old.forward.merge(fresh.forward)
	old.download = fresh.download
	extra := old.contentSize() - size
	if t.size+extra > maxThreadBytes {
		old.download = previous
		return false
	}
	t.size += extra
	return true
}

// SendPeerMessage always addresses the account's own primary device.
func (s *session) waitForMedia(wait context.Context, msg *waE2E.Message, replies <-chan *events.Message) (*events.Message, string) {
	if wait.Err() != nil {
		return nil, "media_phone"
	}
	ack, err := s.sendPeer(wait, msg)
	if wait.Err() != nil {
		return nil, "media_phone"
	}
	if err != nil || !validID(ack.ID) {
		return nil, "media_request"
	}
	for {
		select {
		case <-wait.Done():
			return nil, "media_phone"
		case event := <-replies:
			if event.UnavailableRequestID == ack.ID && wait.Err() == nil {
				return event, ""
			}
		}
	}
}

// Called with s.mu held, after the caller has reserved the single peer
// operation. A phone copy may arrive before the server acknowledgement.
func (s *session) phoneCopy(ctx context.Context, chat, author types.JID, id string, timeout time.Duration) (*events.Message, mediaAlias, string) {
	msg := s.client.BuildUnavailableMessageRequest(chat, author, id)
	replies := make(chan *events.Message, 4)
	s.mediaReplies = replies
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		s.mediaReplies = nil
	}()
	wait, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	event, reason := s.waitForMedia(wait, msg, replies)
	alias := s.phoneMediaAlias(wait, chat, author, event)
	return event, alias, reason
}

func (s *session) requestMedia(ctx context.Context, thread *conversation, entry *item) string {
	owner := s.client.Store.GetJID()
	timeout := mediaPhoneTimeout
	if entry.Media.isVideo() {
		timeout = videoCopyTimeout
	}
	event, alias, reason := s.phoneCopy(ctx, thread.chat, entry.author, entry.ID, timeout)
	if event == nil {
		return reason
	}
	if ctx.Err() != nil || s.phase != "ready" || s.stopping.Load() ||
		owner != s.client.Store.GetJID() || s.book.chats[thread.ID] != thread || thread.byID[entry.ID] != entry {
		return "unavailable"
	}
	before := entry.download
	s.restoreMediaCopy(thread, entry, decode(event), event.Info.Chat, alias)
	if entry.download == before {
		return "media_mismatch"
	}
	return ""
}
