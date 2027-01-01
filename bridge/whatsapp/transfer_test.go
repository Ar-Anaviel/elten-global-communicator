package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

const transferFixture = "0123456789abcdef0123456789abcdef"

func TestTransferProtocol(t *testing.T) {
	server := &server{}
	for _, line := range []string{
		`{"op":"download","chat":"fixture","id":"a","transfer":"` + transferFixture + `"}`,
		`{"op":"voice","chat":"fixture","id":"a","transfer":"` + transferFixture + `"}`,
		`{"op":"send_voice","chat":"fixture","seconds":3,"transfer":"` + transferFixture + `"}`,
		`{"op":"send_voice","chat":"fixture","seconds":3,"media_kind":"audio","transfer":"` + transferFixture + `"}`,
		`{"op":"document","chat":"fixture","name":"video.mp4","transfer":"` + transferFixture + `"}`,
	} {
		r, ok := parseRequest([]byte(line))
		if !ok || server.execute(r)["error"] != "offline" {
			t.Fatal("transfer rejected before account check")
		}
		for _, invalid := range []string{"../name", "C:\\file", strings.ToUpper(transferFixture), transferFixture + "a", transferFixture[1:]} {
			req, valid := parseRequest([]byte(strings.Replace(line, transferFixture, invalid, 1)))
			if valid && server.execute(req)["error"] != "format" {
				t.Fatal("accepted invalid token")
			}
		}
		if _, ok := parseRequest([]byte(line + strings.Repeat(" ", normalFrameLimit))); ok {
			t.Fatal("oversized file control frame")
		}
	}
	data := documentBytes("body")
	forward := request{Op: "forward", Chat: "fixture", Target: "next", ID: "a", Transfer: transferFixture, ForwardToken: transferFixture}
	if server.execute(forward)["error"] != "offline" {
		t.Fatal("file forwarding rejected before account check")
	}
	for _, r := range []request{
		{Op: "forward", Chat: "fixture", Target: "next", ID: "a", Text: "text", Transfer: transferFixture},
		{Op: "document", Chat: "fixture", Name: "clip.mp4", Transfer: transferFixture, Data: &data},
		{Op: "document", Chat: "fixture", Name: "clip.exe", Transfer: transferFixture},
		{Op: "download", Chat: "fixture", ID: "a", Transfer: transferFixture, Data: &data},
		{Op: "download", Chat: "fixture", ID: "a", Transfer: transferFixture, Name: "a.txt"},
		{Op: "voice", Chat: "fixture", ID: "a", Transfer: transferFixture, Value: new(true)},
		{Op: "send_voice", Chat: "fixture", Seconds: 3, Transfer: transferFixture, Data: &data},
		{Op: "hello", Transfer: transferFixture},
	} {
		if server.execute(r)["error"] != "format" {
			t.Fatal("wrong operation, format or mixed payload")
		}
	}
}

func TestLargeVideoHistory(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	peer := types.NewJID("5678", types.DefaultUserServer)
	event := sampleEvent(peer, "film", 100)
	v := &waE2E.VideoMessage{
		DirectPath: new(samplePath), Mimetype: new("video/3gpp"), FileLength: new(uint64(2 << 30)),
		MediaKey: bytes.Repeat([]byte{1}, 32), FileSHA256: bytes.Repeat([]byte{2}, 32), FileEncSHA256: bytes.Repeat([]byte{3}, 32),
	}
	event.Message = &waE2E.Message{VideoMessage: v}
	s.incoming(event)
	s.book, _ = historyCycle(t, &s.book)
	thread := s.book.lookup(peer)
	entry := thread.byID[event.Info.ID]
	if entry.download == nil || entry.download.name != "attachment.3gp" || entry.download.mime != "video/3gpp" ||
		entry.download.wire != (2<<30)+26 || !entry.canRequestMedia() ||
		!s.canDownloadMedia(thread, entry) || !s.canForward(thread, entry) {
		t.Fatal("lost file in history")
	}
	req := request{Op: "download", Chat: thread.ID, ID: entry.ID}
	if s.downloadAttachment(t.Context(), thread, req, nil)["error"] != "unavailable" {
		t.Fatal("attempt to transfer a large file through JSON")
	}
	v.ViewOnce = new(true)
	if decode(event) != nil {
		t.Fatal("offered protected video")
	}
	v.ViewOnce = nil
	v.Mimetype = new("application/octet-stream")
	if decode(event).download != nil {
		t.Fatal("accepted an unsupported video type")
	}
	if mediaWireSize(0) != 0 || mediaWireSize(1<<53) != 0 || mediaWireSize(^uint64(0)) != 0 {
		t.Fatal("unsupported file length")
	}
}

