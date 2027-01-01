package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

const samplePath = "/v/t62/sample.enc?x=1"

type testTransport func(*http.Request) (*http.Response, error)

func (f testTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestVoiceLimits(t *testing.T) {
	if _, ok := parseRequest([]byte(`{"op":"voice","id":"a","chat":"b","url":"https://other.invalid"}`)); ok {
		t.Fatal("user URL")
	}
	var calls int
	size := int64(32)
	content := bytes.NewReader(make([]byte, 1024))
	h := mediaHTTPClient()
	h.Transport = voiceTransport{restricted: testTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, ContentLength: size, Body: io.NopCloser(content)}, nil
	})}
	get := func(base string) (*http.Response, error) {
		ctx := context.WithValue(t.Context(), voiceContext{}, &voicePolicy{path: samplePath, wire: 32})
		req, err := http.NewRequestWithContext(ctx, "GET", base+samplePath+"&hash=xyz", nil)
		if err != nil {
			t.Fatal(err)
		}
		return h.Do(req)
	}
	for _, bad := range []string{"http://mmg.whatsapp.net", "https://127.0.0.1", "https://mmg.whatsapp.net.example.org", "https://mmg.whatsapp.net:8080", "https://mmg.whatsapp.net@other.invalid", "https://user@mmg.whatsapp.net"} {
		if resp, err := get(bad); err != nil || resp.StatusCode != 422 || resp.Body != http.NoBody || calls != 0 {
			t.Fatal(bad)
		}
	}
	const host = "https://mmg.whatsapp.net"
	for _, size = range []int64{-1, 33, 1 << 33, maxInlineBytes + 1} {
		if resp, err := get(host); err != nil || resp.StatusCode != 422 || resp.Body != http.NoBody || content.Len() != 1024 {
			t.Fatal("unbounded body")
		}
	}
	size = 32
	response, err := get(host)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if n, _ := io.Copy(io.Discard, response.Body); n != 32 || content.Len() != 992 {
		t.Fatal("wire limit")
	}
}

func TestMediaTransferIsNotSessionLoss(t *testing.T) {
	for cause, want := range map[error]string{
		unsupportedMediaHost: "media_host", invalidDocument: "media_response",
		errors.New("network failure"): "media_network", context.DeadlineExceeded: "timeout",
		whatsmeow.ErrNotConnected: "offline", whatsmeow.ErrIQDisconnected: "offline", whatsmeow.ErrNotLoggedIn: "expired",
	} {
		err := fmt.Errorf("upload: %w", &url.Error{Op: "Post", URL: "https://example.invalid/?secret", Err: cause})
		got := mediaFailure(err)
		if got["error"] != want || len(got) != 2 {
			t.Fatalf("%v: %v", cause, got)
		}
	}
}

func TestMediaCDNRetryPolicy(t *testing.T) {
	s := offline(t)
	client := mediaHTTPClient()
	calls := 0
	status := http.StatusGone
	client.Transport = voiceTransport{restricted: testTransport(func(req *http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: status, Request: req, ContentLength: 32, Body: io.NopCloser(bytes.NewReader(make([]byte, 32)))}, nil
	})}
	s.client.SetMediaHTTPClient(client)
	// Exercise the pinned library's actual retry loop without a live account.
	for _, step := range []struct {
		host, result string
		count        int
	}{
		{"media-waw2-1.cdn.whatsapp.net.invalid", "media_host", 0},
		{"media-waw2-1.cdn.whatsapp.net:443", "media_host", 0},
		{"media-foo.bar.cdn.whatsapp.net", "media_host", 0},
		{"media-waw2-1.cdn.whatsapp.net", "media_missing", 1},
		{"mmg.whatsapp.net", "", 2},
	} {
		ctx, cancel := context.WithTimeout(t.Context(), 500*time.Millisecond)
		ctx = context.WithValue(ctx, voiceContext{}, &voicePolicy{path: samplePath, wire: 32})
		endpoint := "https://" + step.host + samplePath + "&hash=xyz"
		file, _, err := s.client.DangerousInternals().DownloadPossiblyEncryptedMediaWithRetries(ctx, endpoint, nil)
		cancel()
		if calls != step.count || (step.result == "" && (err != nil || len(file) != 32)) ||
			(step.result != "" && (err == nil || mediaFailure(err)["error"] != step.result || len(file) != 0)) {
			t.Fatalf("%s: %d calls, error %v", step.host, calls, err)
		}
		if step.result == "media_missing" {
			status = http.StatusOK
		}
	}
}

