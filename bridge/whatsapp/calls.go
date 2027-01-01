package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"regexp"
	"sync"
	"time"

	"egc.local/sessionvault/notify"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const ringLifetime = time.Minute

var callToken = regexp.MustCompile(`^[a-f0-9]{32}$`)

func newCallToken() string {
	var token [16]byte
	rand.Read(token[:])
	return hex.EncodeToString(token[:])
}

// Keep network IDs and routing details inside this session. A new random token
// prevents a delayed GUI action from matching a later session or a reused ID.
type incomingCall struct {
	id, chat, name string
	account        string
	creator, alt   types.JID
	group          types.JID
	groupThread    *conversation
	pendingNotice  bool
	start          time.Time
	video          bool
	muted          bool
	rejectable     bool
	rejecting      bool
	done           bool
	timer          *time.Timer
	offer          *events.CallOffer
	accepting      bool
}

type callTracker struct {
	mu       sync.Mutex
	offers   map[string]*incomingCall
	delivery *notify.Delivery[response]
	reject   func(context.Context, types.JID, string) error
}

func (t *callTracker) setWriter(write func(response) error) {
	if write != nil {
		t.delivery = notify.New(func(event response) { _ = write(event) })
	}
}

func (c *incomingCall) matches(jid types.JID) bool {
	jid = jid.ToNonAD()
	return user(jid) && (jid == c.creator || jid == c.alt)
}

// Called with calls.mu held. Never hold the archive lock across pipe or network I/O.
func (s *session) signalCall(c *incomingCall, state string, at time.Time) {
	if c.done {
		return
	}
	if state != "incoming" {
		c.offer = nil
		c.groupThread = nil
		c.done = true
		if c.timer != nil {
			c.timer.Stop()
		}
	}
	if !s.stopping.Load() {
		event := response{"event": "call", "id": c.id, "chat": c.chat, "name": c.name,
			"state": state, "video": c.video, "time": at.Unix(), "rejectable": c.rejectable && !c.done}
		if !c.group.IsEmpty() {
			event["group"] = true
		}
		if c.muted {
			event["muted"] = true
		}
		if c.offer != nil {
			event["voice"] = true
		}
		s.calls.delivery.Send(event)
	}
}

func (s *session) resetCalls() {
	s.voice.disconnect()
	s.calls.mu.Lock()
	defer s.calls.mu.Unlock()
	for _, c := range s.calls.offers {
		s.signalCall(c, "ended", time.Now())
	}
	// Reconnect can replay an offer from before the interruption. Keep the
	// completed entries until the normal age check would also discard it.
	if s.stopping.Load() {
		s.calls.offers = nil
	}
}

func callOutcome(reason string) string {
	switch reason {
	case "timeout", "missed", "no_answer":
		return "missed"
	case "accepted_elsewhere", "accept", "answered", "picked_up_elsewhere":
		return "answered"
	case "rejected_elsewhere", "reject", "declined":
		return "declined"
	default:
		return "ended"
	}
}

func (s *session) callEvent(raw any, now time.Time) {
	var m types.BasicCallMeta
	var offer *events.CallOffer
	state := "incoming"
	video, notice, endedOffer, pendingNotice := false, false, false, false
	switch e := raw.(type) {
	case *events.CallOffer:
		m = e.BasicCallMeta
		if e.Data != nil {
			// A linked device can receive the outcome of a private call in
			// another offer. Handle it before suppressing duplicate invitations.
			attrs := e.Data.AttrGetter()
			reason := attrs.OptionalString("terminate_reason")
			endedOffer = attrs.OptionalBool("is_call_ended") || reason != ""
			if !attrs.OK() {
				return
			}
			if endedOffer {
				state = callOutcome(reason)
				break
			}
			routed, media := routedOffer(e)
			if routed == nil {
				return
			}
			m = routed.BasicCallMeta
			video = media == "video"
			if media == "audio" {
				offer = routed
			}
		}
	case *events.CallOfferNotice:
		m, video, notice = e.BasicCallMeta, e.Media == "video", true
		if e.Type == "group" && m.GroupJID.IsEmpty() {
			return
		}
		pendingNotice = e.Media == "audio" && (m.GroupJID.IsEmpty() || e.Type == "group")
	case *events.CallAccept:
		m, state = e.BasicCallMeta, "answered"
	case *events.CallReject:
		m, state = e.BasicCallMeta, "declined"
	case *events.CallTerminate:
		m, state = e.BasicCallMeta, callOutcome(e.Reason)
	default:
		return
	}
	if !validID(m.CallID) || !user(m.CallCreator) || m.From.IsEmpty() || m.Timestamp.After(now.Add(10*time.Second)) {
		return
	}
	t := &s.calls
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.delivery == nil || s.stopping.Load() || s.status() != "ready" {
		return
	}
	if state != "incoming" {
		c := t.offers[m.CallID]
		if c == nil || c.done || m.Timestamp.Before(c.start) || !c.matches(m.CallCreator) ||
			(endedOffer && !c.group.IsEmpty()) ||
			(!m.GroupJID.IsEmpty() && m.GroupJID != c.group) ||
			(!c.matches(m.From) && !s.self(m.From) && !c.groupSource(m)) {
			return
		}
		s.signalCall(c, state, m.Timestamp)
		return
	}
	if now.Sub(m.Timestamp) >= ringLifetime || s.self(m.CallCreator) || s.self(m.From) ||
		(!m.GroupJID.IsEmpty() && (m.GroupJID.Server != types.GroupServer || historyAddress(m.GroupJID.String()) != m.GroupJID)) {
		return
	}
	if prev := t.offers[m.CallID]; prev != nil {
		if now.Sub(prev.start) >= ringLifetime {
			s.signalCall(prev, "ended", now)
		} else if offer != nil && !prev.video {
			s.upgradeNotice(prev, offer, now)
		}
		return
	}
	// Retain terminal IDs until their offers are too old to ring on replay.
	for key, prev := range t.offers {
		if now.Sub(prev.start) >= ringLifetime {
			s.signalCall(prev, "ended", now)
			delete(t.offers, key)
		}
	}
	if len(t.offers) >= 64 {
		return
	}
	c := &incomingCall{creator: m.CallCreator.ToNonAD(), group: m.GroupJID, start: m.Timestamp, video: video, pendingNotice: pendingNotice}
	if !s.identifyCaller(c, m, now) {
		return
	}
	c.rejectable = !notice && c.group.IsEmpty() && t.reject != nil
	if offer != nil && s.canOfferVoice(c, offer) {
		c.offer = offer
	}
	c.id = newCallToken()
	if t.offers == nil {
		t.offers = make(map[string]*incomingCall)
	}
	t.offers[m.CallID] = c
	c.timer = time.AfterFunc(ringLifetime-now.Sub(c.start), func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		if t.offers[m.CallID] == c {
			s.signalCall(c, "ended", time.Now())
		}
	})
	s.signalCall(c, state, m.Timestamp)
}

