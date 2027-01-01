// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"image"
	"io"
	"mime"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/mautrix-meta/pkg/messagix/useragent"
	"go.mau.fi/whatsmeow"
)

const mediaBytes = 6 << 20 // Inline pipe payloads only.
const encryptedBytes = mediaBytes + 16 + 10

var ErrMedia = errors.New("invalid or unavailable Messenger attachment")
var ErrMediaLimit = errors.New("Messenger attachment exceeds the limit")
var ErrMediaHost = errors.New("untrusted Messenger media origin")

func metaMediaURL(u *url.URL) bool {
	if u == nil || u.Scheme != "https" || u.User != nil || u.Opaque != "" || u.Fragment != "" || u.Host != u.Hostname() || len(u.RequestURI()) > 16384 || u.Path == "" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if host == "" || strings.HasPrefix(host, ".") || strings.Contains(host, "..") || strings.ContainsAny(u.Path, "\\\r\n\x00") || strings.HasPrefix(u.Path, "//") {
		return false
	}
	return metaMediaHost(host)
}

func metaMediaHost(host string) bool {
	for _, suffix := range []string{"fbcdn.net", "cdn.fbsbx.com", "lookaside.fbsbx.com", "whatsapp.net", "cdninstagram.com"} {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

type limitedMediaTransport struct{ base http.RoundTripper }
type mediaToFile struct{}
type mediaUploadSize struct{}

type limitedMediaBody struct {
	source    io.ReadCloser
	remaining int64
}

func (b *limitedMediaBody) Close() error { return b.source.Close() }
func (t limitedMediaTransport) CloseIdleConnections() {
	if c, ok := t.base.(interface{ CloseIdleConnections() }); ok {
		c.CloseIdleConnections()
	}
}
func (b *limitedMediaBody) Read(p []byte) (int, error) {
	if b.remaining < 0 {
		return 0, ErrMediaLimit
	}
	n, err := b.source.Read(p[:min(int64(len(p)), b.remaining+1)])
	b.remaining -= int64(n)
	if b.remaining < 0 {
		return 0, ErrMediaLimit
	}
	return n, err
}

func (t limitedMediaTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	upload := req.Method == http.MethodPost && req.URL.Scheme == "https" && req.URL.User == nil && req.URL.Host == "rupload.facebook.com" && req.URL.Opaque == "" && req.URL.Fragment == ""
	if (!upload && !metaMediaURL(req.URL)) || (req.Host != "" && req.Host != req.URL.Host) {
		return nil, ErrMediaHost
	}
	limit := int64(encryptedBytes)
	switch req.Method {
	case http.MethodGet:
		if req.Context().Value(mediaToFile{}) == true {
			limit = 0
		}
	case http.MethodPost:
		if size, ok := req.Context().Value(mediaUploadSize{}).(int64); ok {
			limit = size - size%16 + 16 + 10
			if size <= 0 || req.ContentLength != limit {
				return nil, ErrMedia
			}
		}
		if !strings.HasPrefix(req.URL.Path, "/wa-msgr/mms/") || req.ContentLength <= 0 || req.ContentLength > limit {
			return nil, ErrMedia
		}
		limit = 64 << 10
	default:
		return nil, ErrMedia
	}
	res, err := t.base.RoundTrip(req)
	if err != nil {
		return nil, err
	}
	if limit != 0 && res.ContentLength > limit || res.Header.Get("Content-Encoding") != "" || res.Uncompressed {
		res.Body.Close()
		return nil, ErrMediaLimit
	}
	if limit != 0 {
		res.Body = &limitedMediaBody{res.Body, limit}
	}
	return res, nil
}

func restrictedMediaHTTP() *http.Client {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.Proxy = nil
	t.DisableCompression = true
	t.MaxResponseHeaderBytes = 64 << 10
	t.ResponseHeaderTimeout = 12 * time.Second
	return &http.Client{Transport: limitedMediaTransport{t}, Timeout: time.Hour,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) > 3 || via[0].Method != http.MethodGet || req.Method != http.MethodGet || !metaMediaURL(req.URL) {
				return ErrMediaHost
			}
			req.Header.Del("Referer")
			return nil
		}}
}

