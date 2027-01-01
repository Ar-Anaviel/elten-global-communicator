package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestNativeMediaProtocol(t *testing.T) {
	server := &server{}
	for _, spec := range []struct {
		name, kind string
		valid      bool
	}{
		{"clip.mp4", "video", true}, {"clip.mp4", "document", true}, {"clip.mp4", "", true},
		{"pic.png", "image", true}, {"pic.JPG", "image", true}, {"pic.jpeg", "document", true},
		{"clip.mp4", "image", false}, {"pic.jpg", "video", false}, {"pic.jpg", "photo", false},
		{"clip.mp3", "video", false}, {"pic.png", "IMAGE", false}, {"../pic.jpg", "image", false},
		{"aux.jpg", "image", false}, {"clip.mp4", "video ", false}, {"clip.mov", "video", false},
	} {
		line := `{"op":"document","chat":"fixture","name":"` + spec.name + `","media_kind":"` + spec.kind + `","transfer":"` + transferFixture + `"}`
		r, ok := parseRequest([]byte(line))
		if !ok || r.MediaKind != spec.kind || r.validDocument() != spec.valid || (server.execute(r)["error"] == "offline") != spec.valid {
			t.Errorf("unexpected media contract for %q %q", spec.name, spec.kind)
		}
	}
	if server.execute(request{Op: "download", Chat: "fixture", ID: "id", MediaKind: "video"})["error"] != "format" {
		t.Fatal("presentation override outside document command")
	}
}

func sampleMovie() []byte {
	box := func(name string, chunks ...[]byte) []byte {
		b := append(make([]byte, 4), name...)
		for _, c := range chunks {
			b = append(b, c...)
		}
		binary.BigEndian.PutUint32(b, uint32(len(b)))
		return b
	}
	track, duration := make([]byte, 84), make([]byte, 20)
	binary.BigEndian.PutUint32(track[76:], 640<<16)
	binary.BigEndian.PutUint32(track[80:], 360<<16)
	binary.BigEndian.PutUint32(duration[12:], 1000)
	binary.BigEndian.PutUint32(duration[16:], 2500)
	mdia := box("mdia", box("mdhd", duration), box("hdlr", make([]byte, 8), []byte("vide")))
	return bytes.Join([][]byte{box("ftyp", []byte("isom0000mp42")), box("moov", box("trak", box("tkhd", track), mdia)), box("mdat", []byte{1})}, nil)
}

func selfMediaSession(t *testing.T) (*session, *conversation) {
	t.Helper()
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	return s, s.book.ensure(self, 100)
}

func sampleUpload(data []byte) whatsmeow.UploadResponse {
	digest := sha256.Sum256(data)
	return whatsmeow.UploadResponse{
		URL: "https://mmg.whatsapp.net" + samplePath, DirectPath: samplePath, FileLength: uint64(len(data)),
		MediaKey: bytes.Repeat([]byte{1}, 32), FileSHA256: digest[:], FileEncSHA256: bytes.Repeat([]byte{2}, 32),
		StreamingSidecar: []byte{9},
	}
}

