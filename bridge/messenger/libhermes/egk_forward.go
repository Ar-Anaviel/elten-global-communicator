// EGK adaptation of LibHermes, 2026-12-17. GNU AGPL v3.
package libhermes

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"strings"

	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/transfer"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	"google.golang.org/protobuf/proto"
)

func forwardThread(t *threadRow, encrypted bool) bool {
	if t == nil || !t.Visible() || t.IsRequest() {
		return false
	}
	if encrypted {
		return t.Type == table.ENCRYPTED_OVER_WA_ONE_TO_ONE || t.Type == table.ENCRYPTED_OVER_WA_GROUP
	}
	return t.Type == table.ONE_TO_ONE || t.Type == table.GROUP_THREAD
}

// Bind a selection to its content. Receipts, reactions and thumbnail updates
// must not invalidate it. No media keys or download URLs leave the bridge.
func (c *Core) forwardToken(t *threadRow, m apiMessage, text string, attachment bool) string {
	if !c.embedded || m.IsUnsent || m.IsSystem || m.albumPart() != nil || m.ID == "" || m.ThreadID != t.ID || m.SenderID == "" ||
		!forwardThread(t, t.Type.IsWhatsApp()) || strings.HasPrefix(m.ID, "pending:") || !messagetext.Fits(text, messagetext.Messenger) {
		return ""
	}
	hash := sha256.New()
	fmt.Fprintf(hash, "%q:%q:%q:%d:%d:%q", t.ID, m.ID, m.SenderID, t.Type, m.Timestamp, text)
	if !attachment {
		if strings.TrimSpace(text) == "" {
			return ""
		}
	} else {
		i, kind := pickAttachment(m)
		if i != 0 || kind == "sticker" || (t.Type.IsWhatsApp() && len(m.Attachments) != 1) {
			return ""
		}
		// Native LightSpeed FORWARD takes a single original message ID and
		// forwards the complete message. Bind every attachment to that ID.
		for _, file := range m.Attachments {
			if mediaKind(file) == "" || file.Kind == kindSticker || file.selection.message != m.ID {
				return ""
			}
			fmt.Fprintf(hash, ":%q", file.selection.token)
		}
		a := m.Attachments[0]
		fmt.Fprintf(hash, ":%q:%q:%q", a.ID, a.Kind, a.Filename)
		if t.Type.IsWhatsApp() {
			// This route downloads and re-uploads the original. LightSpeed
			// forwards by message ID and does not need a local download.
			if !a.selection.downloadable {
				return ""
			}
			if text != "" && !encryptedCaptionKind(a.Kind) {
				return ""
			}
			file, err := checkedAttachment(c.store.GetMessage(m.ID), t.ID, 0)
			if err != nil || file.WA == nil || len(file.WA.SHA256) != 32 || file.ID != a.ID || file.Kind != a.Kind {
				return ""
			}
			hash.Write(file.WA.SHA256)
		}
	}
	return hex.EncodeToString(hash.Sum(nil)[:16])
}

func (c *Core) forwardSource(from, id, to, text, token string, encrypted bool) (*threadRow, *messageRow, error) {
	if !c.embedded || from == to || token == "" || !forwardThread(c.store.GetThread(from), encrypted) {
		return nil, nil, ErrAccount
	}
	target := c.store.GetThread(to)
	row := c.store.GetMessage(id)
	if !forwardThread(target, encrypted) || row == nil || row.ThreadID != from || row.IsUnsent || row.IsSystem ||
		(encrypted && len(row.Attachments) > 1) {
		return nil, nil, ErrAccount
	}
	fields, _, _, err := c.MessageDetails(from, id)
	if err != nil || fields["text"] != text || fields["forward_token"] != token {
		return nil, nil, ErrAccount
	}
	return target, row, nil
}

func forwardedMetadata() *waMsgApplication.MessageApplication_Metadata {
	return &waMsgApplication.MessageApplication_Metadata{IsForwarded: proto.Bool(true), ForwardingScore: proto.Uint32(1)}
}

// Revalidate Opus before forwarding either recording type. Older audio files
// without a recording type keep the document path.
func forwardedFile(ctx context.Context, a apiAttachment, mimeType string, source *os.File) (*mediaFile, error) {
	kind := mediaKind(a)
	if kind == "voice" || kind == kindAudio && a.PTT != nil && (mimeType == "audio/ogg" || mimeType == "audio/opus") {
		return prepareUpload(ctx, kind+".ogg", mimeType, nil, kind, source)
	}
	document := a.Kind == kindFile || kind == "audio"
	name := "Messenger"
	if document && a.Filename != "" {
		name = a.Filename
	}
	file, err := prepareUpload(ctx, name, mimeType, nil, "", source)
	if err != nil {
		return nil, err
	}
	switch {
	case document:
		file.kind = kindFile
	case a.Kind == kindVideo || a.Kind == kindGIF:
		file.kind, file.width, file.height = a.Kind, a.Width, a.Height
	case file.kind != a.Kind:
		return nil, ErrMedia
	}
	return file, nil
}

func (c *Core) Forward(ctx context.Context, from, id, to, text, token string, encrypted bool) error {
	target, row, err := c.forwardSource(from, id, to, text, token, encrypted)
	if err != nil || ctx.Err() != nil {
		return ErrAccount
	}
	out := newOutgoing()
	if !encrypted {
		task := c.newSendTask(target, out, table.FORWARD)
		task.ForwardedMsgId = id
		return c.sendFBTask(ctx, to, out, task)
	}
	// Use a fresh envelope for the recipient. Never reuse source encryption
	// keys, mentions, quoted messages, sender details or the original chat ID.
	sent := &messageRow{Text: text}
	message, _ := encryptedMessageText(text, nil, false)
	content := &waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: message},
	}
	if len(row.Attachments) == 1 && row.Attachments[0].Kind != kindLink {
		a := row.Attachments[0]
		source, err := transfer.Temp()
		if err != nil {
			return err
		}
		defer removeMediaTemp(source)
		_, mimeType, err := c.download(ctx, from, id, 0, row.mediaSelection(0).token, source)
		if err != nil {
			if _, storage := errors.AsType[*os.PathError](err); storage {
				return err
			}
			return ErrMedia
		}
		file, err := forwardedFile(ctx, a.apiAttachment, mimeType, source)
		if err != nil {
			return err
		}
		e2ee, err := c.requireE2EE()
		if err != nil {
			return err
		}
		file.caption = text
		var stored storedAttachment
		content, stored, err = c.uploadE2EEMedia(ctx, e2ee, file, "0")
		if err != nil {
			return err
		}
		sent.Attachments = []storedAttachment{stored}
		target, _, err = c.forwardSource(from, id, to, text, token, true)
		if err != nil || ctx.Err() != nil || c.e2eeClient() != e2ee || c.Ended() {
			return ErrAccount
		}
	}
	return c.sendE2EE(ctx, target, out, content, forwardedMetadata(), sent)
}
