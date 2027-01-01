package main

import (
	"context"
	"sync"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type voiceBackend interface {
	supports(*events.CallOffer) bool
	dial(context.Context, types.JID) voiceLink
	dialGroup(context.Context, types.JID, []string, func() bool) voiceLink
	prepare(*events.CallOffer) voiceLink
}

// No call keys, addresses, media servers or peer-supplied errors cross the UI pipe.
type voiceLink interface {
	answer() bool
	attach(*voicePCM)
	state() string
	stop(hangup bool)
}

type voiceSession struct {
	engine voiceBackend
	mu     sync.Mutex
	active *voiceAttempt
}

type voiceAttempt struct {
	ticket         string
	link           voiceLink
	roster         *voiceRoster
	pcm            voicePCM
	timer          *time.Timer
	started, alive time.Time
	connected      bool
	incoming       bool
}

func (q request) startsVoiceCall() bool {
	return q.Action == "dial" || q.Action == "dial_group" || q.Action == "accept" || q.Action == "join_group"
}

func (q request) validVoiceCall() bool {
	if !callToken.MatchString(q.Account) || !callToken.MatchString(q.Ticket) {
		return false
	}
	base := request{Op: "voice_call", Action: q.Action, Ticket: q.Ticket, Account: q.Account}
	switch q.Action {
	case "dial", "dial_group":
		base.Chat = q.Chat
		return q == base && validID(q.Chat)
	case "accept", "join_group":
		base.Chat, base.ID = q.Chat, q.ID
		return q == base && validID(q.Chat) && callToken.MatchString(q.ID)
	case "poll", "end":
		return q == base
	case "audio":
		base.Audio = q.Audio
		return q == base && (q.Audio == nil || len(*q.Audio) == pcmBytes)
	default:
		return false
	}
}

// s.mu is held. A private conversation already identified by a LID needs
// no phone lookup. Never use an arbitrary number supplied by the UI.
func (s *session) privatePeer(account, chat string) types.JID {
	t := s.book.chats[chat]
	if s.phase != "ready" || s.account != account || s.stopping.Load() || t == nil || t.ID != chat ||
		!user(t.chat) || t.archived || t.ReadOnly || t.privateHistory || s.client == nil || s.client.Store == nil ||
		s.book.locked[t.chat] || s.self(t.chat) {
		return types.EmptyJID
	}
	peer := t.chat
	if peer.Server != types.HiddenUserServer {
		peer = s.book.aliases[peer]
	}
	if peer.Server != types.HiddenUserServer || !user(peer) || s.self(peer) || s.book.locked[peer] ||
		s.book.locked[s.book.aliases[peer]] || (peer != t.chat && s.book.aliases[peer] != t.chat) {
		return types.EmptyJID
	}
	return peer
}

func (s *session) handleVoiceCall(q request) response {
	v := &s.voice
	if v.engine == nil {
		return fail("unsupported")
	}
	s.mu.Lock()
	phase := s.phase
	valid := phase == "ready" && s.account == q.Account && !s.stopping.Load()
	s.mu.Unlock()
	if terminalPhase(phase) {
		return fail(phase)
	}
	if !valid {
		return fail("offline")
	}
	if q.startsVoiceCall() {
		return s.startVoiceCall(q)
	}
	v.mu.Lock()
	a := v.active
	if a == nil || a.ticket != q.Ticket || a.link == nil {
		v.mu.Unlock()
		return fail("unavailable")
	}
	state := a.link.state()
	a.alive = time.Now()
	hangup := q.Action == "end"
	if state == "connected" {
		a.connected = true
	}
	if !a.connected && time.Since(a.started) > 75*time.Second && (state == "dialling" || state == "ringing" || state == "connecting") {
		hangup = true
		state = "missed"
	}
	// Once we accepted an invitation, a media failure cannot be a missed call.
	if state == "missed" && (a.incoming || a.connected) {
		state = "failed"
	}
	if q.Action == "end" {
		state = "ended"
	}
	result := response{"ok": true, "ticket": a.ticket, "state": state}
	switch state {
	case "connected":
		if q.Action == "audio" {
			if data := a.pcm.exchange(q.Audio); data != nil {
				result["audio"] = data
			}
		}
		if a.roster != nil {
			a.roster.refresh(s, a.alive, result)
		}
	case "dialling", "ringing", "connecting":
	case "ended", "missed", "declined", "failed":
		v.active = nil
		v.mu.Unlock()
		a.close(hangup || state == "failed")
		return result
	default:
		v.active = nil
		v.mu.Unlock()
		a.close(true)
		return fail("service")
	}
	v.mu.Unlock()
	return result
}

func (s *session) startVoiceCall(q request) response {
	v := &s.voice
	v.mu.Lock()
	if v.active != nil {
		v.mu.Unlock()
		return fail("busy")
	}
	a := &voiceAttempt{ticket: q.Ticket, started: time.Now(), incoming: q.Action == "accept" || q.Action == "join_group"}
	v.active = a
	v.mu.Unlock()
	var link voiceLink
	switch q.Action {
	case "dial":
		s.mu.Lock()
		peer := s.privatePeer(q.Account, q.Chat)
		s.mu.Unlock()
		if !peer.IsEmpty() {
			ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
			link = v.engine.dial(ctx, peer)
			cancel()
		}
	case "dial_group":
		link = s.dialVoiceGroup(q, a)
	case "join_group":
		link = s.joinVoiceGroup(q, a)
	case "accept":
		link = s.answerVoice(q, a)
	}
	if link != nil {
		link.attach(&a.pcm)
	}
	v.mu.Lock()
	if link == nil || v.active != a || s.stopping.Load() || s.ctx.Err() != nil {
		if v.active == a {
			v.active = nil
		}
		v.mu.Unlock()
		if link != nil {
			link.stop(true)
		}
		a.pcm.Close()
		if (q.Action == "dial_group" || q.Action == "join_group") && link == nil {
			return fail("group_unavailable")
		}
		return fail("unavailable")
	}
	a.link = link
	a.alive = time.Now()
	a.timer = time.AfterFunc(voiceLease, func() { v.checkLease(a) })
	v.mu.Unlock()
	return s.handleVoiceCall(request{Action: "poll", Account: q.Account, Ticket: q.Ticket})
}

// Revalidate the invitation both before preparing the relay and immediately
// before answering. The chat can become locked while the offer is open.
// The caller holds calls.mu.
func (s *session) mayAnswer(q request, selected *incomingCall, offer *events.CallOffer) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	thread := s.book.chats[q.Chat]
	if offer == nil || selected.offer != offer || selected.video || selected.account != q.Account ||
		selected.done || time.Since(selected.start) >= ringLifetime ||
		s.phase != "ready" || s.account != q.Account || s.stopping.Load() || selected.chat != q.Chat ||
		s.calls.offers[offer.CallID] != selected {
		return false
	}
	if !selected.group.IsEmpty() {
		return s.groupVoiceAllowed(selected, offer)
	}
	return thread != nil && !thread.archived && !thread.privateHistory && !thread.ReadOnly &&
		selected.matches(thread.chat) && !s.book.locked[thread.chat] &&
		!s.book.locked[selected.creator] && !s.book.locked[selected.alt]
}