func TestSelfNativeMediaAndDocument(t *testing.T) {
	var jpg, pngData bytes.Buffer
	picture := image.NewRGBA(image.Rect(0, 0, 9, 7))
	if err := jpeg.Encode(&jpg, picture, nil); err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(&pngData, picture); err != nil {
		t.Fatal(err)
	}
	movie := sampleMovie()
	for _, spec := range []struct {
		kind, name, mime, history, file string
		body                            []byte
		class                           whatsmeow.MediaType
		stream                          bool
	}{
		{"video", "sample.mp4", "video/mp4", "video", "attachment.mp4", movie, whatsmeow.MediaVideo, false},
		{"video", "stream.mp4", "video/mp4", "video", "attachment.mp4", movie, whatsmeow.MediaVideo, true},
		{"image", "sample.jpeg", "image/jpeg", "photo", "attachment.jpg", jpg.Bytes(), whatsmeow.MediaImage, false},
		{"image", "stream.png", "image/png", "photo", "attachment.png", pngData.Bytes(), whatsmeow.MediaImage, true},
		{"document", "sample.mp4", "video/mp4", "document", "sample.mp4", movie, whatsmeow.MediaDocument, false},
		{"document", "sample.jpeg", "image/jpeg", "document", "sample.jpeg", jpg.Bytes(), whatsmeow.MediaDocument, true},
		{"", "sample.mp4", "video/mp4", "document", "sample.mp4", movie, whatsmeow.MediaDocument, false},
	} {
		t.Run(spec.kind+"/"+spec.name, func(t *testing.T) {
			s, thread := selfMediaSession(t)
			self := thread.chat
			req := request{Op: "document", Chat: thread.ID, Name: spec.name, MediaKind: spec.kind}
			if spec.stream {
				req.Text = "  PRIVATE-CAPTION \nZażółć 😄  "
				temp := t.TempDir()
				for _, key := range []string{"TEMP", "TMP", "TMPDIR"} {
					t.Setenv(key, temp)
				}
				dir := filepath.Join(os.TempDir(), "egk-transfer-"+transferFixture)
				if err := os.Mkdir(dir, 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(dir, "payload"), spec.body, 0600); err != nil {
					t.Fatal(err)
				}
				req.Transfer = transferFixture
			} else {
				b := documentBytes(bytes.Clone(spec.body))
				req.Data = &b
			}
			uploads, sends := 0, 0
			upload := func(ctx context.Context, b []byte, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
				uploads++
				_, stream := ctx.Value(uploadWireSize{}).(int64)
				if kind != spec.class || !bytes.Equal(b, spec.body) || ctx.Value(uploadContext{}) != spec.class || stream != spec.stream {
					t.Fatal("wrong media type, stream or bytes")
				}
				return sampleUpload(b), nil
			}
			uploadFile := func(ctx context.Context, r io.Reader, tmp io.ReadWriteSeeker, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
				b, err := io.ReadAll(r)
				if err != nil || tmp == nil {
					t.Fatal("stream input")
				}
				return upload(ctx, b, kind)
			}
			send := func(ctx context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
				sends++
				if to != self {
					t.Fatal("wrong target")
				}
				unwrapped := (&events.Message{RawMessage: m}).UnwrapRaw()
				if unwrapped.IsDocumentWithCaption != (spec.class == whatsmeow.MediaDocument && req.Text != "") || m.GetConversation() != "" || m.ExtendedTextMessage != nil {
					t.Fatal("unexpected caption envelope")
				}
				m = unwrapped.Message
				caption, metadata, _ := content(m)
				if caption != req.Text || metadata == nil || downloadMetadata(m, metadata) == nil {
					t.Fatal("caption or download lost after unwrapping")
				}
				switch spec.class {
				case whatsmeow.MediaImage:
					img := m.ImageMessage
					if img.GetMimetype() != spec.mime || img.GetWidth() != 9 || img.GetHeight() != 7 || (img.Caption != nil) != (req.Text != "") || img.ContextInfo != nil || m.DocumentMessage != nil || m.VideoMessage != nil {
						t.Fatal("image payload")
					}
				case whatsmeow.MediaVideo:
					v := m.VideoMessage
					if v.GetMimetype() != spec.mime || v.GetWidth() != 640 || v.GetHeight() != 360 || v.GetSeconds() != 3 || !bytes.Equal(v.StreamingSidecar, []byte{9}) || v.GetGifPlayback() || (v.Caption != nil) != (req.Text != "") || v.ContextInfo != nil || m.DocumentMessage != nil || m.ImageMessage != nil {
						t.Fatal("video payload")
					}
				case whatsmeow.MediaDocument:
					d := m.DocumentMessage
					if d.GetMimetype() != spec.mime || d.GetFileName() != spec.name || (d.Caption != nil) != (req.Text != "") || m.ImageMessage != nil || m.VideoMessage != nil {
						t.Fatal("document payload")
					}
				}
				return whatsmeow.SendResponse{ID: "value", Sender: self, Chat: self, Timestamp: time.Now()}, nil
			}
			out := s.sendAttachmentWithReader(t.Context(), thread, req, upload, uploadFile, send)
			if out["ok"] != true || uploads != 1 || sends != 1 {
				t.Fatalf("send failed: %v", out["error"])
			}
			trace := out["media_trace"].(mediaTrace)
			if raw, _ := json.Marshal(out); bytes.Contains(raw, []byte("PRIVATE-CAPTION")) {
				t.Fatal("caption in upload reply or trace")
			}
			if trace.Origin != "upload" || trace.PrepareMS == nil || trace.SendMS == nil || trace.AckMS == nil || trace.UploadMS == nil || trace.VerifyMS == nil || trace.DownloadMS != nil || trace.ErrorType != "" {
				t.Fatal("incomplete upload trace")
			}
			if req.Data != nil && !bytes.Equal(*req.Data, make([]byte, len(*req.Data))) {
				t.Fatal("retained plaintext")
			}
			for _, cached := range []bool{false, true} {
				if cached {
					s.book, _ = historyCycle(t, &s.book)
					thread = s.book.lookup(self)
				}
				entry := thread.byID["value"]
				if !s.canDownloadMedia(thread, entry) || !entry.Mine || entry.Text != req.Text || entry.Media.Kind != spec.history || entry.download == nil || entry.download.kind != spec.class || entry.Media.isVideo() != (spec.kind == "video") {
					t.Fatalf("missing own media or altered presentation, cached=%v", cached)
				}
				if spec.kind == "video" && entry.Media.Seconds != 3 || spec.history != "document" && entry.Media.Name != "" {
					t.Fatal("incorrect metadata")
				}
				get := request{Op: "download", Chat: thread.ID, ID: entry.ID}
				result := s.downloadAttachment(t.Context(), thread, get, func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
					ctx.Value(voiceContext{}).(*voicePolicy).started.Store(true)
					return bytes.Clone(spec.body), nil
				})
				if result["ok"] != true || result["name"] != spec.file || result["mime"] != spec.mime || !bytes.Equal(result["data"].([]byte), spec.body) {
					t.Fatalf("own media unavailable, cached=%v err=%v", cached, result["error"])
				}
				d := result["media_trace"].(mediaTrace)
				if d.PrepareMS == nil || d.DownloadMS == nil || d.VerifyMS == nil || d.SendMS != nil || d.AckMS != nil || d.UploadMS != nil || d.Recovery != "" {
					t.Fatal("incorrect download trace")
				}
				raw, _ := json.Marshal(d)
				if bytes.Contains(raw, []byte("PRIVATE-CAPTION")) || bytes.Contains(raw, []byte(spec.name)) || bytes.Contains(raw, []byte(samplePath)) || bytes.Contains(raw, []byte(thread.ID)) {
					t.Fatal("private trace")
				}
			}
		})
	}
}