func TestNativeVideoTypes(t *testing.T) {
	peer := types.NewJID("5678", types.DefaultUserServer)
	for _, spec := range []struct {
		contentType, mime, name string
	}{
		{"video/mp4", "video/mp4", "attachment.mp4"},
		{"VIDEO/3GPP; codecs=\"mp4v.20.9\"", "video/3gpp", "attachment.3gp"},
		{"video/quicktime", "video/quicktime", "attachment.mov"},
		{"video/x-egk-test", "video/x-egk-test", "attachment.video"},
	} {
		for _, mode := range []string{"video", "ptv", "animation"} {
			event := sampleEvent(peer, "film", 100)
			video := &waE2E.VideoMessage{
				DirectPath: new(samplePath), Mimetype: new(spec.contentType), FileLength: new(uint64(123)),
				MediaKey: bytes.Repeat([]byte{1}, 32), FileSHA256: bytes.Repeat([]byte{2}, 32), FileEncSHA256: bytes.Repeat([]byte{3}, 32),
				GifPlayback: new(mode == "animation"),
			}
			kind := "video"
			if mode == "animation" {
				kind = "animation"
			}
			event.Message = &waE2E.Message{VideoMessage: video}
			if mode == "ptv" {
				event.Message = &waE2E.Message{PtvMessage: video}
			}
			entry := decode(event)
			if entry == nil || entry.Media == nil || entry.Media.Kind != kind || entry.download == nil ||
				entry.download.kind != whatsmeow.MediaVideo || entry.download.name != spec.name || entry.download.mime != spec.mime {
				t.Fatal("invalid native video", mode, spec.contentType)
			}
			video.ViewOnce = new(true)
			if decode(event) != nil {
				t.Fatal("protected video exposed", mode)
			}
			video.ViewOnce = nil
			video.Mimetype = new("audio/mp4")
			if decode(event).download != nil {
				t.Fatal("non-video MIME accepted", mode)
			}
		}
	}
	for _, name := range []string{"clip.3gp", "clip.mov", "clip.video", "clip.mp4"} {
		meta := &mediaInfo{Kind: "document", Name: name, Bytes: 123}
		if verifiedDownload(meta, samplePath, "video/quicktime", bytes.Repeat([]byte{1}, 32), bytes.Repeat([]byte{2}, 32), bytes.Repeat([]byte{3}, 32)) != nil {
			t.Fatal("native MIME policy applied to document", name)
		}
	}
}

