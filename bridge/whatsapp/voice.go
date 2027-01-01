package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
)

// Store only the fields used for authenticated downloads. In particular,
// do not retain the sender-supplied URL, thumbnails or quoted messages.
type mediaDownload struct {
	path, name, mime       string
	key, digest, encrypted []byte
	kind                   whatsmeow.MediaType
	wire                   int64
}

func (m *mediaDownload) GetDirectPath() string             { return m.path }
func (m *mediaDownload) GetMediaKey() []byte               { return m.key }
func (m *mediaDownload) GetFileSHA256() []byte             { return m.digest }
func (m *mediaDownload) GetFileEncSHA256() []byte          { return m.encrypted }
func (m *mediaDownload) GetMediaType() whatsmeow.MediaType { return m.kind }

type mediaSource interface {
	whatsmeow.DownloadableMessage
	GetMimetype() string
}

// AES-CBC with PKCS#7 padding followed by the ten-byte WhatsApp MAC.
func mediaWireSize(n uint64) int64 {
	if n == 0 || n >= 1<<53 {
		return 0
	}
	return int64(n/16+1)*16 + 10
}

func (m *mediaInfo) wireSize() int64 {
	return mediaWireSize(m.Bytes)
}

func downloadMetadata(msg *waE2E.Message, media *mediaInfo) *mediaDownload {
	if protectedContent(msg) || msg.GetConversation() != "" || msg.GetExtendedTextMessage() != nil {
		return nil
	}
	var file mediaSource
	count := 0
	if msg.AudioMessage != nil {
		file = msg.AudioMessage
		count++
	}
	if msg.ImageMessage != nil {
		file = msg.ImageMessage
		count++
	}
	if msg.VideoMessage != nil {
		file = msg.VideoMessage
		count++
	}
	if msg.PtvMessage != nil {
		file = msg.PtvMessage
		count++
	}
	if msg.DocumentMessage != nil {
		file = msg.DocumentMessage
		count++
	}
	if msg.StickerMessage != nil {
		file = msg.StickerMessage
		count++
	}
	if count != 1 {
		return nil
	}
	download := verifiedDownload(media, file.GetDirectPath(), file.GetMimetype(),
		file.GetMediaKey(), file.GetFileSHA256(), file.GetFileEncSHA256())
	if download == nil || download.kind != whatsmeow.GetMediaType(file) {
		return nil
	}
	return download
}

// Apply the same restrictions to a live message and to the encrypted history.
// The CDN host, media class, local filename and size limits are never supplied by the cache.
func verifiedDownload(media *mediaInfo, path, contentType string, key, digest, encrypted []byte) *mediaDownload {
	wire := media.wireSize()
	if wire == 0 || len(key) != 32 || len(digest) != 32 || len(encrypted) != 32 ||
		bytes.Equal(digest, encrypted) {
		return nil
	}
	kind, params, err := mime.ParseMediaType(contentType)
	if err != nil {
		return nil
	}
	name := ""
	var class whatsmeow.MediaType
	switch media.Kind {
	case "document":
		class = whatsmeow.MediaDocument
		safeType := documentMIME(media.Name)
		if safeType == "" || (kind != safeType && kind != "application/octet-stream") {
			return nil
		}
		kind, name = safeType, media.Name
	case "voice":
		class = whatsmeow.MediaAudio
		if kind != "audio/ogg" || (params["codecs"] != "" && !strings.EqualFold(params["codecs"], "opus")) {
			return nil
		}
		name = "attachment.ogg"
	case "audio":
		class = whatsmeow.MediaAudio
		name = map[string]string{"audio/ogg": "attachment.ogg", "audio/mpeg": "attachment.mp3",
			"audio/mp4": "attachment.m4a", "audio/wav": "attachment.wav", "audio/flac": "attachment.flac"}[kind]
	case "photo":
		class = whatsmeow.MediaImage
		name = map[string]string{"image/jpeg": "attachment.jpg", "image/png": "attachment.png"}[kind]
	case "sticker":
		class = whatsmeow.MediaImage
		if kind == "image/webp" {
			name = "attachment.webp"
		}
	case "video", "animation":
		class = whatsmeow.MediaVideo
		if ext := transfer.VideoExtension(kind); ext != "" {
			name = "attachment" + ext
		}
	}
	if name == "" {
		return nil
	}
	if len(path) > 2048 || !strings.HasPrefix(path, "/") || strings.ContainsAny(path, "#\\\r\n") {
		return nil
	}
	u, err := url.ParseRequestURI(path)
	if err != nil || u.IsAbs() || u.Host != "" || u.RawQuery == "" || strings.Contains(u.Path, "..") ||
		strings.ContainsAny(u.Path, "\\:") || !(strings.HasPrefix(u.Path, "/v/") || strings.HasPrefix(u.Path, "/o1/v/")) {
		return nil
	}
	return &mediaDownload{kind: class, path: path, name: name, mime: kind,
		wire: wire, key: bytes.Clone(key), digest: bytes.Clone(digest), encrypted: bytes.Clone(encrypted)}
}

