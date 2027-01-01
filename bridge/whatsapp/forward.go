package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"math"
	"strings"

	"egc.local/sessionvault/messagetext"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Keep only the forwarding policy, never the original quoted message,
// author, link preview, mentioned contacts or sender-provided URLs.
type forwardingState struct {
	Score      uint32 `json:",omitempty"`
	Restricted bool   `json:",omitempty"`
}

func (f *forwardingState) merge(other forwardingState) {
	f.Score = max(f.Score, other.Score)
	f.Restricted = f.Restricted || other.Restricted
}

func sharingRestricted(m *waE2E.Message) bool {
	c := m.GetMessageContextInfo()
	return m.GetLimitSharingMessage() != nil || m.GetAcp2SettingMessage() != nil ||
		c.GetLimitSharing().GetSharingLimited() || c.GetLimitSharingV2().GetSharingLimited() ||
		c.GetAcp2Setting().GetEnabled()
}

func sourceForwarding(event *events.Message, c *waE2E.ContextInfo) forwardingState {
	state := forwardingState{Score: c.GetForwardingScore(), Restricted: len(c.GetEphemeralSharedSecret()) != 0}
	if c.GetIsForwarded() && state.Score == 0 {
		state.Score = 1
	}
	for _, m := range []*waE2E.Message{event.Message, event.RawMessage, event.SourceWebMsg.GetMessage()} {
		if sharingRestricted(m) || sharingRestricted(m.GetDeviceSentMessage().GetMessage()) {
			state.Restricted = true
		}
	}
	return state
}

func forwardText(text string) bool {
	// Match the UI's filtering. Never forward a different, hidden value.
	return messagetext.Fits(text, messagetext.WhatsApp) &&
		strings.IndexFunc(text, func(r rune) bool {
			return r < ' ' && r != '\t' && r != '\n' && r != '\r' || r == 127 ||
				r >= 0x202a && r <= 0x202e || r >= 0x2066 && r <= 0x2069
		}) < 0
}

func (r request) validForward() bool {
	if r.Op != "forward" || r != (request{Op: r.Op, Chat: r.Chat, ID: r.ID, Target: r.Target, Text: r.Text, ForwardToken: r.ForwardToken, Transfer: r.Transfer}) ||
		!validID(r.Chat) || !validID(r.Target) || !validID(r.ID) || r.Chat == r.Target || !forwardText(r.Text) {
		return false
	}
	if r.ForwardToken == "" {
		return r.Transfer == "" && strings.TrimSpace(r.Text) != ""
	}
	return len(r.ForwardToken) == 32 && strings.IndexFunc(r.ForwardToken, func(c rune) bool {
		return !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f')
	}) < 0
}

// The token lives only as long as this in-memory attachment. Receipts,
// reactions and history pagination do not invalidate an active selection.
func (e *item) mediaToken() string {
	if e.forwardToken == "" {
		var random [16]byte
		rand.Read(random[:])
		e.forwardToken = hex.EncodeToString(random[:])
	}
	return e.forwardToken
}

func (s *session) forwardChat(t *conversation, id string) bool {
	return t != nil && t.ID == id && t.chat.String() == id && validChat(t.chat) && s.book.chats[id] == t &&
		!s.book.locked[t.chat] && !s.book.locked[s.book.aliases[t.chat]] && !t.archived && !t.disappearing
}

func (s *session) canForward(t *conversation, e *item) bool {
	if !s.forwardChat(t, t.ID) || t.sharingLimited || t.privateHistory || !s.targetOK(t, e) ||
		e.forward.Restricted || e.forward.Score == math.MaxUint32 || !forwardText(e.Text) {
		return false
	}
	if !e.Attachment {
		return e.Media == nil && strings.TrimSpace(e.Text) != ""
	}
	if !s.canDownloadMedia(t, e) {
		return false
	}
	switch e.Media.Kind {
	case "photo", "video", "animation", "document":
		return true
	case "voice", "audio":
		return e.Text == ""
	}
	return false
}