func plainAttachment(ctx context.Context, client *http.Client, raw string, file *os.File) ([]byte, error) {
	if file != nil {
		ctx = context.WithValue(ctx, mediaToFile{}, true)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, raw, nil)
	if err != nil || !metaMediaURL(req.URL) {
		return nil, ErrMediaHost
	}
	req.Header.Set("User-Agent", useragent.UserAgent)
	res, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil, ErrMedia
	}
	if file != nil {
		n, err := io.Copy(transfer.File{File: file, Context: ctx}, res.Body)
		if err != nil {
			return nil, err
		}
		if n == 0 || res.ContentLength >= 0 && n != res.ContentLength {
			return nil, ErrMedia
		}
		return nil, nil
	}
	if res.ContentLength > mediaBytes {
		return nil, ErrMediaLimit
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, mediaBytes+1))
	if err != nil || len(data) == 0 || len(data) > mediaBytes {
		clear(data)
		if len(data) > mediaBytes {
			return nil, ErrMediaLimit
		}
		return nil, ErrMedia
	}
	return data, nil
}

func checkedAttachment(row *messageRow, id string, index int) (*storedAttachment, error) {
	if row == nil || row.ThreadID != id || row.IsUnsent || index < 0 || index >= len(row.Attachments) {
		return nil, ErrMedia
	}
	a := &row.Attachments[index]
	switch a.Kind {
	case kindAudio, kindImage, kindSticker, kindFile, kindVideo, kindGIF:
	default:
		return nil, ErrMedia
	}
	if a.LocalPath != "" || (a.WA == nil && a.URL == "") {
		return nil, ErrMedia
	}
	if a.Kind == kindVideo && a.WA == nil && a.URL == a.PreviewURL && strings.HasPrefix(strings.ToLower(a.MimeType), "image/") {
		return nil, ErrMedia
	}
	return a, nil
}

func validMediaKeys(m *waMediaInfo) bool {
	if m == nil || len(m.Key) != 32 || len(m.SHA256) != 32 || len(m.EncSHA256) != 32 || bytes.Equal(m.SHA256, m.EncSHA256) {
		return false
	}
	switch m.GetMediaType() {
	case whatsmeow.MediaImage, whatsmeow.MediaAudio, whatsmeow.MediaVideo, whatsmeow.MediaDocument:
		return true
	default:
		return false
	}
}

func validEncryptedMedia(m *waMediaInfo) bool {
	if !validMediaKeys(m) {
		return false
	}
	u, err := url.ParseRequestURI(m.DirectPath)
	return err == nil && len(m.DirectPath) <= 15000 && !u.IsAbs() && u.Host == "" && strings.HasPrefix(u.Path, "/") && !strings.HasPrefix(u.Path, "//") && !strings.ContainsAny(m.DirectPath, "#\\\r\n")
}

type encryptedMedia interface {
	Download(context.Context, whatsmeow.DownloadableMessage) ([]byte, error)
	DownloadToFile(context.Context, whatsmeow.DownloadableMessage, whatsmeow.File) error
	Upload(context.Context, []byte, whatsmeow.MediaType) (whatsmeow.UploadResponse, error)
	UploadReader(context.Context, io.Reader, io.ReadWriteSeeker, whatsmeow.MediaType) (whatsmeow.UploadResponse, error)
}

func downloadEncrypted(ctx context.Context, wa encryptedMedia, m *waMediaInfo, file *os.File) ([]byte, error) {
	if !validEncryptedMedia(m) {
		return nil, ErrMedia
	}
	if file == nil {
		return wa.Download(ctx, m)
	}
	target := transfer.File{File: file, Context: ctx}
	if err := target.Truncate(0); err != nil {
		return nil, err
	}
	if _, err := target.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	if err := wa.DownloadToFile(context.WithValue(ctx, mediaToFile{}, true), m, target); err != nil {
		return nil, err
	}
	if _, err := target.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	digest := sha256.New()
	n, err := io.Copy(digest, target)
	if err != nil {
		return nil, err
	}
	if n == 0 || !bytes.Equal(digest.Sum(nil), m.SHA256) {
		return nil, ErrMedia
	}
	return nil, nil
}