// calls.mu is held. A notice may precede the actionable offer. Preserve
// the original token and deadline and never signal a second invitation.
func (s *session) upgradeNotice(c *incomingCall, ev *events.CallOffer, now time.Time) {
	if !c.pendingNotice || c.done || c.accepting || c.rejecting || c.offer != nil || c.group != ev.GroupJID ||
		c.creator != ev.CallCreator.ToNonAD() || ev.Timestamp.Before(c.start) || ev.Timestamp.Sub(c.start) >= ringLifetime {
		return
	}
	if c.group.IsEmpty() {
		current := &incomingCall{creator: c.creator}
		if !s.identifyCaller(current, ev.BasicCallMeta, now) || current.account != c.account ||
			current.chat != c.chat || current.alt != c.alt || current.name != c.name {
			return
		}
	}
	if !s.canOfferVoice(c, ev) {
		return
	}
	c.offer, c.pendingNotice = ev, false
	c.rejectable = c.group.IsEmpty() && s.calls.reject != nil
	s.signalCall(c, "incoming", c.start)
}

func (s *session) identifyCaller(c *incomingCall, m types.BasicCallMeta, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	c.account = s.account
	c.alt = s.book.aliases[c.creator]
	if c.alt.IsEmpty() && user(m.CallCreatorAlt) && m.CallCreatorAlt.Server != c.creator.Server && !s.self(m.CallCreatorAlt) {
		c.alt = m.CallCreatorAlt.ToNonAD()
	}
	if c.group.IsEmpty() && !c.matches(m.From) || !c.group.IsEmpty() && m.From.ToNonAD() != c.creator && !c.groupSource(m) {
		return false
	}
	if s.book.locked[c.creator] || s.book.locked[c.alt] || s.book.locked[c.group] {
		return false
	}
	jid := c.creator
	if !c.group.IsEmpty() {
		jid = c.group
	} else if s.book.lookup(jid) == nil && !c.alt.IsEmpty() && s.book.lookup(c.alt) != nil {
		jid = c.alt
	}
	if thread := s.book.lookup(jid); thread != nil {
		c.chat, c.name = thread.ID, cleanName(thread.Title)
		if !c.group.IsEmpty() {
			c.groupThread = thread
		}
		c.muted = thread.muteUntil == -1 || thread.muteUntil > now.Unix()
	}
	if c.name == "" {
		c.name = cleanName(s.book.name(jid), s.book.name(c.creator), s.book.name(c.alt))
	}
	return true
}

func (s *session) rejectCall(ctx context.Context, token string) response {
	t := &s.calls
	t.mu.Lock()
	defer t.mu.Unlock()
	for key, c := range t.offers {
		if c.id != token || !c.rejectable || c.done || c.rejecting || c.accepting || time.Since(c.start) >= ringLifetime ||
			s.stopping.Load() || s.status() != "ready" {
			continue
		}
		c.rejecting = true
		t.mu.Unlock()
		err := t.reject(ctx, c.creator, key)
		t.mu.Lock()
		c.rejecting = false
		if err != nil {
			return networkFailure(err)
		}
		if t.offers[key] == c {
			s.signalCall(c, "declined", time.Now())
		}
		return response{"ok": true}
	}
	return fail("unavailable")
}
