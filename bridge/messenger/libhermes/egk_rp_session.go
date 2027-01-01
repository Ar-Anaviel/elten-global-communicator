// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"encoding/hex"
	"errors"
	"sync"
	"sync/atomic"
	"time"
)

// A login has one signalling socket and at most one active call.
// Opening the socket never creates a WebRTC peer, opens a device, sends a
// join request or contacts a TURN server. Only user actions can do that.
type VoiceSession struct {
	mu      sync.Mutex
	core    *Core
	owner   string
	stop    context.CancelFunc
	stopped chan struct{}
	jobs    chan *rpJob
	current *rpJob
	last    string
}

type rpJob struct {
	ticket, peer, invite, groupID string
	media                         *rpMedia
	heartbeat                     atomic.Int64
	complete                      chan struct{}
	rejected                      bool
}

var rpStart = time.Now()

func (j *rpJob) renew() { j.heartbeat.Store(time.Since(rpStart).Nanoseconds()) }

func (v *VoiceSession) Listen(c *Core) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if c == nil || c.Ended() {
		return
	}
	c.mu.Lock()
	login := c.connCtx
	c.mu.Unlock()
	if login == nil || login.Err() != nil {
		return
	}
	owner := c.Owner()
	if !callNumericID(owner) {
		return
	}
	// A temporary disconnect between sign-in and the first snapshot must
	// not disable incoming calls. Only restart a stopped listener for the
	// same login. Never carry an invitation or a live job to another user.
	if v.core != nil {
		if v.core != c || v.owner != owner {
			return
		}
		select {
		case <-v.stopped:
			v.stop()
		default:
			return
		}
	}
	ctx, cancel := context.WithCancel(login)
	v.core, v.owner, v.stop = c, owner, cancel
	v.jobs = make(chan *rpJob)
	v.stopped = make(chan struct{})
	go v.listen(ctx, c, owner, v.jobs, v.stopped)
}

func (v *VoiceSession) listen(ctx context.Context, c *Core, owner string, jobs <-chan *rpJob, stopped chan struct{}) {
	defer close(stopped)
	defer func() { _ = recover() }()
	delay := time.Second
	for ctx.Err() == nil && !c.Ended() && c.Owner() == owner {
		started := time.Now()
		online := c.Online()
		if online {
			_ = c.runRPSignalling(ctx, owner, func(ctx context.Context, f rpFeed) error {
				return c.serveRP(ctx, f, owner, jobs)
			})
		}
		// Waiting for the chat transport only reads local state. Back off
		// on actual gateway failures, never on a long spell offline.
		if !online || time.Since(started) > time.Minute {
			delay = time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
			if online {
				delay = min(30*time.Second, 2*delay)
			}
		}
	}
}

func (v *VoiceSession) Close() {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.current != nil {
		v.current.media.finish("ended", nil)
	}
	if v.stop != nil {
		v.stop()
		<-v.stopped
	}
	v.core, v.current, v.stop, v.jobs, v.stopped = nil, nil, nil, nil, nil
	v.owner, v.last = "", ""
}

