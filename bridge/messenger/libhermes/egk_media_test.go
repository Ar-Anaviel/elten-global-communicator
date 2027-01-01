// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"mime"
	"mime/multipart"
	"net/http"
	"os"
	"strings"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow"
)

type testMediaHandler func(*http.Request) (*http.Response, error)

func (f testMediaHandler) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestEGKMediaOrigins(t *testing.T) {
	client := restrictedMediaHTTP()
	count := 0
	client.Transport = limitedMediaTransport{testMediaHandler(func(req *http.Request) (*http.Response, error) {
		count++
		res := &http.Response{Request: req, StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("ok")), ContentLength: 2}
		if req.URL.Path == "/redirect" {
			res.StatusCode = 302
			res.Header.Set("Location", "https://example.invalid/")
		}
		if req.URL.Path == "/large" {
			res.ContentLength = encryptedBytes + 1
		}
		if req.URL.Path == "/gzip" {
			res.Header.Set("Content-Encoding", "gzip")
		}
		return res, nil
	})}
	for _, url := range []string{"http://scontent.xx.fbcdn.net/file", "https://scontent.xx.fbcdn.net.invalid/item", "https://evilfbcdn.net/item", "https://127.0.0.1/item", "file:///tmp/item", "https://cdn.fbsbx.com:444/file", "https://fbcdn.net@example.invalid/file", "https://a@fbcdn.net/file", "https://www.facebook.com/link", "https://rupload.facebook.com/item"} {
		if data, err := plainAttachment(t.Context(), client, url, nil); err == nil || data != nil {
			t.Fatalf("accepted %q", url)
		}
	}
	if count != 0 {
		t.Fatal("untrusted request reached transport")
	}
	for _, url := range []string{"https://scontent.xx.fbcdn.net/item", "https://cdn.fbsbx.com/item", "https://mmg.whatsapp.net/item"} {
		if data, err := plainAttachment(t.Context(), client, url, nil); err != nil || string(data) != "ok" {
			t.Fatalf("rejected %q", url)
		}
	}
	for _, part := range []string{"redirect", "large", "gzip"} {
		if data, err := plainAttachment(t.Context(), client, "https://cdn.fbsbx.com/"+part, nil); err == nil || data != nil {
			t.Fatalf("permitted %s", part)
		}
	}
	if count != 6 {
		t.Fatalf("unexpected request count %d", count)
	}
	body := func() io.Reader { return strings.NewReader("sealed") }
	if res, err := client.Post("https://rupload.facebook.com/wa-msgr/mms/ptt/token", "application/octet-stream", body()); err != nil {
		t.Fatal(err)
	} else {
		res.Body.Close()
	}
	if _, err := client.Post("https://rupload.facebook.com/login", "application/octet-stream", body()); err == nil || count != 7 {
		t.Fatal("unrestricted upload")
	}
}

func TestEGKMediaByteLimit(t *testing.T) {
	for _, size := range []int{mediaBytes, mediaBytes + 1} {
		client := restrictedMediaHTTP()
		client.Transport = limitedMediaTransport{testMediaHandler(func(req *http.Request) (*http.Response, error) {
			return &http.Response{Request: req, StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(bytes.NewReader(make([]byte, size))), ContentLength: -1}, nil
		})}
		data, err := plainAttachment(t.Context(), client, "https://cdn.fbsbx.com/file", nil)
		if size == mediaBytes && (len(data) != size || err != nil) {
			t.Fatal("rejected exact size")
		}
		if size > mediaBytes && (data != nil || !errors.Is(err, ErrMediaLimit)) {
			t.Fatal("overflow")
		}
	}
	b := limitedMediaBody{io.NopCloser(strings.NewReader("123456")), 5}
	if _, err := io.ReadAll(&b); !errors.Is(err, ErrMediaLimit) {
		t.Fatal("unchecked ciphertext length")
	}
}

