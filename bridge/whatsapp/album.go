package main

import (
	"context"
	"errors"

	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func (r request) validAlbum() bool {
	if r.Op != "album" || r.Items == nil || len(*r.Items) > 100 || !validID(r.Chat) ||
		r != (request{Op: r.Op, Chat: r.Chat, Items: r.Items, Text: r.Text}) || !messagetext.ValidCaption(r.Text, messagetext.WhatsAppCaption) || !transfer.ValidAlbum(*r.Items) {
		return false
	}
	for _, item := range *r.Items {
		if documentMIME(item.Name) != transfer.NativeMIME(item.MediaKind, item.Name) {
			return false
		}
	}
	return true
}

func (s *session) albumAck(ctx context.Context, thread *conversation, sender types.JID, ack whatsmeow.SendResponse) bool {
	if !s.validOwnAck(ack) {
		return false
	}
	if ack.Chat == thread.chat {
		return true
	}
	if thread.chat.Server != types.DefaultUserServer || ack.Chat.Server != types.HiddenUserServer {
		return false
	}
	alias := s.lookupMediaAlias(ctx, thread.chat, sender, ack.Chat, ack.Sender.ToNonAD())
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.sameMediaPeer(thread.chat, ack.Chat, alias)
}

func albumHeader(items transfer.Album) *waE2E.Message {
	var images, videos uint32
	for _, item := range items {
		if item.MediaKind == "image" {
			images++
		} else {
			videos++
		}
	}
	return &waE2E.Message{AlbumMessage: &waE2E.AlbumMessage{ExpectedImageCount: &images, ExpectedVideoCount: &videos}}
}

// An album is not an atomic send. Finish every encrypted upload before the
// first visible action. From the header onwards never retry a failed send or
// fall back to individual messages. Only confirmed children enter history.
func (s *session) sendAlbum(ctx context.Context, thread *conversation, req request, upload uploadReader, send messageSender) (out response) {
	trace := mediaTrace{Origin: "upload"}
	ctx, timer := startMediaTimer(ctx, &trace)
	defer timer.finish(&out)
	var ids []string
	defer func() {
		if out != nil && out["ok"] != true {
			out["confirmed_count"] = len(ids)
		}
	}()
	if !req.validAlbum() {
		return trace.failure("format")
	}
	items := *req.Items
	ctx, stop := transfer.WatchAlbum(ctx, items)
	defer stop()
	sender := s.client.Store.GetJID().ToNonAD()
	check := func() string { return s.attachmentTarget(ctx, thread, req.Chat, sender) }
	verify := func() string {
		s.mu.Lock()
		defer s.mu.Unlock()
		return check()
	}
	if reason := verify(); reason != "" {
		return trace.failure(reason)
	}
	files, err := transfer.OpenAlbum(ctx, items)
	if err != nil {
		switch {
		case ctx.Err() != nil:
			return trace.failure("unavailable")
		case errors.Is(err, transfer.ErrInvalidMedia):
			return trace.failure("format")
		default:
			return trace.failure("media_storage")
		}
	}
	defer transfer.CloseAlbum(files)
	parts := make([]preparedAttachment, len(files))
	for i, file := range files {
		if reason := verify(); reason != "" {
			return trace.failure(reason)
		}
		if !file.Unchanged() {
			return trace.failure("media_storage")
		}
		kind, meta := nativeAttachment(items[i].MediaKind)
		result, problem := checkedFileUpload(ctx, file.File, kind, upload)
		if problem != nil {
			return trace.failure(problem["error"].(string))
		}
		if !file.Unchanged() {
			return trace.failure("media_storage")
		}
		caption := ""
		if i == 0 {
			caption = req.Text
		}
		parts[i] = prepareAttachment(result, meta, file.MIME, file.Details, caption, nil)
		if parts[i].ref == nil {
			return trace.failure("media_response")
		}
	}
	if reason := verify(); reason != "" {
		return trace.failure(reason)
	}
	// Issue a unique ID for each message and verify the corresponding server
	// response. Acknowledgements for another chat or sender cannot advance it.
	issued := make(map[string]bool, len(items)+1)
	transmit := func(msg *waE2E.Message) (whatsmeow.SendResponse, bool) {
		id := s.client.GenerateMessageID()
		s.mu.Lock()
		ready := check() == "" && thread.byID[id] == nil && !issued[id]
		s.mu.Unlock()
		if !ready {
			return whatsmeow.SendResponse{}, false
		}
		issued[id] = true
		timer.enter(mediaSend)
		ack, err := send(ctx, thread.chat, msg, whatsmeow.SendRequestExtra{ID: id})
		timer.acknowledged(ack, err)
		return ack, err == nil && ack.ID == id && s.albumAck(ctx, thread, sender, ack)
	}
	parent, ok := transmit(albumHeader(items))
	if !ok {
		return trace.failure("uncertain")
	}
	// Use the actual acknowledged destination, including PN -> LID routing.
	key := s.client.BuildMessageKey(parent.Chat, parent.Sender, parent.ID)
	if !key.GetFromMe() {
		return trace.failure("uncertain")
	}
	ids = make([]string, 0, len(parts))
	for _, part := range parts {
		part.message.MessageContextInfo = &waE2E.MessageContextInfo{
			MessageAssociation: &waE2E.MessageAssociation{
				AssociationType:  waE2E.MessageAssociation_MEDIA_ALBUM.Enum(),
				ParentMessageKey: key,
			},
		}
		ack, ok := transmit(part.message)
		if !ok || ack.ID == parent.ID || ack.Chat != parent.Chat {
			return trace.failure("uncertain")
		}
		s.mu.Lock()
		current := check() == ""
		old := thread.byID[ack.ID]
		confirmed := current && (old == nil || s.self(old.author) && old.download != nil && !old.Edited) &&
			thread.confirmAttachment(part, ack, nil)
		s.mu.Unlock()
		if !current {
			// A valid server ACK can race with local cancellation or loss of
			// membership. Count it without restoring the inaccessible thread.
			ids = append(ids, ack.ID)
			return trace.failure("uncertain")
		}
		if !confirmed {
			return trace.failure("uncertain")
		}
		ids = append(ids, ack.ID)
	}
	return response{"ok": true, "ids": ids}
}