func (c *Core) download(ctx context.Context, id, mid string, index int, token string, file *os.File) ([]byte, string, error) {
	if !c.embedded || !c.Visible(id) {
		return nil, "", ErrAccount
	}
	row := c.store.GetMessage(mid)
	a, err := checkedAttachment(row, id, index)
	if err != nil {
		return nil, "", err
	}
	if row.mediaSelection(index).token != token {
		return nil, "", ErrAccount
	}
	var data []byte
	if a.WA == nil {
		client := restrictedMediaHTTP()
		defer client.CloseIdleConnections()
		data, err = plainAttachment(ctx, client, a.URL, file)
	} else {
		wa, problem := c.requireE2EE()
		if problem != nil {
			return nil, "", problem
		}
		m := *a.WA
		data, err = downloadEncrypted(ctx, wa, &m, file)
		_, storage := errors.AsType[*os.PathError](err)
		if err != nil && !storage && m.Archive && m.ObjectID != "" && ctx.Err() == nil &&
			!errors.Is(err, ErrMediaLimit) && !errors.Is(err, ErrMediaHost) {
			clear(data)
			path, e := c.refreshHistoryMediaPath(ctx, row, a)
			m.DirectPath = path
			if e == nil {
				data, err = downloadEncrypted(ctx, wa, &m, file)
			}
		}
		if err == nil && file == nil && (len(m.SHA256) != 32 || sha256.Sum256(data) != [32]byte(m.SHA256)) {
			err = ErrMedia
		}
	}
	if err == nil && file == nil && (len(data) == 0 || len(data) > mediaBytes) {
		err = ErrMediaLimit
	}
	if err == nil {
		current := c.store.GetMessage(mid)
		if _, e := checkedAttachment(current, id, index); e != nil || !c.Visible(id) || current.mediaSelection(index).token != token {
			err = ErrMedia
		}
	}
	if err != nil || ctx.Err() != nil {
		clear(data)
		if ctx.Err() != nil {
			return nil, "", ctx.Err()
		}
		return nil, "", err
	}
	typ, _, e := mime.ParseMediaType(a.MimeType)
	if e != nil || len(typ) > 120 || !strings.Contains(typ, "/") {
		sample := data
		if file != nil {
			var header [512]byte
			defer clear(header[:])
			n, err := file.ReadAt(header[:], 0)
			if n == 0 || err != nil && !errors.Is(err, io.EOF) {
				return nil, "", ErrMedia
			}
			sample = header[:n]
		}
		typ = http.DetectContentType(sample)
	}
	return data, typ, nil
}

// Voice notes round up, music rounds down. Bound the raw duration before
// converting either Opus samples or LightSpeed milliseconds to seconds.
func audioSeconds(units, rate uint64, ptt bool) uint32 {
	if units == 0 || units > transfer.MaxMediaSeconds*rate {
		return 0
	}
	if ptt {
		return uint32((units-1)/rate) + 1
	}
	return max(1, uint32(units/rate))
}

func recordingSeconds(src io.Reader, ptt bool) uint32 {
	reader := bufio.NewReader(src)
	data, err := reader.Peek(47)
	if err != nil || data[5] != 2 || data[26] != 1 || data[27] < 19 || string(data[28:36]) != "OpusHead" || data[36] != 1 || data[37] < 1 || data[37] > 2 {
		return 0
	}
	serial := binary.LittleEndian.Uint32(data[14:])
	skip := uint64(binary.LittleEndian.Uint16(data[38:]))
	for page := uint32(0); ; page++ {
		data, err = reader.Peek(27)
		if err != nil || string(data[:4]) != "OggS" || data[4] != 0 || binary.LittleEndian.Uint32(data[14:]) != serial || binary.LittleEndian.Uint32(data[18:]) != page {
			return 0
		}
		size := 27 + int(data[26])
		data, err = reader.Peek(size)
		if err != nil {
			return 0
		}
		for _, n := range data[27:size] {
			size += int(n)
		}
		last := data[5]&4 != 0
		end := binary.LittleEndian.Uint64(data[6:])
		if _, err = reader.Discard(size); err != nil {
			return 0
		}
		if last {
			if _, err := reader.Peek(1); err != io.EOF || page < 2 || end <= skip {
				return 0
			}
			return audioSeconds(end-skip, 48000, ptt)
		}
	}
}