type voiceContext struct{}
type voicePolicy struct {
	path    string
	wire    int64
	stream  bool
	started atomic.Bool
}
type voiceTransport struct{ regular, restricted http.RoundTripper }
type limitedBody struct {
	io.Reader
	io.Closer
}

// net/http wraps even local policy errors in *url.Error (a net.Error).
// A failed media transfer is not evidence that the chat session is down.
func mediaFailure(err error) response {
	var requestError net.Error
	var status whatsmeow.DownloadHTTPError
	var storage *os.PathError
	switch {
	case errors.As(err, &storage):
		return fail("media_storage")
	case errors.Is(err, unsupportedMediaHost):
		return fail("media_host")
	case errors.Is(err, invalidDocument):
		return fail("media_response")
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, whatsmeow.ErrIQTimedOut):
		return fail("timeout")
	case errors.Is(err, whatsmeow.ErrNotConnected), errors.Is(err, whatsmeow.ErrIQDisconnected), errors.Is(err, whatsmeow.ErrNotLoggedIn):
		return networkFailure(err)
	case errors.As(err, &requestError):
		if requestError.Timeout() {
			return fail("timeout")
		}
		return fail("media_network")
	case errors.As(err, &status):
		if status.Response == nil {
			return fail("media_response")
		}
		if status.Request != nil && !mediaCDN(status.Request.URL) {
			return fail("media_host")
		}
		if status.StatusCode == http.StatusNotFound || status.StatusCode == http.StatusGone || status.StatusCode == http.StatusForbidden {
			return fail("media_missing")
		}
		return fail("media_response")
	case errors.Is(err, whatsmeow.ErrInvalidMediaSHA256), errors.Is(err, whatsmeow.ErrInvalidMediaEncSHA256), errors.Is(err, whatsmeow.ErrInvalidMediaHMAC):
		return fail("media_response")
	}
	return networkFailure(err)
}

// A transport error makes whatsmeow retry the same invalid request five
// times. A bodyless, non-retryable response lets it try the next CDN host.
func rejectedMedia(req *http.Request) (*http.Response, error) {
	return &http.Response{StatusCode: http.StatusUnprocessableEntity, Status: "422 Rejected locally", Request: req, Body: http.NoBody}, nil
}

func mediaHTTPClient() *http.Client {
	regular := http.DefaultTransport.(*http.Transport).Clone()
	regular.Proxy = nil
	restricted := regular.Clone()
	restricted.DisableCompression = true
	restricted.MaxResponseHeaderBytes = 64 << 10
	return &http.Client{Transport: voiceTransport{regular, restricted}, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 10 || len(via) > 0 && (via[0].Context().Value(voiceContext{}) != nil || via[0].Context().Value(uploadContext{}) != nil) {
			return http.ErrUseLastResponse
		}
		return nil
	}}
}

// Install once, never change the HTTP client during concurrent history sync.
func (t voiceTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if kind, ok := req.Context().Value(uploadContext{}).(whatsmeow.MediaType); ok {
		return t.mediaUpload(req, kind)
	}
	p, ok := req.Context().Value(voiceContext{}).(*voicePolicy)
	if !ok {
		return t.regular.RoundTrip(req)
	}
	u := req.URL
	if req.Method != http.MethodGet || !mediaCDN(u) ||
		(req.Host != "" && req.Host != u.Host) || !strings.HasPrefix(u.RequestURI(), p.path+"&hash=") ||
		p.wire <= 0 || !p.stream && p.wire > maxInlineBytes+26 || p.started.Load() {
		return rejectedMedia(req)
	}
	resp, err := t.timedRoundTrip(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		resp.Body, resp.ContentLength = http.NoBody, 0
		return resp, nil
	}
	if resp.ContentLength != p.wire || resp.Uncompressed ||
		len(resp.TransferEncoding) > 0 || resp.Header.Get("Content-Encoding") != "" || !p.started.CompareAndSwap(false, true) {
		resp.Body.Close()
		return rejectedMedia(req)
	}
	resp.Body = limitedBody{io.LimitReader(resp.Body, p.wire), resp.Body}
	return resp, nil
}