func (s *session) answerVoice(q request, attempt *voiceAttempt) voiceLink {
	t := &s.calls
	t.mu.Lock()
	var selected *incomingCall
	var offer *events.CallOffer
	for _, c := range t.offers {
		if c.id == q.ID && c.chat == q.Chat && !c.accepting && !c.rejecting && s.mayAnswer(q, c, c.offer) {
			selected, offer = c, c.offer
			c.accepting = true
			break
		}
	}
	t.mu.Unlock()
	if selected == nil {
		return nil
	}
	link := s.voice.engine.prepare(offer)
	t.mu.Lock()
	valid := link != nil && s.mayAnswer(q, selected, offer)
	t.mu.Unlock()

	answered := valid && link.answer()
	t.mu.Lock()
	selected.accepting = false
	if !answered || selected.done {
		// Stop the local ringtone on failure. Preserve an outcome already
		// reported by WhatsApp (for example pickup on another device).
		s.signalCall(selected, "ended", time.Now())
		t.mu.Unlock()
		if link != nil {
			link.stop(answered)
		}
		return nil
	}
	if source, ok := link.(voiceRosterSource); ok && selected.groupThread != nil {
		attempt.roster = &voiceRoster{source: source, account: q.Account, group: selected.group, thread: selected.groupThread}
	}
	selected.done, selected.offer, selected.groupThread = true, nil, nil
	if selected.timer != nil {
		selected.timer.Stop()
	}
	t.mu.Unlock()
	return link
}

// The GUI renews this lease even when both microphones are muted.
const voiceLease = 12 * time.Second

func (v *voiceSession) checkLease(a *voiceAttempt) {
	v.mu.Lock()
	if v.active != a {
		v.mu.Unlock()
		return
	}
	if wait := voiceLease - time.Since(a.alive); wait > 0 {
		a.timer.Reset(wait)
		v.mu.Unlock()
		return
	}
	v.active = nil
	v.mu.Unlock()
	a.close(true)
}

func (v *voiceSession) disconnect() {
	v.mu.Lock()
	a := v.active
	v.active = nil
	ready := a != nil && a.link != nil
	v.mu.Unlock()
	if ready {
		a.close(false)
	}
}

func (a *voiceAttempt) close(hangup bool) {
	a.timer.Stop()
	a.pcm.Close()
	a.link.stop(hangup)
}
