package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func TestDocumentNames(t *testing.T) {
	for _, ext := range strings.Fields("txt pdf docx xlsx pptx odt ods odp rtf csv epub jpg jpeg png mp3 ogg opus wav flac mp4 zip") {
		if documentMIME("Wynik ąż."+strings.ToUpper(ext)) == "" {
			t.Fatal(ext)
		}
	}
	for _, name := range []string{"", "x.exe", ".pdf", "a.txt.exe", "C:\\folder\\file.txt", "a/b.txt", "n.pdf:extra.txt", "AUX.txt", "lpt1.xlsx", "x\r.pdf", "y\u2066.txt", "z\u202e.pdf", "x\u200b.png", "x\ufe0f.txt", "x\u034f.txt", " x.txt", "x.pdf ", "a" + strings.Repeat("ą", 88) + ".pdf"} {
		if documentMIME(name) != "" {
			t.Fatal(name)
		}
	}
	if documentMIME(strings.Repeat("ą", 88)+".pdf") != "application/pdf" {
		t.Fatal("UTF-8 length")
	}
}

func TestDocumentWireLimits(t *testing.T) {
	prefix := `{"op":"document","chat":"fixture","name":"plik.pdf","data":"`
	suffix := `"}`
	srv := server{}
	for _, line := range []string{
		prefix + suffix, prefix + "A" + suffix, prefix + "AQ" + suffix, prefix + "AR==" + suffix, prefix + "!Q==" + suffix,
		prefix + "AQ==" + `","text":"\u0000"}`, prefix + "AQ==" + `","reply_to":"x"}`, prefix + "AQ==" + `","data":"AA=="}`,
		prefix + strings.Repeat("A", (8<<20)+4) + suffix,
	} {
		r, valid := parseRequest([]byte(line))
		if valid && srv.execute(r)["error"] != "format" {
			t.Fatal("accepted invalid data")
		}
	}
	maxPayload := prefix + strings.Repeat("A", 8<<20) + suffix
	maxFrame := maxPayload + strings.Repeat(" ", documentFrameLimit-len(maxPayload))
	r, ok := parseRequest([]byte(maxFrame))
	if !ok || !r.validDocument() || len(*r.Data) != maxInlineBytes {
		t.Fatal("maximum input")
	}
	input := io.MultiReader(strings.NewReader(maxFrame+"\r\n"), strings.NewReader(maxFrame+"   \n"),
		strings.NewReader(`{"op":"hello"}`+strings.Repeat(" ", normalFrameLimit)+"\n"),
		strings.NewReader(prefix+"AQ=="+suffix+"\n"), strings.NewReader(`{"op":"hello"}`))
	var output bytes.Buffer
	serve(input, &output)
	lines := strings.Split(strings.TrimSpace(output.String()), "\n")
	if len(lines) != 5 {
		t.Fatal("lost frame")
	}
	for i, want := range []string{"offline", "format", "format", "offline", "protocol"} {
		if !strings.Contains(lines[i], want) || len(lines[i]) > 128 && want != "protocol" {
			t.Fatal("invalid reply", i)
		}
		if want == "protocol" {
			hello, err := json.Marshal(srv.execute(request{Op: "hello"}))
			if err != nil || lines[i] != string(hello) {
				t.Fatal("unexpected handshake after oversized frame")
			}
		}
	}
}

func TestCaptionWireLimits(t *testing.T) {
	server := &server{}
	for _, base := range []string{
		`{"op":"document","chat":"fixture","name":"file.pdf","data":"AQ=="`,
		`{"op":"document","chat":"fixture","name":"file.jpg","media_kind":"image","transfer":"` + transferFixture + `"`,
		`{"op":"album","chat":"fixture","items":[{"name":"a.mp4","media_kind":"video","transfer":"` + transferFixture + `"},{"name":"b.mp4","media_kind":"video","transfer":"fedcba9876543210fedcba9876543210"}]`,
	} {
		for _, text := range []string{"", "  tekst\nŻółć 😄  ", strings.Repeat("界", 1024), strings.Repeat("😄", 512)} {
			raw, _ := json.Marshal(text)
			r, ok := parseRequest([]byte(base + `,"text":` + string(raw) + "}"))
			if !ok || r.Text != text || server.execute(r)["error"] != "offline" {
				t.Fatal("valid caption rejected")
			}
		}
		for _, text := range []string{"\x00", " \n\t ", strings.Repeat("x", 1025), strings.Repeat("😄", 512) + "x"} {
			raw, _ := json.Marshal(text)
			r, ok := parseRequest([]byte(base + `,"text":` + string(raw) + "}"))
			if ok && server.execute(r)["error"] != "format" {
				t.Fatal("invalid caption accepted")
			}
		}
	}
	// A maximal inline document retains all of its data budget, even with
	// JSON escaping every UTF-16 code unit in the caption.
	line := `{"op":"document","chat":"fixture","name":"file.pdf","data":"` + strings.Repeat("A", 8<<20) + `","text":"` + strings.Repeat(`\u754c`, 1024) + `"}`
	line += strings.Repeat(" ", captionedFrameLimit-len(line))
	req, ok := parseRequest([]byte(line))
	if !ok || !req.validDocument() || req.Text != strings.Repeat("界", 1024) || len(*req.Data) != maxInlineBytes {
		t.Fatal("reduced document capacity")
	}
	if _, ok := parseRequest([]byte(line + " ")); ok {
		t.Fatal("oversized caption frame accepted")
	}
	v := documentBytes(voiceSample())
	if (request{Op: "send_voice", Chat: "fixture", Data: &v, Seconds: 1, Text: "caption"}).validVoice() {
		t.Fatal("caption on a voice note")
	}
	s, thread := selfMediaSession(t)
	b := documentBytes("private")
	invalid := request{Op: "document", Chat: thread.ID, Name: "file.pdf", Data: &b, Text: strings.Repeat("x", 1025)}
	out := s.sendAttachment(t.Context(), thread, invalid, nil, nil)
	if out["error"] != "format" || out["media_trace"].(mediaTrace).UploadMS != nil || !bytes.Equal(b, make([]byte, len(b))) {
		t.Fatal("invalid caption reached upload or retained plaintext")
	}
}

