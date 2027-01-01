package main

import (
	"context"
	"io"
	"net/http"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
)

// Nil means the operation never reached this stage. A completed stage that
// took less than one millisecond is reported as zero.
type mediaDurations struct {
	PrepareMS    *int64 `json:"prepare_ms,omitempty"`
	UploadMS     *int64 `json:"upload_ms,omitempty"`
	SendMS       *int64 `json:"send_ms,omitempty"`
	AckMS        *int64 `json:"ack_ms,omitempty"`
	DownloadMS   *int64 `json:"download_ms,omitempty"`
	VerifyMS     *int64 `json:"verify_ms,omitempty"`
	HTTPMS       *int64 `json:"http_ms,omitempty"`
	HTTPAttempts int    `json:"http_attempts,omitempty"`
}

type mediaPhase int

const (
	mediaIdle mediaPhase = iota // phone wait has its own existing timer
	mediaPrepare
	mediaUpload
	mediaSend
	mediaAck
	mediaDownloadPhase
	mediaVerify
	mediaPhaseCount
)

type timingKey struct{}

type mediaTimer struct {
	trace        *mediaTrace
	start, since time.Time
	phase        mediaPhase
	seen         [mediaPhaseCount]bool
	total        [mediaPhaseCount]time.Duration
	// Only the HTTP transport and its response body can outlive a call.
	mu        sync.Mutex
	firstPost time.Time
	httpTime  time.Duration
	attempts  int
}

func startMediaTimer(ctx context.Context, trace *mediaTrace) (context.Context, *mediaTimer) {
	now := time.Now()
	t := &mediaTimer{trace: trace, start: now, since: now, phase: mediaPrepare}
	return context.WithValue(ctx, timingKey{}, t), t
}

func timerFor(ctx context.Context) *mediaTimer {
	t, _ := ctx.Value(timingKey{}).(*mediaTimer)
	return t
}

func (t *mediaTimer) enter(next mediaPhase) {
	if t == nil {
		return
	}
	now := time.Now()
	if t.phase == mediaUpload {
		// UploadReader encrypts and builds the video sidecar before POST.
		t.mu.Lock()
		post := t.firstPost
		t.firstPost = time.Time{}
		t.mu.Unlock()
		if post.After(t.since) && !post.After(now) {
			t.total[mediaPrepare] += post.Sub(t.since)
			t.since = post
		}
	}
	t.total[t.phase] += now.Sub(t.since)
	t.seen[t.phase] = true
	t.since, t.phase = now, next
}

func (t *mediaTimer) acknowledged(ack whatsmeow.SendResponse, err error) {
	// On timeout or cancellation the library can return without reporting
	// the response interval. Leave the unsplit call under send_ms.
	if t == nil || err != nil && ack.DebugTimings.Resp == 0 && ack.DebugTimings.Retry == 0 {
		return
	}
	before := t.total[mediaSend]
	t.enter(mediaAck)
	// SendMessage waits for the server. Charge this wait only to the ACK,
	// along with any reconnect/retry and our subsequent local ACK checks.
	wait := min(t.total[mediaSend]-before, max(0, ack.DebugTimings.Resp+ack.DebugTimings.Retry))
	t.total[mediaSend] -= wait
	t.total[mediaAck] += wait
}

func (t *mediaTimer) finish(out *response) {
	if t == nil || *out == nil {
		return
	}
	t.enter(mediaIdle)
	trace := t.trace
	trace.ElapsedMS = t.since.Sub(t.start).Milliseconds()
	ms := func(phase mediaPhase) *int64 {
		if !t.seen[phase] {
			return nil
		}
		return new(t.total[phase].Milliseconds())
	}
	trace.PrepareMS, trace.UploadMS = ms(mediaPrepare), ms(mediaUpload)
	trace.SendMS, trace.AckMS = ms(mediaSend), ms(mediaAck)
	trace.DownloadMS, trace.VerifyMS = ms(mediaDownloadPhase), ms(mediaVerify)
	t.mu.Lock()
	if t.attempts > 0 {
		trace.HTTPAttempts = t.attempts
		trace.HTTPMS = new(t.httpTime.Milliseconds())
	}
	t.mu.Unlock()
	if trace.ErrorType == "" {
		trace.ErrorType, _ = (*out)["error"].(string)
	}
	(*out)["media_trace"] = *trace
}

// HTTP duration is a subset of the transfer time. RoundTrip alone stops at
// the response headers; include body reads, but never capture URLs or bytes.
func (t voiceTransport) timedRoundTrip(req *http.Request) (*http.Response, error) {
	m := timerFor(req.Context())
	if m == nil {
		return t.restricted.RoundTrip(req)
	}
	start := time.Now()
	m.mu.Lock()
	m.attempts++
	if req.Method == http.MethodPost && m.firstPost.IsZero() {
		m.firstPost = start
	}
	m.mu.Unlock()
	stop := sync.OnceFunc(func() {
		m.mu.Lock()
		m.httpTime += time.Since(start)
		m.mu.Unlock()
	})
	response, err := t.restricted.RoundTrip(req)
	if err != nil || response == nil || response.Body == nil || response.Body == http.NoBody {
		stop()
	} else {
		response.Body = &timedMediaBody{response.Body, response.ContentLength, stop}
	}
	return response, err
}

type timedMediaBody struct {
	io.ReadCloser
	remaining int64
	stop      func()
}

func (b *timedMediaBody) Read(buf []byte) (int, error) {
	n, err := b.ReadCloser.Read(buf)
	// The outer limited reader can reach the expected size without another
	// Read call. Stop at that boundary, before any decryption or digest work.
	b.remaining -= int64(n)
	if err != nil || b.remaining == 0 {
		b.stop()
	}
	return n, err
}

func (b *timedMediaBody) Close() error {
	b.stop()
	return b.ReadCloser.Close()
}
