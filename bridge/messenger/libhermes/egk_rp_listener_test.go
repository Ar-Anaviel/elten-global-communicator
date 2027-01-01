// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"github.com/pion/webrtc/v4"
	"strings"
	"testing"
	"time"
)

func TestRPListenerAfterOfflineSignIn(t *testing.T) {
	c, _ := callFixture(t)
	login, cancel := context.WithCancel(t.Context())
	c.connCtx = login
	defer cancel()
	var v VoiceSession
	defer v.Close()
	v.Listen(c)
	first := v.stopped
	if first == nil {
		t.Fatal("offline login has no listener")
	}
	v.Listen(c)
	if first != v.stopped {
		t.Fatal("snapshot duplicated the listener")
	}
	cancel()
	select {
	case <-first:
	case <-time.After(2 * time.Second):
		t.Fatal("listener survived sign-out")
	}
	v.Listen(c)
	if first != v.stopped {
		t.Fatal("restarted on expired login")
	}
	c.connCtx = t.Context()
	v.Listen(c)
	if v.stopped == first || v.stopped == nil {
		t.Fatal("listener did not restart after reconnect")
	}
}

func TestRPDeclinePrivateRing(t *testing.T) {
	c, event := callFixture(t)
	event.CallType = "voice"
	var id string
	c.SetCallHandler(func(e CallEvent) { id = e.ID })
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	incoming := make(chan rpSignal, 3)
	jobs := make(chan *rpJob)
	frames := make(chan rpSignal, 4)
	exit := make(chan error, 1)
	feed := rpFeed{incoming: incoming, transmit: func(_ context.Context, b []byte) error {
		frame, err := parseRPSignal(b)
		if err == nil {
			frames <- frame
		}
		return err
	}}
	go func() { exit <- c.serveRP(ctx, feed, "10", jobs) }()
	// Transport can precede the matching FBCallEvent. No automatic join.
	incoming <- rpTestRing(t)
	var ack rpSignal
	select {
	case ack = <-frames:
	case <-ctx.Done():
		t.Fatal("no receipt")
	}
	if ack.op != 9 || ack.head.text(9) == "" || len(frames) != 0 {
		t.Fatal("unexpected automatic operation")
	}
	c.forwardCall(&event, time.Now())
	if id == "" {
		t.Fatal("unmatched event")
	}
	job := &rpJob{peer: "20", invite: id, complete: make(chan struct{})}
	select {
	case jobs <- job:
	case <-ctx.Done():
		t.Fatal("no listener")
	}
	select {
	case <-job.complete:
	case <-ctx.Done():
		t.Fatal("decline timeout")
	}
	if !job.rejected || job.media != nil || len(frames) != 1 {
		t.Fatal("decline started media")
	}
	hangup := <-frames
	if hangup.op != 5 || hangup.body.number(1) != 0 || hangup.head.text(9) != ack.head.text(9) || hangup.head.text(2) != "ROOM:test" {
		t.Fatal("bad decline")
	}
	cancel()
	<-exit
}

func TestRPSessionLeaseAndIsolation(t *testing.T) {
	c, _ := callFixture(t)
	v := VoiceSession{core: c, owner: "10", current: &rpJob{ticket: strings.Repeat("a", 32), media: newRPMedia(c, false)}}
	j := v.current
	if _, _, _, _, err := v.Request(c, "10", strings.Repeat("b", 32), "end", "", "", nil); err != ErrAccount {
		t.Fatal("foreign ticket ended call")
	}
	if _, _, _, _, err := v.Request(c, "20", j.ticket, "end", "", "", nil); err != ErrAccount {
		t.Fatal("foreign login")
	}
	if st, _, stage, _ := j.media.status(); st != "dialling" || stage != "offer" {
		t.Fatal("stale request changed current session")
	}
	j.heartbeat.Store(time.Since(rpStart).Nanoseconds() - int64(30*time.Second))
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	j.watch(ctx)
	if st, seconds, stage, _ := j.media.status(); st != "ended" || seconds != -1 || stage != "offer" {
		t.Fatal("stale heartbeat")
	}
	v.Close()
	v.Close()
}

func TestRPNoAudioBeforeAuthenticationAndDuration(t *testing.T) {
	m := newRPMedia(nil, false)
	m.transport(webrtc.PeerConnectionStateConnected)
	if out, err := m.exchange(make([]byte, 1920)); err != nil || len(out) != 0 {
		t.Fatal("audio before keys")
	}
	if state, seconds, _, _ := m.status(); state == "connected" || seconds != -1 {
		t.Fatal("counted ring time")
	}
	m.mu.Lock()
	m.connected = time.Now().Add(-80 * time.Second)
	m.state = "connected"
	m.stage = rpConnected
	m.mu.Unlock()
	m.finish("ended", nil)
	m.finish("failed", ErrEncryption)
	if state, seconds, stage, err := m.status(); state != "ended" || seconds != 80 || stage != "connected" || err != nil {
		t.Fatal("duration or late failure changed state")
	}
}