func TestSendDocumentSafely(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	j := types.NewJID("111-222", types.GroupServer)
	thread := s.book.ensure(j, 10)
	uploads, sends := 0, 0
	var afterUpload, afterSend func()
	var uploadErr, sendErr error
	ack := whatsmeow.SendResponse{ID: "first", Chat: j, Sender: self, Timestamp: time.Now()}
	url := "https://mmg.whatsapp.net/v/file.enc"
	data := "example secret"
	upload := func(ctx context.Context, b []byte, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
		uploads++
		if kind != whatsmeow.MediaDocument || string(b) != data || ctx.Value(uploadContext{}) != kind {
			t.Fatal("invalid upload")
		}
		if afterUpload != nil {
			afterUpload()
		}
		digest := sha256.Sum256(b)
		return whatsmeow.UploadResponse{URL: url, DirectPath: "/v/file.enc", FileLength: uint64(len(b)), MediaKey: bytes.Repeat([]byte{1}, 32), FileEncSHA256: bytes.Repeat([]byte{2}, 32), FileSHA256: digest[:]}, uploadErr
	}
	send := func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
		sends++
		doc := m.DocumentMessage
		if to != j || doc.GetFileName() != "plik.pdf" || doc.GetMimetype() != "application/pdf" || doc.Caption != nil || doc.ContextInfo != nil || doc.GetFileLength() != uint64(len(data)) || len(doc.MediaKey) != 32 {
			t.Fatal("invalid document message")
		}
		if afterSend != nil {
			afterSend()
		}
		return ack, sendErr
	}
	run := func() response {
		b := documentBytes(data)
		req := request{Op: "document", Chat: thread.ID, Name: "plik.pdf", Data: &b}
		result := s.sendAttachment(t.Context(), thread, req, upload, send)
		if !bytes.Equal(b, make([]byte, len(data))) {
			t.Fatal("retained plaintext")
		}
		return result
	}
	thread.ReadOnly = true
	if run()["error"] != "readonly" || uploads != 0 {
		t.Fatal("readonly")
	}
	thread.ReadOnly = false
	uploadErr = context.DeadlineExceeded
	if run()["error"] != "timeout" || sends != 0 {
		t.Fatal("upload error")
	}
	uploadErr = nil
	url = "https://example.invalid/file"
	if run()["error"] != "media_host" || sends != 0 {
		t.Fatal("invalid CDN")
	}
	url = "https://mmg.whatsapp.net/v/file.enc"
	afterUpload = func() { thread.ReadOnly = true }
	if run()["error"] != "readonly" || sends != 0 {
		t.Fatal("permission changed")
	}
	thread.ReadOnly = false
	afterUpload = nil
	sendErr = context.DeadlineExceeded
	if run()["error"] != "uncertain" || sends != 1 || len(thread.messages) != 0 {
		t.Fatal("unconfirmed send")
	}
	sendErr = nil
	result := run()
	entry := thread.byID[ack.ID]
	if result["id"] != ack.ID || entry == nil || !entry.Mine || entry.status() != "SUCCESS" || !entry.Attachment || entry.Media.Name != "plik.pdf" || entry.Media.Kind != "document" || entry.Media.Bytes != uint64(len(data)) {
		t.Fatal("missing history")
	}
	out, _ := json.Marshal(thread.history(nil))
	for _, secret := range []string{data, base64.StdEncoding.EncodeToString([]byte(data)), "file.enc", "whatsapp.net", "MediaKey"} {
		if bytes.Contains(out, []byte(secret)) {
			t.Fatal("private payload in history")
		}
	}
	ack.ID = "second"
	afterSend = func() { s.book.block(j) }
	if run()["error"] != "uncertain" || len(thread.messages) != 1 || len(s.book.chats) != 0 {
		t.Fatal("restored a blocked chat")
	}
}

func TestDocumentUploadTransport(t *testing.T) {
	ctx := context.WithValue(t.Context(), uploadContext{}, whatsmeow.MediaDocument)
	h := mediaHTTPClient()
	calls := 0
	h.Transport = voiceTransport{restricted: testTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 307, Header: http.Header{"Location": []string{"https://example.invalid/"}}, Body: http.NoBody}, nil
	})}
	post := func(host string) error {
		r, err := http.NewRequestWithContext(ctx, "POST", host+"/mms/document/xyz", strings.NewReader("encrypted"))
		if err != nil {
			t.Fatal(err)
		}
		result, err := h.Do(r)
		if result != nil {
			result.Body.Close()
		}
		return err
	}
	if post("https://mmg.whatsapp.net.invalid") == nil || post("http://mmg.whatsapp.net") == nil || calls != 0 {
		t.Fatal("unsafe host")
	}
	if post("https://mmg.whatsapp.net") != nil || calls != 1 {
		t.Fatal("unexpected redirect")
	}
}
