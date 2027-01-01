package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func voiceSample() documentBytes {
	data := make(documentBytes, 47)
	copy(data, "OggS")
	data[5], data[26], data[27], data[36], data[37] = 2, 1, 19, 1, 1
	copy(data[28:], "OpusHead")
	return data
}

func TestVoiceFrames(t *testing.T) {
	frame := func(payload []byte) string {
		return `{"op":"send_voice","chat":"fixture","seconds":2,"data":"` + base64.StdEncoding.EncodeToString(payload) + `"}`
	}
	good := frame(voiceSample())
	large := frame(append(voiceSample(), make([]byte, normalFrameLimit)...))
	var out bytes.Buffer
	serve(strings.NewReader(strings.Join([]string{good, large, frame([]byte("not audio")),
		strings.Replace(good, ":2,", ":0,", 1), strings.Replace(good, ":2,", ":2147483648,", 1),
		strings.Replace(good, ":2,", `:2,"name":"x.pdf",`, 1),
		`{"op":"download","chat":"test","id":"a","text":"url"}`,
		`{"op":"download","chat":"test","id":"a"}`}, "\n")), &out)
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	want := []string{"offline", "offline", "format", "format", "format", "format", "format", "offline"}
	if len(lines) != len(want) {
		t.Fatal("failed frame boundary")
	}
	for i, part := range want {
		if !strings.Contains(lines[i], part) {
			t.Fatal(i, lines[i])
		}
	}
}

func TestSendVoiceWithReply(t *testing.T) {
	t.Run("microphone", func(t *testing.T) { testSendRecording(t, "", "voice", "audio/ogg; codecs=opus") })
	t.Run("import", func(t *testing.T) { testSendRecording(t, "audio", "audio", "audio/ogg") })
}

func TestImportedAudioFrames(t *testing.T) {
	raw := voiceSample()
	raw[37] = 2
	data := base64.StdEncoding.EncodeToString(raw)
	audio := `{"op":"send_voice","chat":"fixture","seconds":2,"media_kind":"audio","data":"` + data + `"}`
	var srv server
	check := func(frame, want string) {
		t.Helper()
		r, ok := parseRequest([]byte(frame))
		if !ok || srv.execute(r)["error"] != want {
			t.Fatalf("expected %s", want)
		}
	}
	check(audio, "offline")
	for _, seconds := range []string{"901", "3601", "86401", "604801", "2147483647"} {
		long := strings.Replace(audio, `"seconds":2`, `"seconds":`+seconds, 1)
		check(long, "offline")
		check(strings.Replace(long, `"media_kind":"audio",`, "", 1), "offline")
	}
	for _, invalid := range []string{
		strings.Replace(audio, `"audio"`, `"image"`, 1),
		strings.Replace(audio, `"audio"`, `"voice"`, 1),
		strings.Replace(audio, data, "AAAA", 1),
		strings.Replace(audio, `"seconds":2`, `"seconds":0`, 1),
		strings.Replace(audio, `"seconds":2`, `"seconds":2147483648`, 1),
		strings.Replace(audio, `"data":`, `"name":"test.ogg","data":`, 1),
		strings.Replace(audio, `"data":`, `"text":"caption","data":`, 1),
		strings.Replace(audio, `"data":`, `"transfer":"`+transferFixture+`","data":`, 1),
		`{"op":"document","chat":"fixture","name":"test.ogg","media_kind":"audio","data":"` + data + `"}`,
	} {
		check(invalid, "format")
	}
}

func testSendRecording(t *testing.T, mediaKind, kind, mime string) {
	ptt := kind == "voice"
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	peer := types.NewJID("333", types.DefaultUserServer)
	thread := s.book.ensure(peer, 10)
	entry := &item{message: message{ID: "first", Text: "A", Time: 10}, author: peer}
	thread.insert(entry, true)
	uploads, sends := 0, 0
	var changed bool
	upload := func(ctx context.Context, b []byte, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
		uploads++
		if kind != whatsmeow.MediaAudio || ctx.Value(uploadContext{}) != kind || !bytes.Equal(b, voiceSample()) {
			t.Fatal("wrong media")
		}
		hash := sha256.Sum256(b)
		if changed {
			entry.Text = "B"
		}
		return whatsmeow.UploadResponse{URL: "https://mmg.whatsapp.net" + samplePath, DirectPath: samplePath, FileLength: uint64(len(b)), FileSHA256: hash[:],
			FileEncSHA256: bytes.Repeat([]byte{7}, 32), MediaKey: bytes.Repeat([]byte{1}, 32)}, nil
	}
	send := func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
		sends++
		a := m.GetAudioMessage()
		if to != peer || a == nil || a.PTT == nil || a.GetPTT() != ptt || a.GetSeconds() != 2 || a.GetMimetype() != mime ||
			a.GetContextInfo().GetStanzaID() != "first" || a.GetContextInfo().GetQuotedMessage().GetConversation() != "A" {
			t.Fatal("wrong audio message")
		}
		if _, meta, _ := content(m); meta == nil || meta.Kind != kind || meta.Seconds != 2 || meta.Name != "" {
			t.Fatal("wrong audio type on echo")
		}
		return whatsmeow.SendResponse{ID: "sent", Chat: to, Sender: self, Timestamp: time.Now()}, nil
	}
	run := func(id string) response {
		data := voiceSample()
		result := s.sendAttachment(t.Context(), thread, request{Op: "send_voice", Chat: thread.ID, MediaKind: mediaKind, Data: &data, ReplyTo: &id, Seconds: 2}, upload, send)
		if !bytes.Equal(data, make([]byte, len(data))) {
			t.Fatal("retained plaintext")
		}
		return result
	}
	if run("missing")["error"] != "unavailable" || uploads != 0 {
		t.Fatal("stale quote")
	}
	changed = true
	if run("first")["error"] != "unavailable" || sends != 0 {
		t.Fatal("quote changed during upload")
	}
	changed = false
	entry.Text = "A"
	if run("first")["id"] != "sent" || sends != 1 || uploads != 2 {
		t.Fatal("send")
	}
	row := s.execute(t.Context(), request{Op: "info", Chat: thread.ID, ID: "sent"})["message"].(message)
	if !row.Downloadable || !row.Forwardable || !row.Mine || !row.Attachment || row.Voice != ptt || row.Media == nil ||
		row.Media.Kind != kind || row.Media.Seconds != 2 || row.Media.Name != "" || row.ReplyTo == nil || *row.ReplyTo != "first" || row.Status != "SUCCESS" {
		t.Fatal("wrong sent audio row")
	}
	if ptt && row.Duration != 2 || !ptt && row.Duration != 0 {
		t.Fatal("unexpected voice duration field")
	}
}

