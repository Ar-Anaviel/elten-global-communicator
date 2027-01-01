// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"testing"
	"time"
)

func TestRPOverlappingVideoMissedAndVoiceInvitation(t *testing.T) {
	for _, voiceFirst := range []bool{false, true} {
		c, video := callFixture(t)
		var got []CallEvent
		c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
		now := time.Now()
		video.Timestamp = now.Add(-2 * time.Second)
		c.forwardCall(&video, now)
		missed := video
		missed.ID, missed.ParentID, missed.Timestamp, missed.EventType = "video-missed", video.ID, now, callMissed
		voice := video
		voice.ID, voice.CallType, voice.Timestamp = "voice", "voice", now
		if voiceFirst {
			c.forwardCall(&voice, now)
		}
		c.forwardCall(&missed, now)
		if !voiceFirst {
			c.forwardCall(&voice, now)
		}
		if len(got) != 3 {
			t.Fatal("lost an event in the same chat")
		}
		end, start := got[1], got[2]
		if voiceFirst {
			end, start = start, end
		}
		if !end.Video || end.State != callMissed || end.ID != got[0].ID || end.Voice || end.Rejectable ||
			start.Video || !start.Voice || !start.Rejectable || start.State != "incoming" ||
			start.ID == end.ID || start.Time != end.Time || start.Chat != end.Chat {
			t.Fatal("crossed private invitations")
		}
		stop := c.invitationStop("20", start.ID, now)
		if stop == nil {
			t.Fatal("second call is unavailable")
		}
		c.forwardCall(&missed, now)
		select {
		case <-stop:
			t.Fatal("missed video cancelled new voice")
		default:
		}
		voice.ParentID, voice.ID, voice.EventType = voice.ID, "voice-end", callEnded
		c.forwardCall(&voice, now)
		if len(got) != 4 || got[3].ID != start.ID || got[3].State != callEnded || got[3].Duration != 0 ||
			got[3].Voice || got[3].Rejectable || c.invitationStop("20", start.ID, now) != nil {
			t.Fatal("terminal voice event retained invitation or invented a duration")
		}
		select {
		case <-stop:
		default:
			t.Fatal("voice setup survived termination")
		}
	}
}

func TestRPAnswerBeforeAndAfterClaim(t *testing.T) {
	for _, claimed := range []bool{false, true} {
		c, event := callFixture(t)
		event.CallType = "voice"
		var id string
		c.SetCallHandler(func(e CallEvent) { id = e.ID })
		now := time.Now()
		c.forwardCall(&event, now)
		stop := c.invitationStop("20", id, now)
		ring := rpTestRing(t)
		if stop == nil || claimed && !c.claimInvitation("20", id, &ring, now) {
			t.Fatal("missing invitation")
		}
		event.Actor.User = "10"
		event.ParentID, event.ID, event.EventType = event.ID, "answer", "answered"
		c.forwardCall(&event, now)
		if c.claimInvitation("20", id, &ring, now) || c.matchesInvitation("20", id, &ring, now) {
			t.Fatal("accepted a consumed invitation")
		}
		select {
		case <-stop:
			if claimed {
				t.Fatal("own answer echo terminated the call")
			}
		default:
			if !claimed {
				t.Fatal("pickup on another device did not cancel pending setup")
			}
		}
		event.ID, event.EventType = "end", callEnded
		c.forwardCall(&event, now)
		select {
		case <-stop:
		default:
			t.Fatal("end without duration did not stop the call")
		}
	}
}

func TestRPWithdrawWhileWaitingForRing(t *testing.T) {
	c, event := callFixture(t)
	event.CallType = "voice"
	var id string
	c.SetCallHandler(func(e CallEvent) { id = e.ID })
	c.forwardCall(&event, time.Now())
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	in := make(chan rpSignal, 1)
	// A non-matching frame is delivered while the selected call ends.
	other := rpTestRing(t)
	other.head[5] = []byte("second-route")
	in <- other
	m := newRPMedia(nil, true)
	defer m.close()
	f := rpFeed{incoming: in, transmit: func(context.Context, []byte) error {
		t.Fatal("sent a frame on a withdrawn invitation")
		return ErrAccount
	}}
	f.pending = func(other rpSignal) error {
		other.erase()
		event.ParentID, event.ID, event.EventType = event.ID, "remote-end", callEnded
		c.forwardCall(&event, time.Now())
		return nil
	}
	if err := c.exchangeRPVoice(ctx, f, "10", "20", id, "", m); err != nil || ctx.Err() != nil {
		t.Fatal("waited for a dead invitation")
	}
	if _, duration, stage, _ := m.status(); duration != -1 || stage != "invitation" {
		t.Fatal("setup advanced without a matching invitation")
	}
}

