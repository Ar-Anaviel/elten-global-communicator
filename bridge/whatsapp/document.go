package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

const (
	maxInlineBytes      = 6 << 20
	normalFrameLimit    = 64 << 10
	documentFrameLimit  = (8 << 20) + normalFrameLimit
	captionedFrameLimit = documentFrameLimit + 6*messagetext.WhatsAppCaption
)

var invalidDocument = errors.New("invalid document")
var unsupportedMediaHost = errors.New("unsupported WhatsApp media host")
var regionalMediaHost = regexp.MustCompile(`^media-[a-z0-9][a-z0-9-]{0,55}[a-z0-9]\.cdn\.whatsapp\.net$`)
var reservedDocumentName = regexp.MustCompile(`(?i)^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\.`)

// A long frame uses bounded scratch space. Drain an oversized line without
// losing synchronization with the next command in the pipe.
func readFrame(r *bufio.Reader) ([]byte, bool) {
	part, err := r.ReadSlice('\n')
	if err == nil || err == io.EOF {
		return bytes.TrimSuffix(bytes.TrimSuffix(part, []byte("\n")), []byte("\r")), len(part) > 0
	}
	if err != bufio.ErrBufferFull {
		return nil, false
	}
	frame := make([]byte, 0, captionedFrameLimit+2)
	oversized := false
	for {
		if len(part) > cap(frame)-len(frame) {
			oversized = true
		}
		if !oversized {
			frame = append(frame, part...)
		}
		clear(part)
		if err != bufio.ErrBufferFull {
			break
		}
		part, err = r.ReadSlice('\n')
	}
	if oversized || err != nil && err != io.EOF {
		clear(frame)
		return nil, true
	}
	return bytes.TrimSuffix(bytes.TrimSuffix(frame, []byte("\n")), []byte("\r")), true
}

type documentBytes []byte

func (d *documentBytes) UnmarshalJSON(raw []byte) error {
	if *d != nil || len(raw) < 6 || raw[0] != '"' || raw[len(raw)-1] != '"' {
		return invalidDocument
	}
	text := raw[1 : len(raw)-1]
	if len(text)%4 != 0 || len(text) > base64.StdEncoding.EncodedLen(maxInlineBytes) || bytes.ContainsAny(text, "\r\n") {
		return invalidDocument
	}
	data := make([]byte, base64.StdEncoding.DecodedLen(len(text)))
	n, err := base64.StdEncoding.Strict().Decode(data, text)
	if err != nil || n < 1 {
		clear(data)
		return invalidDocument
	}
	*d = data[:n]
	return nil
}

var documentTypes = map[string]string{
	"txt": "text/plain", "pdf": "application/pdf", "csv": "text/csv", "rtf": "application/rtf", "epub": "application/epub+zip",
	"docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
	"xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
	"pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
	"odt":  "application/vnd.oasis.opendocument.text", "ods": "application/vnd.oasis.opendocument.spreadsheet",
	"odp": "application/vnd.oasis.opendocument.presentation",
	"jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png",
	"mp3": "audio/mpeg", "ogg": "audio/ogg", "opus": "audio/ogg", "wav": "audio/wav", "flac": "audio/flac",
	"mp4": "video/mp4", "zip": "application/zip",
}

func documentMIME(name string) string {
	dot := strings.LastIndexByte(name, '.')
	if dot <= 0 || len(name) > 180 || !utf8.ValidString(name) || name != strings.TrimSpace(name) || strings.ContainsAny(name, "/\\:*?\"<>|") ||
		strings.Trim(name[:dot], ". ") == "" || reservedDocumentName.MatchString(name) {
		return ""
	}
	for _, r := range name {
		if !unicode.IsPrint(r) || unicode.In(r, unicode.Other_Default_Ignorable_Code_Point, unicode.Variation_Selector) || r == utf8.RuneError {
			return ""
		}
	}
	return documentTypes[strings.ToLower(name[dot+1:])]
}