func TestMediaTransferStreamsVideo(t *testing.T) {
	payload := bytes.Repeat([]byte{0x41, 0x42, 0x43}, (mediaBytes>>1)+1)
	size := int64(len(payload))
	client := restrictedMediaHTTP()
	client.Transport = limitedMediaTransport{testMediaHandler(func(req *http.Request) (*http.Response, error) {
		res := &http.Response{Request: req, StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(bytes.NewReader(payload)), ContentLength: size}
		switch req.URL.Path {
		case "/chunked":
			res.ContentLength = -1
		case "/truncated":
			res.ContentLength++
		case "/compressed":
			res.Header.Set("Content-Encoding", "gzip")
		}
		return res, nil
	})}
	for _, path := range []string{"/file", "/chunked", "/compressed", "/truncated"} {
		file := mediaTestFile(t, nil)
		inline, err := plainAttachment(t.Context(), client, "https://cdn.fbsbx.com"+path, file)
		if path == "/compressed" || path == "/truncated" {
			if err == nil {
				t.Fatal("bad transfer accepted", path)
			}
			continue
		}
		if err != nil || inline != nil {
			t.Fatal("video was not written directly to disk", err)
		}
		video := apiAttachment{Kind: kindVideo, Width: 1920, Height: 1080}
		f, err := forwardedFile(t.Context(), video, "video/mp4", file)
		if err != nil || f.stream == nil || f.stream.Size() != size || f.data != nil || f.kind != kindVideo || f.attachment("0").LocalPath != "" {
			t.Fatal("invalid forwarded video metadata", err)
		}
		content, err := e2eeMediaContent(f, whatsmeow.MediaVideo, whatsmeow.UploadResponse{FileLength: uint64(size)})
		if err != nil {
			t.Fatal(err)
		}
		videoMessage, err := content.GetVideoMessage().Decode()
		if err != nil || videoMessage.GetIntegral().GetTransport().GetAncillary().GetFileLength() != uint64(size) ||
			videoMessage.GetAncillary().GetWidth() != 1920 || videoMessage.GetAncillary().GetHeight() != 1080 {
			t.Fatal("missing video size or dimensions", err)
		}
		first := make([]byte, 3)
		if _, err := io.ReadFull(f.stream, first); err != nil || !bytes.Equal(first, payload[:3]) {
			t.Fatal("stream did not rewind after download")
		}
	}
}

func TestEncryptedMediaTransferLimit(t *testing.T) {
	const size = int64(9<<20) + 1
	const wire = size - size%16 + 26
	var count int
	tr := limitedMediaTransport{testMediaHandler(func(req *http.Request) (*http.Response, error) {
		count++
		return &http.Response{Request: req, StatusCode: 200, Body: http.NoBody, ContentLength: 1 << 20}, nil
	})}
	const url = "https://rupload.facebook.com/wa-msgr/mms/video/token"
	try := func(ctx context.Context, n int64) error {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, http.NoBody)
		if err != nil {
			t.Fatal(err)
		}
		req.ContentLength = n
		_, err = tr.RoundTrip(req)
		return err
	}
	ctx := context.WithValue(t.Context(), mediaUploadSize{}, size)
	if !errors.Is(try(t.Context(), wire), ErrMedia) || !errors.Is(try(ctx, wire+1), ErrMedia) || count != 0 {
		t.Fatal("unapproved media transfer")
	}
	if !errors.Is(try(ctx, wire), ErrMediaLimit) || count != 1 {
		t.Fatal("large encrypted upload or response protection failed")
	}
}

type testFileClient struct {
	*whatsmeow.Client
	payload []byte
	cancel  context.CancelFunc
	badHash bool
}

func (wa testFileClient) DownloadToFile(ctx context.Context, m whatsmeow.DownloadableMessage, dst whatsmeow.File) error {
	if ctx.Value(mediaToFile{}) != true {
		return errors.New("missing streaming download permission")
	}
	if wa.cancel != nil {
		wa.cancel()
	}
	_, err := dst.Write(wa.payload)
	return err
}

func (wa testFileClient) UploadReader(ctx context.Context, src io.Reader, scratch io.ReadWriteSeeker, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
	if ctx.Value(mediaUploadSize{}) != int64(len(wa.payload)) || kind != whatsmeow.MediaVideo {
		return whatsmeow.UploadResponse{}, errors.New("wrong upload type or size")
	}
	if wa.cancel != nil {
		wa.cancel()
	}
	digest := sha256.New()
	n, err := io.Copy(io.MultiWriter(digest, scratch), src)
	sum := digest.Sum(nil)
	if wa.badHash {
		sum[0] ^= 1
	}
	return whatsmeow.UploadResponse{FileLength: uint64(n), FileSHA256: sum}, err
}