func TestNativeMediaRejectedBeforeUpload(t *testing.T) {
	s, thread := selfMediaSession(t)
	for _, spec := range []struct {
		kind, name string
		body       []byte
	}{
		{"image", "fake.jpeg", sampleMovie()},
		{"image", "fake.png", []byte("\x89PNG\r\n\x1a\n")},
		{"video", "fake.mp4", []byte("example")},
		{"video", "fake.mp4", bytes.Replace(sampleMovie(), []byte("vide"), []byte("soun"), 1)},
	} {
		b := documentBytes(spec.body)
		req := request{Op: "document", Chat: thread.ID, Name: spec.name, MediaKind: spec.kind, Data: &b}
		out := s.sendAttachment(t.Context(), thread, req, nil, nil)
		trace := out["media_trace"].(mediaTrace)
		if out["error"] != "format" || trace.ErrorType != "format" || trace.UploadMS != nil || trace.SendMS != nil || !bytes.Equal(b, make([]byte, len(b))) {
			t.Fatal("native mismatch not rejected before upload")
		}
	}
}

func TestNativeMediaUnverifiedUploadAndConflictingConfirmation(t *testing.T) {
	s, thread := selfMediaSession(t)
	makeRequest := func() request {
		b := documentBytes(sampleMovie())
		return request{Op: "document", Chat: thread.ID, Name: "clip.mp4", MediaKind: "video", Data: &b}
	}
	invalidPath := true
	upload := func(ctx context.Context, b []byte, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
		file := sampleUpload(b)
		if invalidPath {
			// A successful upload alone does not provide a usable reference.
			file.DirectPath = "/v/unusable.enc"
		}
		return file, nil
	}
	out := s.sendAttachment(t.Context(), thread, makeRequest(), upload, nil)
	if out["error"] != "media_response" || out["media_trace"].(mediaTrace).SendMS != nil || len(thread.messages) != 0 {
		t.Fatal("sent a video without a verified download path")
	}
	invalidPath = false
	ack := whatsmeow.SendResponse{ID: "replayed", Sender: thread.chat, Chat: thread.chat, Timestamp: time.Now()}
	send := func(ctx context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
		return ack, nil
	}
	if s.sendAttachment(t.Context(), thread, makeRequest(), upload, send)["ok"] != true {
		t.Fatal("valid upload")
	}
	original := thread.byID[ack.ID]
	conflicting := makeRequest()
	conflicting.Text = "changed caption"
	if got := s.sendAttachment(t.Context(), thread, conflicting, upload, send); got["error"] != "uncertain" || original.Text != "" {
		t.Fatal("accepted conflicting caption")
	}
	req := makeRequest()
	(*req.Data)[len(*req.Data)-1]++ // same file size, distinct content
	if s.sendAttachment(t.Context(), thread, req, upload, send)["error"] != "uncertain" || len(thread.messages) != 1 ||
		thread.byID[ack.ID] != original || !bytes.Equal(original.download.digest, sampleUpload(sampleMovie()).FileSHA256) {
		t.Fatal("accepted a conflicting confirmation")
	}
}