func (r request) validDocument() bool {
	mime := documentMIME(r.Name)
	if r.Op != "document" || r != (request{Op: r.Op, Chat: r.Chat, Name: r.Name, MediaKind: r.MediaKind, Data: r.Data, Transfer: r.Transfer, Text: r.Text}) ||
		!validID(r.Chat) || mime == "" || !messagetext.ValidCaption(r.Text, messagetext.WhatsAppCaption) {
		return false
	}
	if r.MediaKind != "" && r.MediaKind != "document" && transfer.NativeMIME(r.MediaKind, r.Name) != mime {
		return false
	}
	if r.Transfer != "" {
		return r.Data == nil && transfer.Valid(r.Transfer)
	}
	return r.Data != nil && len(*r.Data) > 0 && len(*r.Data) <= maxInlineBytes
}

func (r request) validVoice() bool {
	return r.Op == "send_voice" && (r.MediaKind == "" || r.MediaKind == "audio") &&
		r == (request{Op: r.Op, Chat: r.Chat, MediaKind: r.MediaKind, Data: r.Data, Transfer: r.Transfer, Seconds: r.Seconds, ReplyTo: r.ReplyTo}) &&
		validID(r.Chat) && (r.ReplyTo == nil || validID(*r.ReplyTo)) &&
		r.Seconds >= 1 && r.Seconds <= transfer.MaxMediaSeconds &&
		(r.Data == nil && transfer.Valid(r.Transfer) || r.Transfer == "" && r.Data != nil && len(*r.Data) <= maxInlineBytes && oggOpus(*r.Data))
}

type uploadContext struct{}
type uploadWireSize struct{}

// Only accept media origins selected by WhatsApp, without ports, userinfo
// or additional DNS labels. Never use a URL supplied by the sender.
func mediaCDN(u *url.URL) bool {
	if u == nil || u.Scheme != "https" || u.User != nil || u.Opaque != "" || u.Fragment != "" {
		return false
	}
	switch u.Host {
	case "mmg.whatsapp.net", "mmg-fallback.whatsapp.net", "mmg-fna.whatsapp.net":
		return true
	}
	return regionalMediaHost.MatchString(u.Host)
}

func (t voiceTransport) mediaUpload(req *http.Request, kind whatsmeow.MediaType) (*http.Response, error) {
	var prefix string
	switch kind {
	case whatsmeow.MediaDocument:
		prefix = "/mms/document/"
	case whatsmeow.MediaAudio:
		prefix = "/mms/audio/"
	case whatsmeow.MediaImage:
		prefix = "/mms/image/"
	case whatsmeow.MediaVideo:
		prefix = "/mms/video/"
	default:
		return nil, invalidDocument
	}
	if !mediaCDN(req.URL) {
		return nil, unsupportedMediaHost
	}
	wire, streamed := req.Context().Value(uploadWireSize{}).(int64)
	if req.Method != http.MethodPost || !strings.HasPrefix(req.URL.Path, prefix) ||
		req.Host != "" && req.Host != req.URL.Host || req.ContentLength <= 0 ||
		streamed && req.ContentLength != wire || !streamed && req.ContentLength > maxInlineBytes+26 {
		return nil, invalidDocument
	}
	resp, err := t.timedRoundTrip(req)
	if err != nil {
		return nil, err
	}
	if resp.ContentLength > normalFrameLimit || resp.Uncompressed || resp.Header.Get("Content-Encoding") != "" {
		resp.Body.Close()
		return nil, invalidDocument
	}
	resp.Body = limitedBody{io.LimitReader(resp.Body, normalFrameLimit), resp.Body}
	return resp, nil
}

type uploadMedia func(context.Context, []byte, whatsmeow.MediaType) (whatsmeow.UploadResponse, error)

func checkedUpload(ctx context.Context, data []byte, kind whatsmeow.MediaType, upload uploadMedia) (whatsmeow.UploadResponse, response) {
	timer := timerFor(ctx)
	timer.enter(mediaPrepare)
	digest := sha256.Sum256(data)
	timer.enter(mediaUpload)
	result, err := upload(context.WithValue(ctx, uploadContext{}, kind), data, kind)
	timer.enter(mediaVerify)
	clear(data)
	return validateUpload(result, err, uint64(len(data)), digest[:])
}