func (s *session) canDownloadMedia(thread *conversation, entry *item) bool {
	return entry != nil && entry.Attachment && entry.Media != nil && !entry.Edited &&
		(entry.download != nil || entry.canRequestMedia()) && !thread.disappearing && !thread.archived && s.targetOK(thread, entry)
}

type fetchMedia func(context.Context, whatsmeow.DownloadableMessage) ([]byte, error)

func (req request) prefetchVoice() bool {
	return req.Op == "voice" && req.Value != nil && *req.Value
}

func (thread *conversation) prefetchAllowed(entry *item) bool {
	age := time.Since(time.Unix(entry.Time, 0))
	return entry.live && !entry.Mine && !entry.cachedMedia && entry.download != nil &&
		!thread.privateHistory && !thread.sharingLimited && !entry.forward.Restricted &&
		entry.Media.Bytes <= 1<<20 && age >= -2*time.Minute && age <= 30*time.Minute
}

func (s *session) downloadAttachment(ctx context.Context, thread *conversation, req request, download fetchMedia) response {
	return s.downloadWithRecovery(ctx, thread, req, download, s.client.DownloadToFile)
}

func (s *session) downloadWithRecovery(ctx context.Context, thread *conversation, req request, download fetchMedia, downloadToFile fetchFile) (out response) {
	trace := mediaTrace{Origin: "live"}
	ctx, timer := startMediaTimer(ctx, &trace)
	defer timer.finish(&out)
	var target *os.File
	defer func() {
		if target != nil {
			if err := target.Close(); err != nil && out["ok"] == true {
				out = trace.failure("media_storage")
			}
			if out["ok"] != true {
				os.Remove(target.Name())
			}
		}
	}()
	prefetch := req.prefetchVoice()
	s.mu.Lock()
	defer s.mu.Unlock()
	entry := thread.byID[req.ID]
	owner := s.client.Store.GetJID()
	current := func() bool {
		return s.phase == "ready" && !s.stopping.Load() && s.book.chats[req.Chat] == thread &&
			s.client.Store.GetJID() == owner && thread.byID[req.ID] == entry && s.canDownloadMedia(thread, entry) &&
			(req.Op == "download" || entry.Media.Kind == "voice") && (!prefetch || thread.prefetchAllowed(entry))
	}
	if !current() || ctx.Err() != nil {
		return trace.failure("unavailable")
	}
	meta := entry.Media
	if req.Transfer == "" && meta.Bytes > maxInlineBytes ||
		req.Transfer != "" && (req.Op != "download" && req.Op != "voice" || prefetch || !transfer.Valid(req.Transfer)) {
		return trace.failure("unavailable")
	}
	mayRefresh := entry.cachedMedia && entry.download != nil
	copyFromPhone := func() response {
		if s.mediaReplies != nil {
			return trace.failure("busy")
		}
		before := entry.download
		trace.Recovery = "copy"
		timer.enter(mediaIdle)
		start := time.Now()
		reason := s.requestMedia(ctx, thread, entry)
		trace.WaitMS = time.Since(start).Milliseconds()
		timer.enter(mediaPrepare)
		if !current() || entry.Media != meta {
			return trace.failure("unavailable")
		}
		if entry.download == before {
			return trace.failure(reason)
		}
		if entry.download == nil || before != nil && !bytes.Equal(before.digest, entry.download.digest) {
			return trace.failure("media_mismatch")
		}
		return nil
	}
	if entry.download == nil {
		trace.Origin = "metadata"
		if failure := copyFromPhone(); failure != nil {
			return failure
		}
	} else if entry.cachedMedia {
		trace.Origin = "stored"
	}
	fetch := func(file *mediaDownload) ([]byte, response, int) {
		s.mu.Unlock()
		defer s.mu.Lock()
		if req.Transfer != "" {
			if target == nil {
				var err error
				target, err = transfer.Create(req.Transfer)
				if err != nil {
					return nil, fail("media_storage"), 0
				}
			}
			failure, code := checkedFileDownload(ctx, file, meta, target, downloadToFile)
			return nil, failure, code
		}
		return checkedDownload(ctx, file, meta, download)
	}
	file, candidate := entry.download, entry.download
	for {
		data, failure, status := fetch(candidate)
		if trace.HTTP == 0 {
			trace.HTTP = status
		}
		if !current() || entry.Media != meta || entry.download != file {
			clear(data)
			return trace.failure("unavailable")
		}
		if failure == nil {
			if ctx.Err() != nil {
				clear(data)
				return trace.failure("unavailable")
			}
			// Commit only after the new address yields the authenticated original.
			if candidate != file {
				if size := thread.size + len(candidate.path) - len(file.path); size <= maxThreadBytes {
					thread.size, entry.download = size, candidate
				}
			}
			if target != nil {
				return response{"ok": true, "id": entry.ID, "transfer": req.Transfer, "size": meta.Bytes, "name": file.name, "mime": file.mime}
			}
			// encoding/json serializes []byte as one base64 string. No played receipt.
			if req.Op == "download" {
				return response{"ok": true, "id": entry.ID, "data": data, "name": file.name, "mime": file.mime}
			}
			if prefetch {
				return response{"ok": true, "id": entry.ID, "time": entry.Time, "audio": data}
			}
			return response{"ok": true, "id": entry.ID, "audio": data}
		}
		reason := failure["error"].(string)
		if prefetch || candidate != file || reason != "media_missing" || ctx.Err() != nil {
			if reason == "media_response" && status == 0 {
				trace.ErrorType = "download_integrity"
			}
			return trace.failure(reason)
		}
		if status == http.StatusForbidden && mayRefresh {
			mayRefresh = false
			if failure := copyFromPhone(); failure != nil {
				return failure
			}
			if file.path == entry.download.path {
				return trace.failure(reason)
			}
			file, candidate = entry.download, entry.download
			continue
		}
		if status != http.StatusNotFound && status != http.StatusGone {
			return trace.failure(reason)
		}
		timer.enter(mediaIdle)
		candidate, failure = s.retryMedia(ctx, thread, entry, &trace)
		timer.enter(mediaPrepare)
		if !current() || entry.Media != meta || entry.download != file {
			trace.ErrorType = ""
			return trace.failure("unavailable")
		}
		if failure != nil {
			return failure
		}
	}
}