func TestVoiceOnDemand(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	s.markRead = func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		t.Fatal("unexpected receipt")
		return nil
	}
	peer := types.NewJID("123456789", types.DefaultUserServer)
	event := sampleEvent(peer, "voice", 100)
	data := make([]byte, 47)
	copy(data, "OggS")
	data[5], data[26], data[27], data[36], data[37] = 2, 1, 19, 1, 1
	copy(data[28:], "OpusHead")
	hash := sha256.Sum256(data)
	a := &waE2E.AudioMessage{URL: new("https://untrusted.invalid"), DirectPath: new(samplePath), FileLength: new(uint64(len(data))),
		FileSHA256: hash[:], FileEncSHA256: bytes.Repeat([]byte{1}, 32), MediaKey: bytes.Repeat([]byte{2}, 32), Mimetype: new("audio/ogg; codecs=opus"), PTT: new(true), Seconds: new(uint32(3))}
	event.Message = &waE2E.Message{AudioMessage: a}
	for _, path := range []string{"https://untrusted.invalid", "//untrusted.invalid/voice", "/v/%2e%2e/location?x=1"} {
		a.DirectPath = &path
		if decode(event).download != nil {
			t.Fatal("unsafe direct path")
		}
	}
	a.DirectPath = new(samplePath)
	a.ViewOnce = new(true)
	if decode(event) != nil {
		t.Fatal("view once")
	}
	a.ViewOnce = nil
	a.PTT = new(false)
	if entry := decode(event); entry.Media.Kind != "audio" || entry.download == nil {
		t.Fatal("not PTT")
	}
	a.PTT = new(true)
	for _, size := range []uint64{maxInlineBytes, maxInlineBytes + 1, 1 << 32} {
		a.FileLength = new(size)
		if got := decode(event).download; got == nil || got.wire != mediaWireSize(size) {
			t.Fatal("lost large voice message")
		}
	}
	a.FileLength = new(uint64(len(data)))
	event.IsEphemeral = true
	if decode(event) != nil {
		t.Fatal("ephemeral")
	}
	event.IsEphemeral = false
	s.incoming(event)
	thread := s.book.lookup(peer)
	req := request{Op: "info", Chat: thread.ID, ID: "voice"}
	m := s.execute(t.Context(), req)["message"].(message)
	req.Op = "history"
	if !m.Voice || m.Duration != 3 || !s.execute(t.Context(), req)["items"].([]message)[0].Voice {
		t.Fatal(m)
	}
	req.Op = "voice"
	calls := 0
	get := func() response {
		return s.downloadAttachment(t.Context(), thread, req, func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
			calls++
			if _, hasURL := file.(interface{ GetURL() string }); hasURL || whatsmeow.GetMediaType(file) != whatsmeow.MediaAudio {
				t.Fatal("used external URL")
			}
			ctx.Value(voiceContext{}).(*voicePolicy).started.Store(true)
			if calls == 2 {
				s.book.block(peer)
			}
			return bytes.Clone(data), nil
		})
	}
	thread.disappearing = true
	if get()["ok"] != false || calls != 0 {
		t.Fatal("disappearing")
	}
	thread.disappearing = false
	got := get()
	encoded, _ := json.Marshal(got)
	if got["id"] != "voice" || !bytes.Contains(encoded, []byte(base64.StdEncoding.EncodeToString(data))) || thread.Unread != 1 {
		t.Fatal("wrong response")
	}
	if get()["ok"] != false || calls != 2 {
		t.Fatal("blocked in flight")
	}
}