func validateUpload(result whatsmeow.UploadResponse, err error, size uint64, digest []byte) (whatsmeow.UploadResponse, response) {
	if err != nil {
		return whatsmeow.UploadResponse{}, mediaFailure(err)
	}
	u, err := url.Parse(result.URL)
	if err != nil || !mediaCDN(u) {
		return whatsmeow.UploadResponse{}, fail("media_host")
	}
	if len(result.URL) > 4096 || len(result.DirectPath) > 4096 ||
		!strings.HasPrefix(result.DirectPath, "/") || strings.HasPrefix(result.DirectPath, "//") ||
		result.FileLength != size || len(result.MediaKey) != 32 || len(result.FileEncSHA256) != 32 ||
		!bytes.Equal(result.FileSHA256, digest) || bytes.Equal(result.FileEncSHA256, digest) {
		return whatsmeow.UploadResponse{}, fail("media_response")
	}
	return result, nil
}

func (s *session) sendAttachment(ctx context.Context, thread *conversation, req request, upload uploadMedia, send messageSender) response {
	return s.sendAttachmentWithReader(ctx, thread, req, upload, s.client.UploadReader, send)
}

// Caller holds s.mu. Repeat after any operation which releases the lock.
func (s *session) attachmentTarget(ctx context.Context, thread *conversation, chat string, sender types.JID) string {
	if s.phase != "ready" || s.stopping.Load() || ctx.Err() != nil || !user(sender) || sender != s.client.Store.GetJID().ToNonAD() ||
		thread == nil || s.book.chats[chat] != thread || !validChat(thread.chat) || chat != thread.chat.String() ||
		s.book.locked[thread.chat] || thread.archived {
		return "unavailable"
	}
	if thread.disappearing || thread.ReadOnly {
		return "readonly"
	}
	return ""
}

func nativeAttachment(kind string) (whatsmeow.MediaType, *mediaInfo) {
	switch kind {
	case "image":
		return whatsmeow.MediaImage, &mediaInfo{Kind: "photo"}
	case "video":
		return whatsmeow.MediaVideo, &mediaInfo{Kind: "video"}
	default:
		return "", nil
	}
}