func TestEncryptedFileTransfer(t *testing.T) {
	temp := t.TempDir()
	for _, name := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(name, temp)
	}
	checkCleanup := func() {
		t.Helper()
		if entries, err := os.ReadDir(temp); err != nil || len(entries) != 0 {
			t.Fatal("temporary upload was not removed", err)
		}
	}
	payload := bytes.Repeat([]byte{7}, mediaBytes+123)
	digest := sha256.Sum256(payload)
	info := &waMediaInfo{DirectPath: "/media/file", MediaType: string(whatsmeow.MediaVideo),
		Key: make([]byte, 32), SHA256: digest[:], EncSHA256: make([]byte, 32)}
	file := mediaTestFile(t, []byte("stale"))
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	if _, err := downloadEncrypted(ctx, testFileClient{payload: payload, cancel: cancel}, info, file); !errors.Is(err, context.Canceled) {
		t.Fatal("ignored download cancellation", err)
	}
	if _, err := downloadEncrypted(t.Context(), testFileClient{payload: payload[1:]}, info, file); !errors.Is(err, ErrMedia) {
		t.Fatal("ignored wrong attachment digest")
	}
	if data, err := downloadEncrypted(t.Context(), testFileClient{payload: payload}, info, file); err != nil || data != nil {
		t.Fatal("encrypted file download", err)
	}
	for _, mode := range []string{"cancel", "invalid digest", "ok"} {
		ctx, cancel := context.WithCancel(t.Context())
		f, err := prepareUpload(ctx, "film.mp4", "video/mp4", nil, "", file)
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		wa := testFileClient{payload: payload, badHash: mode == "invalid digest"}
		if mode == "cancel" {
			wa.cancel = cancel
		}
		uploaded, err := f.uploadEncrypted(ctx, wa, whatsmeow.MediaVideo)
		cancel()
		checkCleanup()
		switch mode {
		case "cancel":
			if !errors.Is(err, context.Canceled) {
				t.Fatal("ignored upload cancellation", err)
			}
		case "invalid digest":
			if !errors.Is(err, ErrMedia) {
				t.Fatal("ignored invalid upload digest", err)
			}
		case "ok":
			if err != nil || int(uploaded.FileLength) != len(payload) || !bytes.Equal(uploaded.FileSHA256, digest[:]) {
				t.Fatal("wrong encrypted video upload", err)
			}
		}
	}
}

func TestLargeMercuryFile(t *testing.T) {
	const size = (7 << 20) + 33
	source := mediaTestFile(t, []byte("hello"))
	if err := source.Truncate(size); err != nil {
		t.Fatal(err)
	}
	f, err := prepareUpload(t.Context(), "film.mp4", "video/mp4", nil, "", source)
	if err != nil || f.kind != kindVideo || f.filename != "film.mp4" || f.data != nil {
		t.Fatal("invalid document", err)
	}
	const caption = "caption must not reach the upload endpoint"
	if err := f.setCaption(caption, false); err != nil {
		t.Fatal(err)
	}
	calls := 0
	client := &http.Client{Transport: testMediaHandler(func(req *http.Request) (*http.Response, error) {
		calls++
		if req.URL.String() != mercuryURL+"demo" || req.Method != http.MethodPost || req.ContentLength <= size {
			t.Fatal("invalid Mercury request")
		}
		for _, values := range req.Header {
			if strings.Contains(strings.Join(values, " "), caption) {
				t.Fatal("private caption leaked into an upload header")
			}
		}
		_, params, err := mime.ParseMediaType(req.Header.Get("Content-Type"))
		if err != nil {
			t.Fatal(err)
		}
		parts := multipart.NewReader(req.Body, params["boundary"])
		part, err := parts.NextPart()
		if err != nil || part.FormName() != "farr" || part.FileName() != f.filename || part.Header.Get("Content-Type") != f.mimeType {
			t.Fatal("invalid multipart body", err)
		}
		prefix := make([]byte, 5)
		if _, err := io.ReadFull(part, prefix); err != nil || string(prefix) != "hello" {
			t.Fatal("lost file header")
		}
		if n, err := io.Copy(io.Discard, part); err != nil || n != size-5 {
			t.Fatal("incorrect video size", err)
		}
		if _, err := parts.NextPart(); err != io.EOF {
			t.Fatal("unexpected multipart field")
		}
		return &http.Response{Request: req, StatusCode: 200, Body: io.NopCloser(strings.NewReader(`for (;;);{"payload":{"metadata":{"0":{"video_id":"42"}}}}`))}, nil
	})}
	headers := http.Header{"Cookie": {"synthetic"}}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := sendMercuryFile(ctx, client, headers, "demo", f); err == nil || calls != 0 {
		t.Fatal("sent a cancelled upload")
	}
	if id, err := sendMercuryFile(t.Context(), client, headers, "demo", f); err != nil || id != 42 || calls != 1 {
		t.Fatal("streaming upload failed", err)
	}
	if id, err := mercuryAttachmentID([]byte(`{"payload":{"metadata":[{"image_id":17}]}}`), kindImage); err != nil || id != 17 {
		t.Fatal("image upload failed", err)
	}
	for _, raw := range []string{`{}`, `null`, `{"payload":{"metadata":[]}}`, `{"error":1,"payload":{"metadata":[{"image_id":17}]}}`,
		`{"payload":{"metadata":[{"file_id":1},{"file_id":2}]}}`, `{"payload":{"metadata":{"1":{"video_id":9}}}}`} {
		if _, err := mercuryAttachmentID([]byte(raw), ""); err == nil {
			t.Fatal("accepted ambiguous upload response")
		}
	}
}