// Revalidate the same selection and recipient after each asynchronous step.
// Only the final SendMessage can deliver a message, so failures from then on
// must never prompt an automatic retry.
func (s *session) forwardMessage(ctx context.Context, source *conversation, req request, download fetchMedia, upload uploadMedia, send messageSender) (result response) {
	if !req.validForward() {
		return fail("format")
	}
	var timer *mediaTimer
	trace := mediaTrace{Origin: "live"}
	if req.ForwardToken != "" {
		ctx, timer = startMediaTimer(ctx, &trace)
		defer timer.finish(&result)
	}
	s.mu.Lock()
	e, dest := source.byID[req.ID], s.book.chats[req.Target]
	if e == nil || e.displayText() != req.Text {
		s.mu.Unlock()
		return fail("unavailable")
	}
	// Never forward names from the local address book.
	req.Text = e.Text
	self := s.client.Store.GetJID().ToNonAD()
	check := func() string {
		if ctx.Err() != nil || s.phase != "ready" || s.stopping.Load() || self != s.client.Store.GetJID().ToNonAD() ||
			!s.forwardChat(source, req.Chat) || !s.forwardChat(dest, req.Target) ||
			s.book.recipient(source.chat) == s.book.recipient(dest.chat) ||
			e == nil || e.ID != req.ID || source.byID[req.ID] != e || e.Text != req.Text ||
			e.Attachment != (req.ForwardToken != "") || e.forwardToken != req.ForwardToken {
			return "unavailable"
		}
		if dest.ReadOnly {
			return "readonly"
		}
		// Group permissions for frequently forwarded messages may differ.
		if !s.canForward(source, e) || dest.chat.Server == types.GroupServer && e.forward.Score >= 5 {
			return "denied"
		}
		return ""
	}
	if reason := check(); reason != "" {
		s.mu.Unlock()
		return fail(reason)
	}
	if e.cachedMedia {
		trace.Origin = "stored"
	}
	if e.Attachment && e.download == nil {
		if s.mediaReplies != nil {
			s.mu.Unlock()
			return fail("busy")
		}
		trace.Origin, trace.Recovery = "metadata", "copy"
		timer.enter(mediaIdle)
		reason := s.requestMedia(ctx, source, e)
		timer.enter(mediaPrepare)
		trace.WaitMS = timer.total[mediaIdle].Milliseconds()
		if reason := check(); reason != "" {
			s.mu.Unlock()
			return fail(reason)
		}
		if e.download == nil {
			s.mu.Unlock()
			return fail(reason)
		}
	}
	file, meta, score, stamp := e.download, e.Media, e.forward.Score, e.editMS
	current := func() string {
		if file != e.download || meta != e.Media || score != e.forward.Score || stamp != e.editMS {
			return "unavailable"
		}
		return check()
	}
	verify := func() string { s.mu.Lock(); defer s.mu.Unlock(); return current() }
	s.mu.Unlock()

	c := &waE2E.ContextInfo{IsForwarded: new(true), ForwardingScore: new(score + 1)}
	out := &waE2E.Message{}
	if meta == nil {
		out.ExtendedTextMessage = &waE2E.ExtendedTextMessage{Text: &req.Text, ContextInfo: c}
	} else {
		var result whatsmeow.UploadResponse
		var failure response
		if meta.Bytes > maxInlineBytes {
			result, failure = forwardFile(ctx, file, meta, verify, s.client.DownloadToFile, s.client.UploadReader)
		} else {
			data, problem, status := checkedDownload(ctx, file, meta, download)
			trace.HTTP = status
			if problem != nil {
				return problem
			}
			if reason := verify(); reason != "" {
				clear(data)
				return fail(reason)
			}
			result, failure = checkedUpload(ctx, data, file.kind, upload)
		}
		if failure != nil {
			return failure
		}
		if !bytes.Equal(result.FileSHA256, file.digest) || bytes.Equal(result.MediaKey, file.key) || bytes.Equal(result.FileEncSHA256, file.encrypted) {
			return fail("media_response")
		}
		out = mediaEnvelope(result, meta, file.mime, req.Text, c)
		if reason := verify(); reason != "" {
			return fail(reason)
		}
	}
	timer.enter(mediaSend)
	ack, err := send(ctx, dest.chat, out)
	timer.acknowledged(ack, err)
	if err != nil || ack.ID == req.ID || !s.validMessageAck(ctx, dest.chat, ack) {
		return fail("uncertain")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if current() != "" {
		return fail("uncertain")
	}
	sent := &item{message: message{ID: ack.ID, Mine: true, Time: ack.Timestamp.Unix(), Text: req.Text, Attachment: meta != nil},
		sent: true, author: ack.Sender.ToNonAD(), forward: forwardingState{Score: score + 1}}
	if meta != nil {
		sent.Media = new(*meta)
		sent.download = downloadMetadata(out, sent.Media)
	}
	if old := dest.byID[ack.ID]; old != nil && (!old.Mine || old.Text != req.Text || old.Attachment != sent.Attachment ||
		old.forward.Score != sent.forward.Score || meta != nil && (old.Media == nil || *old.Media != *meta)) {
		return fail("uncertain")
	}
	dest.confirmSent(sent)
	return response{"ok": true, "id": ack.ID}
}