func (s *session) sendAttachmentWithReader(ctx context.Context, thread *conversation, req request, upload uploadMedia, uploadFile uploadReader, send messageSender) (out response) {
	trace := mediaTrace{Origin: "upload"}
	ctx, timer := startMediaTimer(ctx, &trace)
	defer timer.finish(&out)
	if req.Data != nil {
		defer clear(*req.Data)
	}
	kind := whatsmeow.MediaDocument
	mime := documentMIME(req.Name)
	meta := &mediaInfo{Kind: "document", Name: req.Name}
	if req.validVoice() {
		kind = whatsmeow.MediaAudio
		meta.Kind, meta.Seconds = "voice", req.Seconds
		if req.MediaKind == "audio" {
			// Recorder imports use the same validated Ogg Opus bytes, without PTT.
			meta.Kind, mime = "audio", "audio/ogg"
		}
	} else if !req.validDocument() {
		return trace.failure("format")
	} else if class, info := nativeAttachment(req.MediaKind); info != nil {
		kind, meta = class, info
	}
	sender := s.client.Store.GetJID().ToNonAD()
	var target *item
	var reply *waE2E.ContextInfo
	check := func() string {
		if reason := s.attachmentTarget(ctx, thread, req.Chat, sender); reason != "" {
			return reason
		}
		if req.ReplyTo != nil {
			current := thread.byID[*req.ReplyTo]
			if !s.targetOK(thread, current) {
				return "unavailable"
			}
			if target == nil {
				target, reply = current, thread.replyContext(req.ReplyTo)
			} else if current != target || current.Text != reply.GetQuotedMessage().GetConversation() {
				return "unavailable"
			}
		}
		return ""
	}
	verify := func() string { s.mu.Lock(); defer s.mu.Unlock(); return check() }
	if reason := verify(); reason != "" {
		return fail(reason)
	}
	var result whatsmeow.UploadResponse
	var failure response
	var details transfer.MediaDetails
	native := kind == whatsmeow.MediaImage || kind == whatsmeow.MediaVideo
	inspect := func(reader io.ReaderAt, size int64) string {
		var err error
		details, err = transfer.InspectMedia(ctx, reader, size, mime)
		if ctx.Err() != nil {
			return "unavailable"
		}
		if err != nil {
			return "format"
		}
		return verify()
	}
	if req.Transfer != "" {
		source, err := transfer.Open(req.Transfer)
		if err != nil {
			return trace.failure("media_storage")
		}
		defer source.Close()
		if kind == whatsmeow.MediaAudio && !opusFile(source) {
			return trace.failure("format")
		}
		if native {
			stat, err := source.Stat()
			if err != nil {
				return trace.failure("media_storage")
			}
			if reason := inspect(source, stat.Size()); reason != "" {
				return trace.failure(reason)
			}
			if after, err := source.Stat(); err != nil || after.Size() != stat.Size() || !after.ModTime().Equal(stat.ModTime()) {
				return trace.failure("unavailable")
			}
		}
		result, failure = checkedFileUpload(ctx, source, kind, uploadFile)
	} else {
		if native {
			if reason := inspect(bytes.NewReader(*req.Data), int64(len(*req.Data))); reason != "" {
				return trace.failure(reason)
			}
		}
		result, failure = checkedUpload(ctx, *req.Data, kind, upload)
	}
	if failure != nil {
		return trace.failure(failure["error"].(string))
	}
	file := prepareAttachment(result, meta, mime, details, req.Text, reply)
	if native && file.ref == nil {
		return trace.failure("media_response")
	}
	if reason := verify(); reason != "" {
		return trace.failure(reason)
	}
	timer.enter(mediaSend)
	ack, err := send(ctx, thread.chat, file.message)
	timer.acknowledged(ack, err)
	if err != nil || !s.validMessageAck(ctx, thread.chat, ack) {
		return trace.failure("uncertain")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if check() != "" || !thread.confirmAttachment(file, ack, req.ReplyTo) {
		return fail("uncertain")
	}
	return response{"ok": true, "id": ack.ID}
}

type preparedAttachment struct {
	message *waE2E.Message
	meta    *mediaInfo
	ref     *mediaDownload
	caption string
}

func prepareAttachment(result whatsmeow.UploadResponse, meta *mediaInfo, mime string, details transfer.MediaDetails, caption string, reply *waE2E.ContextInfo) preparedAttachment {
	meta.Bytes = result.FileLength
	if details.Seconds != 0 {
		meta.Seconds = details.Seconds
	}
	m := mediaEnvelope(result, meta, mime, caption, reply)
	if details.Width > 0 && details.Height > 0 {
		if image := m.ImageMessage; image != nil {
			image.Width, image.Height = &details.Width, &details.Height
		} else if video := m.VideoMessage; video != nil {
			video.Width, video.Height = &details.Width, &details.Height
		}
	}
	// Store the verified inner document just as whatsmeow unwraps an incoming
	// DocumentWithCaptionMessage. The outer envelope contains no extra text.
	ref := downloadMetadata(m, meta)
	if m.DocumentMessage != nil && caption != "" {
		m = &waE2E.Message{DocumentWithCaptionMessage: &waE2E.FutureProofMessage{Message: m}}
	}
	return preparedAttachment{m, meta, ref, caption}
}

func (thread *conversation) confirmAttachment(file preparedAttachment, ack whatsmeow.SendResponse, replyTo *string) bool {
	if old := thread.byID[ack.ID]; old != nil && (!old.Mine || old.Text != file.caption || old.Media == nil || old.Media.Kind != file.meta.Kind || old.Media.Bytes != file.meta.Bytes ||
		old.download != nil && (file.ref == nil || !bytes.Equal(old.download.digest, file.ref.digest))) {
		return false
	}
	thread.confirmSent(&item{message: message{ID: ack.ID, Time: ack.Timestamp.Unix(), Mine: true, Text: file.caption, Attachment: true, Media: file.meta, ReplyTo: replyTo},
		author: ack.Sender.ToNonAD(), sent: true, download: file.ref})
	return true
}