func TestEGKMediaSelection(t *testing.T) {
	m := &messageRow{ID: "one", ThreadID: "chat", Attachments: []storedAttachment{
		{apiAttachment: apiAttachment{Kind: kindLink, URL: "https://cdn.fbsbx.com/file"}},
		{apiAttachment: apiAttachment{Kind: kindImage, URL: "https://cdn.fbsbx.com/photo"}},
		{apiAttachment: apiAttachment{Kind: kindFile, URL: "https://cdn.fbsbx.com/file", LocalPath: "other"}},
	}}
	if _, err := checkedAttachment(m, "chat", 1); err != nil {
		t.Fatal(err)
	}
	for _, index := range []int{-1, 0, 2, 3} {
		if _, err := checkedAttachment(m, "chat", index); err == nil {
			t.Fatalf("accepted index %d", index)
		}
	}
	if _, err := checkedAttachment(m, "other", 1); err == nil {
		t.Fatal("wrong thread")
	}
	m.IsUnsent = true
	if _, err := checkedAttachment(m, "chat", 1); err == nil {
		t.Fatal("unsent message")
	}
	meta := &waMediaInfo{DirectPath: "/v/media?token=a", Key: make([]byte, 32), SHA256: make([]byte, 32), EncSHA256: bytes.Repeat([]byte{1}, 32), MediaType: string(whatsmeow.MediaAudio)}
	if !validEncryptedMedia(meta) {
		t.Fatal("valid encrypted media")
	}
	for _, s := range []string{"//host.invalid/path", "/%2Fhost.invalid/path", "https://cdn.fbsbx.com/path", "/file#fragment"} {
		copy := *meta
		copy.DirectPath = s
		if validEncryptedMedia(&copy) {
			t.Fatal("unsafe direct path")
		}
	}
	meta.EncSHA256 = meta.SHA256
	if validEncryptedMedia(meta) {
		t.Fatal("downgrade to plain media")
	}
}

func TestNativeVideoNames(t *testing.T) {
	for _, sample := range []struct {
		name, mime, want string
	}{
		{"", "video/3gpp", "Messenger.3gp"},
		{"", "VIDEO/QuickTime; codecs=avc1", "Messenger.mov"},
		{"", "video/unregistered", "Messenger.video"},
		{"", "", "Messenger.video"},
		{"film.MKV", "", "film.MKV"},
		{"film.mpg", "video/mpeg", "film.mpg"},
		{"film.exe", "video/webm", "Messenger.webm"},
		{"film.pdf", "", "Messenger.video"},
		{"film.mp4", "video/3gpp", "Messenger.3gp"},
		{"../film.3gp", "video/3gpp", "Messenger.3gp"},
		{"NUL.mov", "video/quicktime", "Messenger.mov"},
		{"film\u202e.mov", "video/quicktime", "Messenger.mov"},
		{"film.mp4", "video/mp4", "film.mp4"},
	} {
		a := apiAttachment{Kind: kindVideo, Filename: sample.name, MimeType: sample.mime}
		if name := a.mediaName(); name != sample.want {
			t.Errorf("video %q %q: got %q, want %q", sample.name, sample.mime, name, sample.want)
		}
	}
	document := apiAttachment{Kind: kindFile, Filename: "file.bin", MimeType: "video/3gpp"}
	if mediaKind(document) != "document" || document.mediaName() != "file.bin" || (mediaSelection{}).downloadName(document.MimeType) != "Messenger.bin" {
		t.Fatal("document entered the native video path")
	}
	gif := apiAttachment{Kind: kindGIF, MimeType: "image/gif", Filename: "image.gif"}
	if gif.mediaName() != "image.gif" {
		t.Fatal("still GIF treated as a video")
	}
	gif.MimeType = "video/webm"
	if gif.mediaName() != "Messenger.webm" {
		t.Fatal("video animation lost its extension")
	}
}

