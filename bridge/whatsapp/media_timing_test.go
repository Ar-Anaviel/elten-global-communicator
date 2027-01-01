package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"go.mau.fi/whatsmeow"
)

func TestMediaTimersSeparateHTTPBodyAndAcknowledgement(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, timer := startMediaTimer(t.Context(), &mediaTrace{Origin: "upload"})
		ctx = context.WithValue(ctx, uploadContext{}, whatsmeow.MediaVideo)
		transport := voiceTransport{restricted: testTransport(func(r *http.Request) (*http.Response, error) {
			time.Sleep(3 * time.Millisecond)
			return &http.Response{StatusCode: 200, ContentLength: 2, Body: io.NopCloser(strings.NewReader("ok"))}, nil
		})}
		time.Sleep(2 * time.Millisecond)
		timer.enter(mediaUpload)
		time.Sleep(7 * time.Millisecond) // local encryption before the first POST
		req, err := http.NewRequestWithContext(ctx, "POST", "https://mmg.whatsapp.net/mms/video/secret", strings.NewReader("payload"))
		if err != nil {
			t.Fatal(err)
		}
		resp, err := transport.RoundTrip(req)
		if err != nil {
			t.Fatal(err)
		}
		time.Sleep(11 * time.Millisecond)
		if _, err := io.ReadFull(resp.Body, make([]byte, 2)); err != nil {
			t.Fatal(err)
		}
		time.Sleep(5 * time.Millisecond) // library work after the last byte
		resp.Body.Close()
		timer.enter(mediaVerify)
		time.Sleep(time.Millisecond)
		timer.enter(mediaSend)
		time.Sleep(20 * time.Millisecond)
		var ack whatsmeow.SendResponse
		ack.DebugTimings.Resp = 10 * time.Millisecond
		ack.DebugTimings.Retry = 2 * time.Millisecond
		timer.acknowledged(ack, nil)
		time.Sleep(3 * time.Millisecond)
		out := response{"ok": true}
		timer.finish(&out)
		raw, err := json.Marshal(out["media_trace"])
		var data map[string]any
		if err != nil || json.Unmarshal(raw, &data) != nil || bytes.Contains(raw, []byte("secret")) || bytes.Contains(raw, []byte("payload")) {
			t.Fatal("unsafe or malformed trace")
		}
		for key, want := range map[string]float64{"elapsed_ms": 52, "prepare_ms": 9, "upload_ms": 19, "verify_ms": 1, "send_ms": 8, "ack_ms": 15, "http_ms": 14, "http_attempts": 1} {
			if data[key] != want {
				t.Errorf("%s: got %v, want %v", key, data[key], want)
			}
		}
		if data["download_ms"] != nil {
			t.Fatal("reported a stage that was not reached")
		}
	})
}

func TestMediaTimersAggregateRetriedDownloads(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, timer := startMediaTimer(t.Context(), &mediaTrace{Origin: "live"})
		transport := voiceTransport{restricted: testTransport(func(r *http.Request) (*http.Response, error) {
			time.Sleep(5 * time.Millisecond)
			return nil, context.DeadlineExceeded
		})}
		for i := 0; i < 2; i++ {
			timer.enter(mediaDownloadPhase)
			policy := &voicePolicy{path: samplePath, wire: 10}
			req, err := http.NewRequestWithContext(context.WithValue(ctx, voiceContext{}, policy), "GET", "https://mmg.whatsapp.net"+samplePath+"&hash=private", nil)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := transport.RoundTrip(req); err != context.DeadlineExceeded {
				t.Fatal(err)
			}
			timer.enter(mediaVerify)
			time.Sleep(time.Millisecond)
			if i == 0 {
				timer.enter(mediaIdle)
				time.Sleep(25 * time.Millisecond)
				timer.trace.WaitMS = 25
			}
		}
		out := fail("timeout")
		timer.finish(&out)
		d := out["media_trace"].(mediaTrace)
		if d.ErrorType != "timeout" || d.HTTPAttempts != 2 || *d.HTTPMS != 10 || *d.DownloadMS != 10 || *d.VerifyMS != 2 || d.WaitMS != 25 || d.ElapsedMS != 37 || d.SendMS != nil || d.UploadMS != nil {
			t.Fatal("incorrect retry accounting")
		}
	})
}