func TestFileTransferChecks(t *testing.T) {
	body := bytes.Repeat([]byte{7}, maxInlineBytes+1)
	sum := sha256.Sum256(body)
	meta := &mediaInfo{Kind: "video", Bytes: uint64(len(body))}
	file := verifiedDownload(meta, samplePath, "video/mp4", bytes.Repeat([]byte{1}, 32), sum[:], bytes.Repeat([]byte{2}, 32))
	if file == nil {
		t.Fatal("large video rejected")
	}
	target, err := os.CreateTemp(t.TempDir(), "target-")
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	get := func(ctx context.Context, item whatsmeow.DownloadableMessage, dst whatsmeow.File) error {
		p := ctx.Value(voiceContext{}).(*voicePolicy)
		if !p.stream || p.wire != mediaWireSize(meta.Bytes) || p.path != samplePath || item != file {
			t.Fatal("wrong file metadata")
		}
		p.started.Store(true)
		_, err := dst.Write(body)
		return err
	}
	denied := func(ctx context.Context, file whatsmeow.DownloadableMessage, dst whatsmeow.File) error {
		return whatsmeow.DownloadHTTPError{Response: &http.Response{StatusCode: http.StatusGone}}
	}
	if failure, code := checkedFileDownload(t.Context(), file, meta, target, denied); code != 410 || failure["error"] != "media_missing" {
		t.Fatal("lost phone recovery status")
	}
	body[0]++
	if failure, _ := checkedFileDownload(t.Context(), file, meta, target, get); failure["error"] != "media_response" {
		t.Fatal("accepted damaged video")
	}
	body[0]--
	if failure, _ := checkedFileDownload(t.Context(), file, meta, target, get); failure != nil {
		t.Fatal("valid download failed", failure)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if failure, _ := checkedFileDownload(ctx, file, meta, target, nil); failure == nil {
		t.Fatal("cancelled download")
	}
	upload := func(ctx context.Context, plain io.Reader, scratch io.ReadWriteSeeker, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
		if ctx.Value(uploadWireSize{}) != file.wire || ctx.Value(uploadContext{}) != kind || kind != whatsmeow.MediaVideo {
			t.Fatal("wrong upload limits")
		}
		hash := sha256.New()
		n, err := io.Copy(hash, plain)
		if err != nil || n != int64(len(body)) || !bytes.Equal(hash.Sum(nil), sum[:]) {
			t.Fatal("uploaded different content")
		}
		return whatsmeow.UploadResponse{URL: "https://mmg.whatsapp.net" + samplePath, DirectPath: samplePath,
			FileSHA256: hash.Sum(nil), FileLength: uint64(n), FileEncSHA256: bytes.Repeat([]byte{3}, 32), MediaKey: bytes.Repeat([]byte{4}, 32)}, nil
	}
	if _, failure := checkedFileUpload(t.Context(), target, file.kind, upload); failure != nil {
		t.Fatal("valid upload failed", failure)
	}
	if _, failure := forwardFile(t.Context(), file, meta, func() string { return "readonly" }, get, nil); failure["error"] != "readonly" {
		t.Fatal("did not recheck after download")
	}
	if result, failure := forwardFile(t.Context(), file, meta, func() string { return "" }, get, upload); failure != nil || !bytes.Equal(result.FileSHA256, file.digest) {
		t.Fatal("valid forward failed", failure)
	}
}

func TestDownloadFileIPC(t *testing.T) {
	temp := t.TempDir()
	for _, k := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(k, temp)
	}
	dir := filepath.Join(os.TempDir(), "egk-transfer-"+transferFixture)
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "payload")
	s, thread, req, event, _ := restoredMedia(t, false)
	body := bytes.Repeat([]byte{9}, maxInlineBytes+1)
	sum := sha256.Sum256(body)
	v := event.Message.ImageMessage
	v.FileSHA256 = sum[:]
	v.FileLength = new(uint64(len(body)))
	entry := thread.byID[req.ID]
	entry.Media.Bytes = *v.FileLength
	entry.download = downloadMetadata(event.Message, entry.Media)
	req.Transfer = transferFixture
	var cancel context.CancelFunc
	ctx := t.Context()
	blocked := false
	get := func(c context.Context, item whatsmeow.DownloadableMessage, dst whatsmeow.File) error {
		c.Value(voiceContext{}).(*voicePolicy).started.Store(true)
		if !s.mu.TryLock() {
			t.Fatal("transfer blocked session")
		}
		thread.archived = blocked
		s.mu.Unlock()
		if cancel != nil {
			cancel()
		}
		_, err := dst.Write(body)
		return err
	}
	checkFailure := func() {
		t.Helper()
		got := s.downloadWithRecovery(ctx, thread, req, nil, get)
		if got["ok"] != false || got["transfer"] != nil || got["data"] != nil {
			t.Fatal("returned bad media", got["error"])
		}
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatal("partial download not removed")
		}
	}
	ctx, cancel = context.WithCancel(t.Context())
	checkFailure()
	ctx, cancel = t.Context(), nil
	blocked = true
	checkFailure()
	blocked, thread.archived = false, false
	got := s.downloadWithRecovery(ctx, thread, req, nil, get)
	if got["ok"] != true || got["transfer"] != transferFixture || got["size"] != uint64(len(body)) ||
		got["name"] != "attachment.jpg" || got["mime"] != "image/jpeg" || got["data"] != nil || got["id"] != req.ID {
		t.Fatal("invalid transfer response", got["error"])
	}
	again := s.downloadWithRecovery(ctx, thread, req, nil, nil)
	if again["error"] != "media_storage" {
		t.Fatal("existing transfer overwritten")
	}
	payload, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer payload.Close()
	digest := sha256.New()
	if n, err := io.Copy(digest, payload); err != nil || n != int64(len(body)) || !bytes.Equal(digest.Sum(nil), sum[:]) {
		t.Fatal("wrong content")
	}
}

func voiceTransferPath(t *testing.T) string {
	t.Helper()
	temp := t.TempDir()
	for _, k := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(k, temp)
	}
	dir := filepath.Join(os.TempDir(), "egk-transfer-"+transferFixture)
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	return filepath.Join(dir, "payload")
}