func checkedDownload(ctx context.Context, file *mediaDownload, meta *mediaInfo, download fetchMedia) ([]byte, response, int) {
	if meta.Bytes > maxInlineBytes {
		return nil, fail("unavailable"), 0
	}
	policy := &voicePolicy{path: file.GetDirectPath(), wire: file.wire}
	// Download verifies the encrypted digest, HMAC and cleartext digest.
	timer := timerFor(ctx)
	timer.enter(mediaDownloadPhase)
	data, err := download(context.WithValue(ctx, voiceContext{}, policy), file)
	timer.enter(mediaVerify)
	if err != nil || !policy.started.Load() || uint64(len(data)) != meta.Bytes ||
		sha256.Sum256(data) != [32]byte(file.digest) || (meta.Kind == "voice" && !oggOpus(data)) {
		clear(data)
		failure, code := downloadFailure(ctx, err)
		return nil, failure, code
	}
	return data, nil, 0
}

func downloadFailure(ctx context.Context, err error) (response, int) {
	if ctx.Err() != nil {
		return networkFailure(ctx.Err()), 0
	}
	if err == nil {
		return fail("media_response"), 0
	}
	var status whatsmeow.DownloadHTTPError
	if errors.As(err, &status) && status.Response != nil && status.StatusCode >= 100 && status.StatusCode <= 599 {
		return mediaFailure(err), status.StatusCode
	}
	return mediaFailure(err), 0
}

func oggOpus(b []byte) bool {
	if len(b) < 47 || string(b[:4]) != "OggS" || b[4] != 0 || b[5] != 2 || b[26] != 1 || b[27] < 19 {
		return false
	}
	return len(b) >= 28+int(b[27]) && string(b[28:36]) == "OpusHead" && b[36] == 1 && (b[37] == 1 || b[37] == 2)
}

func opusFile(file *os.File) bool {
	var header [28 + 255]byte
	defer clear(header[:])
	n, err := file.ReadAt(header[:], 0)
	return (err == nil || errors.Is(err, io.EOF)) && oggOpus(header[:n])
}