func TestNativeVideoSelection(t *testing.T) {
	c := rowFixture(t)
	c.storeFBMessage(&table.WrappedMessage{
		LSInsertMessage: &table.LSInsertMessage{MessageId: "videos", ThreadKey: 20, SenderId: 20, TimestampMs: 15000},
		Attachments: []*table.LSInsertAttachment{
			{AttachmentFbid: "movie", AttachmentType: table.AttachmentTypeVideo, AttachmentIndex: 0,
				PlayableUrl: "https://cdn.fbsbx.com/film", PlayableUrlMimeType: "video/3gpp", Filename: "film.exe"},
			{AttachmentFbid: "thumbnail", AttachmentType: table.AttachmentTypeVideo, AttachmentIndex: 1,
				PreviewUrl: "https://cdn.fbsbx.com/preview", PreviewUrlMimeType: "image/jpeg"},
		},
	}, newChangeSet())
	msg, _, _, err := c.MessageDetails("20", "videos")
	if err != nil || msg["media"].(Fields)["name"] != "Messenger.3gp" {
		t.Fatal("missing video in plain message", err)
	}
	parts := msg["attachments"].([]Fields)
	if msg["media_token"] != nil || len(parts) != 2 || parts[0]["name"] != "Messenger.3gp" || parts[0]["kind"] != "video" ||
		parts[0]["downloadable"] != true || parts[1]["downloadable"] != false {
		t.Fatal("album projection or preview handling")
	}
	selected, err := c.selectMedia("20", "videos", parts[0]["token"].(string))
	if err != nil || selected.downloadName("video/3gpp") != "Messenger.3gp" {
		t.Fatal("wrong video download name", err)
	}
	if _, err := c.selectMedia("20", "videos", parts[1]["token"].(string)); !errors.Is(err, ErrAccount) {
		t.Fatal("preview-only image offered as a playable video")
	}
}

func TestEncryptedQuickTimeVideo(t *testing.T) {
	c := rowFixture(t)
	f := &mediaFile{kind: kindVideo, mimeType: "video/quicktime", width: 640, height: 480}
	content, err := e2eeMediaContent(f, whatsmeow.MediaVideo, whatsmeow.UploadResponse{
		DirectPath: "/media/video", FileLength: mediaBytes + 1, MediaKey: bytes.Repeat([]byte{1}, 32),
		FileSHA256: bytes.Repeat([]byte{2}, 32), FileEncSHA256: bytes.Repeat([]byte{3}, 32),
	})
	if err != nil {
		t.Fatal(err)
	}
	event := fbConsumerMessage(content)
	setLinkInfo(event, "movie", 22000)
	c.storeFBMessageEvent(event, false)
	msg, _, _, err := c.MessageDetails("20", "movie")
	if err != nil || msg["downloadable"] != true || msg["media"].(Fields)["kind"] != "video" || msg["media"].(Fields)["name"] != "Messenger.mov" {
		t.Fatal("QuickTime video not recognised", err)
	}
	selection, err := c.selectMedia("20", "movie", "")
	if err != nil || selection.downloadName("video/quicktime") != "Messenger.mov" {
		t.Fatal("lost QuickTime download name", err)
	}
	if _, err := c.selectMedia("90", "movie", ""); !errors.Is(err, ErrAccount) {
		t.Fatal("cross-thread video selection")
	}
}

func mockVoice() []byte {
	var out []byte
	for i, payload := range [][]byte{append([]byte("OpusHead\x01\x01"), make([]byte, 9)...), []byte("OpusTags"), {1, 2}} {
		page := make([]byte, 28)
		copy(page, []byte("OggS"))
		if i == 0 {
			page[5] = 2
		}
		if i == 2 {
			page[5] = 4
			binary.LittleEndian.PutUint64(page[6:], 48000*4)
		}
		binary.LittleEndian.PutUint32(page[18:], uint32(i))
		page[26] = 1
		page[27] = byte(len(payload))
		out = append(out, page...)
		out = append(out, payload...)
	}
	return out
}

