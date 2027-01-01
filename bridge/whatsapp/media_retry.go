package main

import (
	"context"
	"errors"
	"path/filepath"
	"runtime"
	"strconv"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waMmsRetry"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const (
	mediaPhoneTimeout = 15 * time.Second
	videoCopyTimeout  = 45 * time.Second
	videoRetryTimeout = 2 * time.Minute
)

func (m *mediaInfo) isVideo() bool {
	return m != nil && (m.Kind == "video" || m.Kind == "animation")
}

type mediaTrace struct {
	mediaDurations
	Origin    string `json:"origin"`
	Recovery  string `json:"recovery,omitempty"`
	HTTP      int    `json:"http,omitempty"`
	WaitMS    int64  `json:"wait_ms"`
	ElapsedMS int64  `json:"elapsed_ms"`
	Source    string `json:"source,omitempty"`
	ErrorType string `json:"error_type,omitempty"`
}

func (t *mediaTrace) failure(reason string) response {
	if t.ErrorType == "" {
		t.ErrorType = reason
	}
	if _, file, line, ok := runtime.Caller(1); ok {
		switch base := filepath.Base(file); base {
		case "voice.go", "media_retry.go", "media_restore.go", "document.go", "transfer.go", "forward.go", "album.go":
			t.Source = base + ":" + strconv.Itoa(line)
		}
	}
	return fail(reason)
}

type pendingMediaRetry struct {
	ctx   context.Context
	info  types.MessageInfo
	reply chan *events.MediaRetry
}

func (s *session) receiveMediaRetry(event *events.MediaRetry) {
	s.mu.Lock()
	defer s.mu.Unlock()
	pending := s.mediaRetry
	if pending == nil || pending.ctx.Err() != nil || event == nil || event.MessageID != pending.info.ID || event.FromMe != pending.info.IsFromMe {
		return
	}
	info := &pending.info
	chat, sender := event.ChatID.ToNonAD(), event.SenderID.ToNonAD()
	checkSender := info.IsGroup || !event.SenderID.IsEmpty()
	var alias mediaAlias
	if chat != info.Chat || checkSender && sender != info.Sender {
		owner := s.client.Store.GetJID()
		thread := s.book.chats[info.Chat.String()]
		if thread == nil || info.IsGroup && (chat != info.Chat || sender.IsEmpty()) {
			return
		}
		entry := thread.byID[info.ID]
		s.mu.Unlock()
		alias = s.lookupMediaAlias(pending.ctx, info.Chat, info.Sender, chat, sender)
		s.mu.Lock()
		// A late lookup must never satisfy a different attempt, even for the same ID.
		if s.mediaRetry != pending || pending.ctx.Err() != nil || s.phase != "ready" || s.stopping.Load() ||
			s.client.Store.GetJID() != owner || s.book.chats[info.Chat.String()] != thread ||
			thread.byID[info.ID] != entry || !s.canDownloadMedia(thread, entry) {
			return
		}
	}
	if !s.sameMediaPeer(info.Chat, chat, alias) ||
		(chat != info.Chat && s.book.chats[chat.String()] != nil) ||
		checkSender && !s.sameMediaPeer(info.Sender, sender, alias) {
		return
	}
	select {
	case pending.reply <- event:
	default:
	}
}

// Called with s.mu held. Install the receiver before sending: the phone can
// answer while SendMediaRetryReceipt is still returning.
func (s *session) retryMedia(ctx context.Context, thread *conversation, entry *item, trace *mediaTrace) (*mediaDownload, response) {
	if s.mediaRetry != nil {
		return nil, trace.failure("busy")
	}
	file, meta := entry.download, entry.Media
	timeout := mediaPhoneTimeout - time.Duration(trace.WaitMS)*time.Millisecond
	// Re-uploading a video can take much longer than locating the original
	// message. A slow copy must not consume the upload window.
	if meta.isVideo() {
		timeout = videoRetryTimeout
	}
	wait, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	pending := &pendingMediaRetry{
		ctx: wait,
		info: types.MessageInfo{
			MessageSource: types.MessageSource{
				Chat: thread.chat, Sender: entry.author, IsFromMe: entry.Mine, IsGroup: thread.chat.Server == types.GroupServer,
			},
			ID: entry.ID, Timestamp: time.Unix(entry.Time, 0),
		},
		reply: make(chan *events.MediaRetry, 1),
	}
	s.mediaRetry = pending
	start := time.Now()
	s.mu.Unlock()
	defer func() {
		trace.WaitMS += time.Since(start).Milliseconds()
		s.mu.Lock()
		s.mediaRetry = nil
	}()
	if trace.Recovery == "copy" {
		trace.Recovery = "copy_retry"
	} else {
		trace.Recovery = "retry"
	}
	if wait.Err() != nil {
		trace.ErrorType = "retry_timeout"
		return nil, trace.failure("media_phone")
	}
	if err := s.retryFile(wait, &pending.info, file.key); err != nil {
		if wait.Err() != nil {
			trace.ErrorType = "retry_timeout"
			return nil, trace.failure("media_phone")
		}
		trace.ErrorType = "retry_send"
		return nil, trace.failure("media_request")
	}
	select {
	case event := <-pending.reply:
		if wait.Err() == nil {
			return retryDownload(event, file, meta, trace)
		}
	case <-wait.Done():
	}
	trace.ErrorType = "retry_timeout"
	return nil, trace.failure("media_phone")
}

func retryDownload(event *events.MediaRetry, file *mediaDownload, meta *mediaInfo, trace *mediaTrace) (*mediaDownload, response) {
	if event.Error != nil && (event.Ciphertext != nil || event.IV != nil) ||
		event.Error == nil && (len(event.IV) != 12 || len(event.Ciphertext) < 16 || len(event.Ciphertext) > 4096) {
		trace.ErrorType = "retry_invalid"
		return nil, trace.failure("media_mismatch")
	}
	notice, err := whatsmeow.DecryptMediaRetryNotification(event, file.key)
	if errors.Is(err, whatsmeow.ErrMediaNotAvailableOnPhone) {
		trace.ErrorType = "retry_unavailable"
		return nil, trace.failure("media_missing")
	}
	if errors.Is(err, whatsmeow.ErrUnknownMediaRetryError) {
		trace.ErrorType = "retry_rejected"
		return nil, trace.failure("media_response")
	}
	if err != nil || notice.GetStanzaID() != "" && notice.GetStanzaID() != event.MessageID {
		trace.ErrorType = "retry_invalid"
		return nil, trace.failure("media_mismatch")
	}
	switch notice.GetResult() {
	case waMmsRetry.MediaRetryNotification_SUCCESS:
		next := verifiedDownload(meta, notice.GetDirectPath(), file.mime, file.key, file.digest, file.encrypted)
		if next == nil {
			trace.ErrorType = "retry_path"
			return nil, trace.failure("media_mismatch")
		}
		return next, nil
	case waMmsRetry.MediaRetryNotification_NOT_FOUND:
		trace.ErrorType = "retry_not_found"
		return nil, trace.failure("media_missing")
	default:
		trace.ErrorType = "retry_rejected"
		return nil, trace.failure("media_response")
	}
}