func prepareUpload(ctx context.Context, name, typ string, data []byte, recording string, file *os.File) (*mediaFile, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if len(data) > mediaBytes {
		return nil, ErrMediaLimit
	}
	if !utf8.ValidString(name) || len(name) > 240 || name == "" || name == "." || name == ".." || strings.ContainsAny(name, "/\\:\"") || strings.IndexFunc(name, unicode.IsControl) >= 0 {
		return nil, ErrMedia
	}
	canonical, _, err := mime.ParseMediaType(typ)
	if typ == "" {
		canonical = "application/octet-stream"
	} else if err != nil || !strings.Contains(canonical, "/") || len(canonical) > 120 || strings.ContainsAny(typ, "\r\n") {
		return nil, ErrMedia
	}
	f := &mediaFile{filename: name, mimeType: canonical, data: data, kind: kindForMime(canonical)}
	var source io.Reader = bytes.NewReader(data)
	if file != nil {
		info, err := file.Stat()
		if err != nil {
			return nil, err
		}
		if data != nil || !info.Mode().IsRegular() || info.Size() <= 0 {
			return nil, ErrMedia
		}
		f.stream = io.NewSectionReader(transfer.File{File: file, Context: ctx}, 0, info.Size())
		source = io.NewSectionReader(f.stream, 0, f.stream.Size())
	} else if len(data) == 0 {
		return nil, ErrMedia
	}
	if recording != "" {
		if recording != "voice" && recording != kindAudio {
			return nil, ErrMedia
		}
		f.ptt = recording == "voice"
		f.audioSeconds = recordingSeconds(source, f.ptt)
		if f.audioSeconds == 0 {
			return nil, ErrMedia
		}
		f.kind = kindAudio
		f.mimeType = "audio/ogg"
		if !f.ptt {
			f.mercuryKind = kindAudio
		}
	} else if f.kind == kindAudio {
		f.kind = kindFile
	} else if f.kind == kindImage || f.kind == kindGIF {
		cfg, _, err := image.DecodeConfig(source)
		if err != nil || cfg.Width <= 0 || cfg.Height <= 0 || cfg.Width > 32768 || cfg.Height > 32768 {
			f.kind = kindFile
		} else {
			f.width, f.height = cfg.Width, cfg.Height
		}
	}
	return f, nil
}

func prepareRecording(ctx context.Context, kind string, data []byte, file *os.File) (*mediaFile, error) {
	switch kind {
	case "":
		kind = "voice"
	case kindAudio:
	default:
		return nil, ErrMediaInput
	}
	// The upload name is fixed, never the original path or filename.
	f, err := prepareUpload(ctx, kind+".ogg", "audio/ogg", data, kind, file)
	if errors.Is(err, ErrMedia) || errors.Is(err, ErrMediaLimit) {
		return nil, ErrMediaInput
	}
	return f, err
}

func (c *Core) Upload(ctx context.Context, id, name, kind, caption string, data []byte, recording bool, file *os.File, trace *UploadTrace) (string, error) {
	if !c.embedded || !c.Visible(id) {
		return "", ErrAccount
	}
	t, err := c.thread(id)
	if err != nil {
		return "", err
	}
	owner := c.Owner()
	start := time.Now()
	var f *mediaFile
	if recording {
		if name != "" || caption != "" {
			return "", ErrMediaInput
		}
		f, err = prepareRecording(ctx, kind, data, file)
	} else {
		f, err = prepareSelection(ctx, name, kind, data, file, t.Type.IsWhatsApp())
	}
	if err == nil {
		err = f.setCaption(caption, t.Type.IsWhatsApp())
	}
	if trace != nil {
		trace.PrepareMS = sinceMS(start)
	}
	if err != nil {
		return "", err
	}
	if !c.mediaDestination(ctx, t, owner) {
		return "", ErrAccount
	}
	f.trace = trace
	if t.Type.IsWhatsApp() {
		return c.sendOneE2EEMedia(ctx, t, newOutgoing(), f)
	}
	return c.sendConfirmedFBMedia(ctx, t, owner, []*mediaFile{f}, trace)
}