func TestAttachmentDownloadAndRevocation(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	peer := types.NewJID("444", types.DefaultUserServer)
	data := []byte("example")
	hash := sha256.Sum256(data)
	event := sampleEvent(peer, "image", 100)
	photo := &waE2E.ImageMessage{URL: new("https://example.invalid"), DirectPath: new(samplePath), FileLength: new(uint64(len(data))),
		FileSHA256: hash[:], FileEncSHA256: bytes.Repeat([]byte{1}, 32), MediaKey: bytes.Repeat([]byte{2}, 32), Mimetype: new("image/jpeg")}
	event.Message = &waE2E.Message{ImageMessage: photo}
	s.incoming(event)
	thread := s.book.lookup(peer)
	req := request{Op: "voice", Chat: thread.ID, ID: "image"}
	count := 0
	get := func() response {
		return s.downloadAttachment(t.Context(), thread, req, func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
			count++
			ctx.Value(voiceContext{}).(*voicePolicy).started.Store(true)
			if whatsmeow.GetMediaType(file) != whatsmeow.MediaImage {
				t.Fatal("wrong key derivation")
			}
			if count == 2 {
				return []byte("damaged"), nil
			}
			if count == 3 {
				thread.discard(thread.byID[req.ID])
			}
			return bytes.Clone(data), nil
		})
	}
	if get()["ok"] != false || count != 0 {
		t.Fatal("played photo")
	}
	req.Op = "download"
	out := get()
	if out["id"] != "image" || out["name"] != "attachment.jpg" || out["mime"] != "image/jpeg" ||
		!bytes.Equal(out["data"].([]byte), data) || thread.Unread != 1 {
		t.Fatal("bad download")
	}
	raw, _ := json.Marshal(thread.history(nil))
	if bytes.Contains(raw, []byte(samplePath)) || bytes.Contains(raw, []byte("example.invalid")) {
		t.Fatal("leaked URL")
	}
	if get()["ok"] != false || get()["ok"] != false || count != 3 || thread.size != 0 {
		t.Fatal("corrupt or deleted item returned")
	}
}

func TestUnsafeDocumentsAreNotOffered(t *testing.T) {
	peer := types.NewJID("555", types.DefaultUserServer)
	event := sampleEvent(peer, "doc", 100)
	doc := &waE2E.DocumentMessage{DirectPath: new(samplePath), FileLength: new(uint64(42)), Mimetype: new("application/pdf"),
		FileSHA256: bytes.Repeat([]byte{3}, 32), FileEncSHA256: bytes.Repeat([]byte{1}, 32), MediaKey: bytes.Repeat([]byte{2}, 32)}
	event.Message = &waE2E.Message{DocumentMessage: doc}
	for _, name := range []string{"test.exe", "z.txt", "LPT1.pdf", "a.pdf:bad", "x.pdf.exe"} {
		doc.FileName = &name
		if decode(event).download != nil {
			t.Fatal(name)
		}
	}
	doc.FileName = new("folder/test.pdf")
	d := decode(event).download
	if d == nil || d.name != "test.pdf" || d.kind != whatsmeow.MediaDocument {
		t.Fatal("document")
	}
	doc.MediaKey[0] = 0
	if d.key[0] == 0 {
		t.Fatal("kept source buffer")
	}
	doc.ContextInfo = &waE2E.ContextInfo{Expiration: new(uint32(5))}
	if decode(event) != nil {
		t.Fatal("expiring document")
	}
}

func TestVoiceUploadTransport(t *testing.T) {
	ctx := context.WithValue(t.Context(), uploadContext{}, whatsmeow.MediaAudio)
	calls := 0
	h := mediaHTTPClient()
	h.Transport = voiceTransport{restricted: testTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, Body: http.NoBody}, nil
	})}
	for endpoint, want := range map[string]string{
		"mmg.whatsapp.net/mms/document/xyz":             "media_response",
		"media-waw2-1.cdn.whatsapp.net/mms/audio/x":     "",
		"mmg.whatsapp.net/mms/audio/xyz":                "",
		"media-waw2-1.cdn.whatsapp.net.bad/mms/audio/x": "media_host",
	} {
		r, err := http.NewRequestWithContext(ctx, "POST", "https://"+endpoint, strings.NewReader("encrypted"))
		if err != nil {
			t.Fatal(err)
		}
		response, err := h.Do(r)
		if response != nil {
			response.Body.Close()
		}
		if (err == nil) != (want == "") || err != nil && mediaFailure(err)["error"] != want {
			t.Fatal(endpoint)
		}
	}
	if calls != 2 {
		t.Fatal(calls)
	}
}