func TestRPRosterVersionsAndRingingTimeout(t *testing.T) {
	for _, tc := range []struct {
		name, invite, state, result string
		status                      int32
	}{
		{"outgoing", "", "ringing", "missed", 7},
		{"incoming", "invitation", "ringing", "failed", 7},
		{"connecting", "", "connecting", "failed", 9},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var sent []rpSignal
			d, f := rpLateDialog(&sent)
			d.media.refreshed = true
			m := newRPMedia(nil, tc.invite != "")
			defer m.close()
			m.keys, _ = rpPair(t)
			m.advance(rpJoined)
			roster := func(version int64, status int32) error {
				return d.process(t.Context(), f, m, rpExample(t, rpFields{1: int32(6), 2: "ROOM", 3: "tx"},
					rpFields{11: rpFields{1: version, 2: rpMap{"20": rpFields{1: status}}}}))
			}
			if roster(3, tc.status) != nil || roster(2, 7) != nil || roster(3, 2) != nil || roster(-1, 2) != errRPFrame {
				t.Fatal("unexpected roster response")
			}
			if len(sent) != 3 || sent[1].op != 12 || sent[1].body.number(1) != 2 || sent[2].body.number(1) != 3 {
				t.Fatal("stale roster not acknowledged, or malformed version acknowledged")
			}
			j := rpJob{media: m, invite: tc.invite}
			start := time.Now()
			if s, _, stage, _ := m.status(); s != tc.state || stage != "joined" || j.expire(start, start.Add(65*time.Second)) {
				t.Fatal("stale participant state or premature timeout")
			}
			if !j.expire(start, start.Add(66*time.Second)) {
				t.Fatal("call outlived timeout")
			}
			if s, secs, stage, _ := m.status(); s != tc.result || secs != -1 || stage != "joined" {
				t.Fatal("incorrect timeout classification")
			}
		})
	}
}

func TestRPRosterMissingVersionIsNotZero(t *testing.T) {
	var sent []rpSignal
	d, f := rpLateDialog(&sent)
	m := newRPMedia(nil, false)
	defer m.close()
	m.keys, _ = rpPair(t)
	m.advance(rpJoined)
	roster := func(tx string, body rpFields, status int32) error {
		body[2] = rpMap{"20": rpFields{1: status}}
		return d.process(t.Context(), f, m, rpExample(t, rpFields{1: int32(6), 2: "ROOM", 3: tx}, rpFields{11: body}))
	}
	if roster("missing", rpFields{}, 2) != errRPFrame || d.rosterSeen || len(sent) != 0 {
		t.Fatal("absent version consumed roster zero")
	}
	if roster("start", rpFields{1: int64(0)}, 7) != nil {
		t.Fatal("explicit version zero rejected")
	}
	if state, _, _, _ := m.status(); state != "ringing" || !d.rosterSeen || d.rosterVersion != 0 {
		t.Fatal("lost initial participant state")
	}
	if roster("bad", rpFields{1: "not-a-number"}, 2) != errRPFrame || roster("end", rpFields{1: int64(1)}, 1) != nil {
		t.Fatal("incorrect version validation")
	}
	if state, _, _, _ := m.status(); state != "ended" || len(sent) != 2 || sent[0].body.number(1) != 0 || sent[1].body.number(1) != 1 {
		t.Fatal("newer end ignored after ringing")
	}
}

func TestRPWaitingForOneInvitationPreservesAnother(t *testing.T) {
	c, event := callFixture(t)
	event.CallType = "voice"
	var invites []string
	c.SetCallHandler(func(e CallEvent) { invites = append(invites, e.ID) })
	c.forwardCall(&event, time.Now())
	event.ID, event.ServerInfoData = "other", "other-route"
	c.forwardCall(&event, time.Now())
	if len(invites) != 2 {
		t.Fatal("missing private invitations")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	in := make(chan rpSignal, 3)
	jobs := make(chan *rpJob)
	var sent []rpSignal
	f := rpFeed{incoming: in, transmit: func(_ context.Context, b []byte) error {
		s, err := parseRPSignal(b)
		sent = append(sent, s)
		return err
	}}
	exit := make(chan error, 1)
	go func() { exit <- c.serveRP(ctx, f, "10", jobs) }()
	defer func() { cancel(); <-exit }()
	for i, invite := range invites {
		j := &rpJob{peer: "20", invite: invite, complete: make(chan struct{})}
		select {
		case jobs <- j:
		case <-ctx.Done():
			t.Fatal("listener unavailable")
		}
		if i == 0 {
			other := rpTestRing(t)
			other.head[2], other.head[5] = []byte("OTHER"), []byte("other-route")
			in <- other
			// A dismissal for the wrong recipient must not kill either job.
			in <- rpExample(t, rpFields{1: int32(5), 2: "OTHER", 3: "dismiss", 17: "99"}, rpFields{10: rpFields{}})
			in <- rpTestRing(t)
		}
		select {
		case <-j.complete:
		case <-ctx.Done():
			t.Fatal("lost pending invitation")
		}
		if !j.rejected {
			t.Fatal("decline failed")
		}
	}
	if len(sent) != 4 || sent[0].op != 9 || sent[1].op != 9 || sent[2].op != 5 || sent[3].op != 5 ||
		sent[2].head.text(2) != "ROOM:test" || sent[3].head.text(2) != "OTHER" ||
		sent[0].head.text(9) != sent[3].head.text(9) || sent[1].head.text(9) != sent[2].head.text(9) {
		t.Fatal("crossed receipt and response or repeated a receipt")
	}
}