func (v *VoiceSession) Request(c *Core, owner, ticket, action, peer, invite string, pcm []byte, muted ...int) (string, int, []byte, string, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if c == nil || c != v.core || v.owner != owner || owner != c.Owner() || len(ticket) != 32 ||
		(len(pcm) > 0 && (action != "audio" || len(pcm) != 1920)) {
		return "", -1, nil, "", ErrAccount
	}
	if _, err := hex.DecodeString(ticket); err != nil {
		return "", -1, nil, "", ErrAccount
	}
	j := v.current
	switch action {
	case "dial", "dial_group", "accept", "decline":
		if ticket == v.last || !c.Online() || !c.voiceReady() || (action == "dial") != (invite == "") {
			return "", -1, nil, "", ErrAccount
		}
		if !c.voiceTarget(owner, peer, invite, action) {
			if action == "dial_group" {
				return "", -1, nil, "", ErrGroupUnavailable
			}
			return "", -1, nil, "", ErrAccount
		}
		var groupID string
		if action == "dial_group" {
			groupID, invite = invite, ""
		} else if invite != "" && !c.matchesCallKind(peer, invite, action, time.Now()) {
			return "", -1, nil, "", ErrAccount
		}
		if j != nil {
			select {
			case <-j.complete:
			default:
				return "", -1, nil, "", ErrPending
			}
		}
		if action == "decline" {
			return v.decline(peer, invite, ticket)
		}
		j = &rpJob{ticket: ticket, peer: peer, invite: invite, groupID: groupID, media: newRPMedia(c, invite != ""), complete: make(chan struct{})}
		j.renew()
		select {
		case v.jobs <- j:
			v.current, v.last = j, ticket
		case <-v.stopped:
			j.media.finish("failed", ErrAccount)
			return "", -1, nil, "", ErrAccount
		case <-time.After(4 * time.Second):
			j.media.finish("failed", ErrPending)
			return "", -1, nil, "", ErrPending
		}
	case "poll", "audio", "end":
		if j == nil || ticket != j.ticket || peer != "" || invite != "" {
			return "", -1, nil, "", ErrAccount
		}
		if action == "end" {
			j.media.finish("ended", nil)
			_, duration, stage, _ := j.media.status()
			return "ended", duration, nil, stage, nil
		}
		if !c.Online() {
			j.media.finish("failed", ErrAccount)
			return "", -1, nil, "", ErrAccount
		}
		j.renew()
	default:
		return "", -1, nil, "", ErrAccount
	}
	var audio []byte
	if action == "audio" {
		var err error
		audio, err = j.media.exchange(pcm, muted...)
		if err != nil {
			j.media.finish("failed", nil)
		}
	}
	state, seconds, stage, err := j.media.status()
	if state != "connected" {
		clear(audio)
		audio = nil
	}
	return state, seconds, audio, stage, err
}

func (v *VoiceSession) decline(peer, invite, ticket string) (string, int, []byte, string, error) {
	// Rejection consumes the exact same pending invitation as acceptance.
	// It must not create an SDP offer or prepare microphone capture.
	j := &rpJob{ticket: ticket, peer: peer, invite: invite, complete: make(chan struct{})}
	start := time.NewTimer(3 * time.Second)
	defer start.Stop()
	select {
	case v.jobs <- j:
	case <-v.stopped:
		return "", -1, nil, "", ErrAccount
	case <-start.C:
		return "", -1, nil, "", ErrPending
	}
	v.last = ticket
	select {
	case <-v.stopped:
		return "", -1, nil, "", ErrAccount
	case <-j.complete:
		if !j.rejected {
			return "", -1, nil, "", ErrAccount
		}
		return "declined", -1, nil, "", nil
	}
}

func (j *rpJob) watch(ctx context.Context) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	start := time.Now()
	for {
		select {
		case <-ctx.Done():
			j.media.finish("failed", nil)
			return
		case <-j.media.stop:
			return
		case now := <-ticker.C:
			if time.Since(rpStart)-time.Duration(j.heartbeat.Load()) > 12*time.Second {
				j.media.finish("ended", nil)
				return
			}
			if j.expire(start, now) {
				return
			}
		}
	}
}

func (j *rpJob) expire(start, now time.Time) bool {
	j.media.mu.Lock()
	connected, disconnected, state := j.media.connected, j.media.disconnected, j.media.state
	j.media.mu.Unlock()
	if !disconnected.IsZero() && now.Sub(disconnected) > 15*time.Second {
		j.media.finish("failed", nil)
		return true
	}
	if !connected.IsZero() || now.Sub(start) <= 65*time.Second {
		return false
	}
	if j.invite == "" && state == "ringing" {
		j.media.finish("missed", nil)
	} else {
		j.media.finish("failed", nil)
	}
	return true
}

func (c *Core) handleRP(ctx context.Context, f rpFeed, owner string, j *rpJob) {
	defer close(j.complete)
	m := j.media
	if m == nil {
		j.rejected = c.declineRP(ctx, f, owner, j.peer, j.invite) == nil
		return
	}
	defer m.close()
	defer func() {
		if recover() != nil {
			m.finish("failed", ErrEncryption)
		}
	}()
	if j.groupID == "" && !c.voiceTarget(owner, j.peer, j.invite, "accept") {
		m.finish("failed", ErrAccount)
		return
	}
	go j.watch(ctx)
	err := c.exchangeRPVoice(ctx, f, owner, j.peer, j.invite, j.groupID, m)
	switch {
	case errors.Is(err, ErrGroupUnavailable), errors.Is(err, ErrGroupChanged):
		m.finish("failed", err)
	case errors.Is(err, ErrEncryption):
		m.finish("failed", ErrEncryption)
	case err != nil:
		m.finish("failed", nil)
	default:
		m.finish("ended", nil)
	}
}