func TestVoiceFileIPC(t *testing.T) {
	path := voiceTransferPath(t)
	s, thread, req, _, _ := restoredMedia(t, true)
	body := append(voiceSample(), make([]byte, maxInlineBytes)...)
	entry := thread.byID[req.ID]
	entry.Media.Bytes = uint64(len(body))
	req.Transfer = transferFixture
	get := func(c context.Context, item whatsmeow.DownloadableMessage, dst whatsmeow.File) error {
		c.Value(voiceContext{}).(*voicePolicy).started.Store(true)
		_, err := dst.Write(body)
		return err
	}
	for _, valid := range []bool{false, true} {
		body[0] ^= 1
		sum := sha256.Sum256(body)
		entry.download = verifiedDownload(entry.Media, samplePath, "audio/ogg", bytes.Repeat([]byte{1}, 32), sum[:], bytes.Repeat([]byte{2}, 32))
		result := s.downloadWithRecovery(t.Context(), thread, req, nil, get)
		if !valid {
			if _, err := os.Stat(path); !os.IsNotExist(err) || result["error"] != "media_response" {
				t.Fatal("invalid voice retained", result["error"])
			}
			continue
		}
		if result["transfer"] != transferFixture || result["size"] != uint64(len(body)) || result["audio"] != nil || result["data"] != nil {
			t.Fatal("wrong voice reply", result["error"])
		}
		got, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(got, body) {
			t.Fatal("voice changed on disk")
		}
	}
}

func TestVoiceFileUpload(t *testing.T) {
	path := voiceTransferPath(t)
	s, thread, _, _, _ := restoredMedia(t, true)
	body := append(voiceSample(), make([]byte, maxInlineBytes)...)
	sum := sha256.Sum256(body)
	count := 0
	upload := func(ctx context.Context, plain io.Reader, scratch io.ReadWriteSeeker, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
		count++
		hash := sha256.New()
		n, err := io.Copy(hash, plain)
		if err != nil || n != int64(len(body)) || kind != whatsmeow.MediaAudio || !bytes.Equal(hash.Sum(nil), sum[:]) {
			t.Fatal("invalid voice upload")
		}
		return whatsmeow.UploadResponse{URL: "https://mmg.whatsapp.net" + samplePath, DirectPath: samplePath,
			FileSHA256: sum[:], FileLength: uint64(n), FileEncSHA256: bytes.Repeat([]byte{3}, 32), MediaKey: bytes.Repeat([]byte{4}, 32)}, nil
	}
	req := request{Op: "send_voice", Chat: thread.ID, Transfer: transferFixture, Seconds: 3601}
	if err := os.WriteFile(path, []byte("not Opus"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := s.sendAttachmentWithReader(t.Context(), thread, req, nil, upload, nil); got["error"] != "format" || count != 0 {
		t.Fatal("unsupported audio uploaded", got["error"])
	}
	if err := os.WriteFile(path, body, 0600); err != nil {
		t.Fatal(err)
	}
	for _, kind := range []string{"", "audio"} {
		req.MediaKind = kind
		send := func(_ context.Context, to types.JID, message *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
			audio := message.GetAudioMessage()
			if audio == nil || audio.PTT == nil || audio.GetPTT() != (kind == "") || audio.GetFileLength() != uint64(len(body)) ||
				audio.GetSeconds() != req.Seconds {
				t.Fatal("wrong presentation")
			}
			return whatsmeow.SendResponse{ID: "sent" + kind, Chat: to, Sender: s.client.Store.GetJID(), Timestamp: time.Now()}, nil
		}
		if got := s.sendAttachmentWithReader(t.Context(), thread, req, nil, upload, send); got["id"] != "sent"+kind {
			t.Fatal("missing confirmation", got["error"])
		}
	}
}

func TestStreamTransportLength(t *testing.T) {
	wire := mediaWireSize(2 << 30)
	client := mediaHTTPClient()
	calls := 0
	client.Transport = voiceTransport{restricted: testTransport(func(req *http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: http.StatusOK, Body: http.NoBody}, nil
	})}
	ctx := context.WithValue(t.Context(), uploadContext{}, whatsmeow.MediaDocument)
	post := func(ctx context.Context, size int64) error {
		r, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://mmg.whatsapp.net/mms/document/xyz", strings.NewReader("body"))
		if err != nil {
			t.Fatal(err)
		}
		r.ContentLength = size
		res, err := client.Do(r)
		if res != nil {
			res.Body.Close()
		}
		return err
	}
	if post(ctx, wire) == nil {
		t.Fatal("oversized inline request")
	}
	ctx = context.WithValue(ctx, uploadWireSize{}, wire)
	if post(ctx, wire-1) == nil || post(ctx, wire+1) == nil || post(ctx, wire) != nil || calls != 1 {
		t.Fatal("wrong encrypted content length")
	}
}