func mediaTestFile(t *testing.T, data []byte) *os.File {
	t.Helper()
	file, err := os.CreateTemp(t.TempDir(), "media-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = file.Close() })
	if _, err := file.Write(data); err != nil {
		t.Fatal(err)
	}
	return file
}

func TestEGKRecordingDurationBounds(t *testing.T) {
	for _, ptt := range []bool{false, true} {
		data := mockVoice()
		last := bytes.LastIndex(data, []byte("OggS"))
		for _, seconds := range []uint64{901, 3601, 86401, 604801, math.MaxInt32} {
			binary.LittleEndian.PutUint64(data[last+6:], seconds*48000)
			if got := recordingSeconds(bytes.NewReader(data), ptt); uint64(got) != seconds {
				t.Fatal("wrong Opus duration", seconds, got)
			}
			if got := audioSeconds(seconds*1000, 1000, ptt); uint64(got) != seconds {
				t.Fatal("wrong LightSpeed duration", seconds, got)
			}
		}
		for _, samples := range []uint64{0, math.MaxInt32*48000 + 1, math.MaxUint64} {
			binary.LittleEndian.PutUint64(data[last+6:], samples)
			if recordingSeconds(bytes.NewReader(data), ptt) != 0 {
				t.Fatal("invalid duration", samples)
			}
		}
	}
	if (apiAttachment{Kind: kindAudio, AudioSeconds: math.MaxUint32}).audioDuration() != 0 {
		t.Fatal("out-of-range attachment duration")
	}
}

func TestEGKRecordingPresentation(t *testing.T) {
	for _, tt := range []struct {
		request, kind, name string
		ptt                 bool
		base, seconds       int
	}{
		{"", "voice", "voice.ogg", true, 57, 58},
		{"audio", "audio", "audio.ogg", false, 57, 57},
		{"", "voice", "voice.ogg", true, 604801, 604802},
		{"audio", "audio", "audio.ogg", false, 604801, 604801},
	} {
		t.Run(tt.kind, func(t *testing.T) {
			data := mockVoice()
			data[37] = 2
			last := bytes.LastIndex(data, []byte("OggS"))
			binary.LittleEndian.PutUint64(data[last+6:], uint64(tt.base)*48000+19200)
			f, err := prepareRecording(t.Context(), tt.request, data, nil)
			if err != nil {
				t.Fatal(err)
			}
			upload := f.mercuryUpload()
			if upload.Filename != tt.name || upload.IsVoiceClip != tt.ptt || upload.MimeType != "audio/ogg" || !bytes.Equal(upload.MediaData, data) {
				t.Fatal("wrong Mercury recording")
			}
			if !tt.ptt {
				if _, err := mercuryAttachmentID([]byte(`{"payload":{"metadata":[{"file_id":12}]}}`), f.mercuryKind); !errors.Is(err, ErrMediaKind) {
					t.Fatal("accepted a document instead of audio")
				}
				if id, err := mercuryAttachmentID([]byte(`{"payload":{"metadata":[{"audio_id":12}]}}`), f.mercuryKind); err != nil || id != 12 {
					t.Fatal("audio ID rejected")
				}
			}
			c := rowFixture(t)
			c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
			content, local, err := c.uploadE2EEMedia(t.Context(), selectionUpload{kind: whatsmeow.MediaAudio, data: data}, f, "0")
			if err != nil || content.GetAudioMessage() == nil || content.GetAudioMessage().PTT == nil || content.GetAudioMessage().GetPTT() != tt.ptt {
				t.Fatal("wrong encrypted recording", err)
			}
			sent := &messageRow{ID: "sent", ThreadID: "20", SenderID: c.Owner(), Timestamp: 20000, Attachments: []storedAttachment{local}}
			if err := c.store.PutMessage(sent); err != nil {
				t.Fatal(err)
			}
			event := fbConsumerMessage(content)
			setLinkInfo(event, "received", 22000)
			c.storeFBMessageEvent(event, false)
			for _, mid := range []string{"sent", "received"} {
				msg, _, _, err := c.MessageDetails("20", mid)
				if err != nil || msg["downloadable"] != true || (msg["voice"] == true) != tt.ptt || msg["media_token"] == nil {
					t.Fatal("lost recording type or download", mid, err)
				}
				media := msg["media"].(Fields)
				if media["kind"] != tt.kind || media["seconds"] != tt.seconds || tt.ptt && msg["duration"] != tt.seconds {
					t.Fatal("lost recording metadata", mid, media)
				}
				if selection, err := c.selectMedia("20", mid, msg["media_token"].(string)); err != nil || selection.downloadName("audio/ogg") != "Messenger.ogg" {
					t.Fatal("lost selection or download extension", err)
				}
			}
			a := c.store.GetMessage("received").Attachments[0]
			saved := mediaTestFile(t, nil)
			if _, err := downloadEncrypted(t.Context(), testFileClient{payload: data}, a.WA, saved); err != nil {
				t.Fatal("cannot save the recording", err)
			}
			again, err := forwardedFile(t.Context(), a.apiAttachment, "audio/ogg", saved)
			if err != nil || again.kind != kindAudio || again.ptt != tt.ptt || int(again.audioSeconds) != tt.seconds {
				t.Fatal("forwarding changed recording type", err)
			}
		})
	}
	for _, bad := range []string{"", "audio", "video"} {
		if _, err := prepareRecording(t.Context(), bad, []byte("not Opus"), nil); !errors.Is(err, ErrMediaInput) {
			t.Fatal("accepted invalid recording")
		}
	}
}

func TestEGKLargeRecording(t *testing.T) {
	data := mockVoice()
	offset := bytes.LastIndex(data, []byte("OggS"))
	last := bytes.Clone(data[offset:])
	data = data[:offset]
	page := make([]byte, 28+240)
	copy(page, "OggS")
	page[26], page[27] = 1, 240
	index := uint32(2)
	for len(data) <= mediaBytes {
		binary.LittleEndian.PutUint32(page[18:], index)
		data = append(data, page...)
		index++
	}
	binary.LittleEndian.PutUint32(last[18:], index)
	binary.LittleEndian.PutUint64(last[6:], 3601*48000)
	data = append(data, last...)
	if _, err := prepareRecording(t.Context(), "", data, nil); !errors.Is(err, ErrMediaInput) {
		t.Fatal("accepted oversized inline frame")
	}
	for _, kind := range []string{"", "audio"} {
		f, err := prepareRecording(t.Context(), kind, nil, mediaTestFile(t, data))
		if err != nil || f.stream == nil || f.stream.Size() != int64(len(data)) || f.ptt != (kind == "") || f.audioSeconds != 3601 {
			t.Fatal("large recording transfer", err)
		}
		client := &http.Client{Transport: testMediaHandler(func(req *http.Request) (*http.Response, error) {
			parts, err := req.MultipartReader()
			if err != nil {
				t.Fatal(err)
			}
			if f.ptt {
				flag, err := parts.NextPart()
				if err != nil || flag.FormName() != "voice_clip" {
					t.Fatal("lost voice flag")
				}
				if value, err := io.ReadAll(flag); err != nil || string(value) != "true" {
					t.Fatal("invalid voice flag")
				}
			}
			part, err := parts.NextPart()
			if err != nil || part.FormName() != "farr" || part.FileName() != f.filename {
				t.Fatal("wrong Mercury file")
			}
			hash := sha256.New()
			if n, err := io.Copy(hash, part); err != nil || n != int64(len(data)) || sha256.Sum256(data) != [32]byte(hash.Sum(nil)) {
				t.Fatal("wrong Mercury payload")
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"payload":{"metadata":[{"audio_id":42}]}}`))}, nil
		})}
		if id, err := sendMercuryFile(t.Context(), client, http.Header{"Cookie": {"synthetic"}}, "demo", f); err != nil || id != 42 {
			t.Fatal("streaming audio upload failed", err)
		}
		if _, err := prepareRecording(t.Context(), kind, nil, mediaTestFile(t, data[:len(data)-1])); !errors.Is(err, ErrMediaInput) {
			t.Fatal("accepted truncated recording")
		}
	}
}

func TestEGKMercuryAudioHistory(t *testing.T) {
	c := rowFixture(t)
	c.storeFBMessage(&table.WrappedMessage{
		LSInsertMessage: &table.LSInsertMessage{MessageId: "recordings", ThreadKey: 20, SenderId: 20, TimestampMs: 15000},
		BlobAttachments: []*table.LSInsertBlobAttachment{
			{AttachmentFbid: "audio", AttachmentType: table.AttachmentTypeAudio, Filename: "audio.ogg", PlayableDurationMs: 57400,
				PlayableUrl: "https://cdn.fbsbx.com/track", PlayableUrlMimeType: "audio/ogg", WaveformData: "present"},
		},
		Attachments: []*table.LSInsertAttachment{
			{AttachmentFbid: "voice", AttachmentType: table.AttachmentTypeAudio, Filename: "voice.ogg", PlayableDurationMs: 57400,
				PlayableUrl: "https://cdn.fbsbx.com/clip", PlayableUrlMimeType: "audio/ogg", AttachmentIndex: 1},
		},
	}, newChangeSet())
	msg, _, _, err := c.MessageDetails("20", "recordings")
	if err != nil || msg["downloadable"] != true || msg["media"].(Fields)["kind"] != "audio" {
		t.Fatal("missing Mercury recording", err)
	}
	parts := msg["attachments"].([]Fields)
	if len(parts) != 2 || parts[0]["kind"] != "audio" || parts[0]["seconds"] != 57 || parts[1]["kind"] != "voice" || parts[1]["seconds"] != 58 {
		t.Fatal("lost Mercury metadata")
	}
	for _, part := range parts {
		if _, err := c.selectMedia("20", "recordings", part["token"].(string)); err != nil {
			t.Fatal("not downloadable", err)
		}
	}
	data := mockVoice()
	client := restrictedMediaHTTP()
	client.Transport = limitedMediaTransport{testMediaHandler(func(req *http.Request) (*http.Response, error) {
		if req.URL.Path != "/track" {
			t.Fatal("selected a different recording")
		}
		return &http.Response{Request: req, StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(bytes.NewReader(data)), ContentLength: int64(len(data))}, nil
	})}
	got, err := plainAttachment(t.Context(), client, c.store.GetMessage("recordings").Attachments[0].URL, nil)
	if err != nil || !bytes.Equal(got, data) {
		t.Fatal("wrong Mercury recording", err)
	}
}

func TestEGKMediaVoiceAndDocument(t *testing.T) {
	data := mockVoice()
	f, err := prepareUpload(t.Context(), "voice.ogg", "audio/ogg", data, "voice", nil)
	if err != nil || f.audioSeconds != 4 || f.path != "" || f.kind != kindAudio {
		t.Fatal("voice format")
	}
	content, err := e2eeMediaContent(f, whatsmeow.MediaAudio, whatsmeow.UploadResponse{DirectPath: "/demo"})
	if err != nil || !content.GetAudioMessage().GetPTT() {
		t.Fatal("missing PTT flag")
	}
	v, err := content.GetAudioMessage().Decode()
	if err != nil || v.GetAncillary().GetSeconds() != 4 || v.GetIntegral().GetTransport().GetAncillary().GetMimetype() != "audio/ogg" {
		t.Fatal("missing voice metadata")
	}
	if f, err = prepareUpload(t.Context(), "załącznik.ogg", "audio/ogg", data, "", nil); err != nil || f.kind != kindFile || f.audioSeconds != 0 || f.attachment("0").LocalPath != "" {
		t.Fatal("ordinary file became a voice message")
	}
	for _, name := range []string{"../photo.jpg", "dir\\file", "a:b", "bad\nname", "..", ""} {
		if _, err := prepareUpload(t.Context(), name, "audio/ogg", data, "voice", nil); err == nil {
			t.Fatal("unsafe name")
		}
	}
	if _, err := prepareUpload(t.Context(), "file", "image/jpeg\r\nX-Test: z", data, "", nil); err == nil {
		t.Fatal("unsafe mime type")
	}
	if _, err := prepareUpload(t.Context(), "file", "text/plain", make([]byte, mediaBytes+1), "", nil); !errors.Is(err, ErrMediaLimit) {
		t.Fatal("oversized file")
	}
	for i := range data {
		if recordingSeconds(bytes.NewReader(data[:i]), true) != 0 {
			t.Fatal("accepted truncated capture")
		}
	}
	c := &Core{embedded: true}
	if _, err := c.downloadMedia(t.Context(), "a", "b"); err == nil {
		t.Fatal("disk download available")
	}
	if err := c.sendMedia(t.Context(), "a", []string{"test"}); err == nil {
		t.Fatal("disk upload available")
	}
}