func (c *Core) sendConfirmedFBMedia(ctx context.Context, t *threadRow, owner string, files []*mediaFile, trace *UploadTrace) (string, error) {
	key := c.fbThreadKey(t.ID)
	if owner == "" || key <= 0 || !t.Visible() || t.IsRequest() {
		return "", ErrAccount
	}
	out := newOutgoing()
	out.confirmed = make(chan string, 1)
	// A concurrent sync may have resolved the album's OTID before the
	// request itself failed. Only a verified confirmation can override it.
	if err := c.sendFBMedia(ctx, t, out, files, owner); err != nil && !errors.Is(err, ErrAlbumUncertain) {
		return "", err
	}
	start := time.Now()
	mid, err := c.confirmOutgoing(ctx, t, owner, key, out, nil, nil, nil)
	if trace != nil {
		trace.AckMS = sinceMS(start)
	}
	if len(files) > 1 && (err != nil || mid == "") {
		return "", ErrAlbumUncertain
	}
	return mid, err
}

func (c *Core) sendOneE2EEMedia(ctx context.Context, t *threadRow, out outgoing, f *mediaFile) (string, error) {
	e2ee, err := c.requireE2EE()
	if err != nil {
		return "", c.failPending(t.ID, out.pendingID, err)
	}
	owner := c.Owner()
	start := time.Now()
	content, stored, err := c.uploadE2EEMedia(ctx, e2ee, f, "0")
	if f.trace != nil {
		f.trace.UploadMS = sinceMS(start)
	}
	if err != nil {
		return "", c.failPending(t.ID, out.pendingID, err)
	}
	if c.embedded && (e2ee != c.e2eeClient() || !c.mediaDestination(ctx, t, owner)) {
		return "", ErrAccount
	}
	row := &messageRow{Text: f.caption, Attachments: []storedAttachment{stored}}
	start = time.Now()
	err = c.sendE2EE(ctx, t, out, content, nil, row)
	if f.trace != nil {
		f.trace.SendMS = sinceMS(start)
	}
	return row.ID, err
}

func (c *Core) mediaDestination(ctx context.Context, t *threadRow, owner string) bool {
	current := c.store.GetThread(t.ID)
	return ctx.Err() == nil && owner != "" && c.Owner() == owner && !c.Ended() &&
		current != nil && current.Visible() && !current.IsRequest() && current.Type == t.Type && current.FBKey == t.FBKey
}

func removeMediaTemp(file *os.File) {
	_ = file.Close()
	_ = os.Remove(file.Name())
}

func (f *mediaFile) uploadEncrypted(ctx context.Context, wa encryptedMedia, mediaType whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
	if err := ctx.Err(); err != nil {
		return whatsmeow.UploadResponse{}, err
	}
	if f.stream == nil {
		return wa.Upload(ctx, f.data, mediaType)
	}
	sealed, err := transfer.Temp()
	if err != nil {
		return whatsmeow.UploadResponse{}, err
	}
	defer removeMediaTemp(sealed)
	ctx = context.WithValue(ctx, mediaUploadSize{}, f.stream.Size())
	digest := sha256.New()
	uploaded, err := wa.UploadReader(ctx, io.TeeReader(f.stream, digest), transfer.File{File: sealed, Context: ctx}, mediaType)
	if ctx.Err() != nil {
		return whatsmeow.UploadResponse{}, ctx.Err()
	}
	if err == nil && (uploaded.FileLength != uint64(f.stream.Size()) || !bytes.Equal(uploaded.FileSHA256, digest.Sum(nil))) {
		return whatsmeow.UploadResponse{}, ErrMedia
	}
	return uploaded, err
}
