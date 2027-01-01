// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"maps"
	"math/big"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Multiway RP v5 field numbers are based on the public protocol reference:
// https://github.com/MN1356/MessengerX/tree/7f216034389adbdd6f2f74a65cb48792b764dbac/backend/internal/client
// FBCallEvent is an independent notification channel, never an SDP offer.
type rpSignal struct {
	head           rpFields
	op             int16
	body           rpFields
	receiptSession string
}

func parseRPSignal(frame []byte) (rpSignal, error) {
	var envelope, head, body rpFields
	if readRP(frame, &envelope) != nil {
		return rpSignal{}, errRPFrame
	}
	raw := envelope.binary(1)
	defer clear(raw)
	if readRP(raw, &head, &body) != nil || len(body) > 1 || head.number(1) < 0 || len(head.binary(3)) > 128 ||
		len(head.binary(2)) > 512 || len(head.binary(5)) > 8192 {
		return rpSignal{}, errRPFrame
	}
	s := rpSignal{head: head}
	for op := range body {
		s.op, s.body = op, body.fields(op)
		if s.body == nil {
			return rpSignal{}, errRPFrame
		}
	}
	return s, nil
}

func frameRP(head, body rpFields) ([]byte, error) {
	raw, err := writeRP(head, body)
	if err != nil {
		return nil, err
	}
	defer clear(raw)
	return writeRP(rpFields{1: raw, 2: int32(1)})
}

func rpID() (string, error) {
	n, err := rand.Int(rand.Reader, big.NewInt(9_000_000_000))
	if err != nil {
		return "", err
	}
	return strconv.FormatInt(1_000_000_000+n.Int64(), 10), nil
}

type rpDialog struct {
	group                *rpGroup
	owner, peer, session string
	room, pending        string
	route                []byte
	ringTx               string
	seq                  int64
	joined, closed       bool
	rosterSeen           bool
	rosterVersion        int64
	media                rpTrackState
	keyTx                string
	keyDigest            [sha256.Size]byte
}

// Direct calls never use a group thread as the person's identifier.
func (c *Core) privateVoicePeer(owner, peer string) error {
	if c.Ended() || !callNumericID(owner) || c.Owner() != owner {
		return ErrAccount
	}
	t, err := c.directDestination(owner, peer)
	if err != nil || t == nil || !t.Type.IsWhatsApp() {
		return ErrAccount
	}
	return nil
}

func (c *Core) newRPDialog(owner, peer, invitation string, ring *rpSignal, now time.Time) (*rpDialog, error) {
	group := c.ringGroup(owner, peer, ring)
	if group == nil {
		if err := c.privateVoicePeer(owner, peer); err != nil {
			return nil, err
		}
	}
	session, err := rpID()
	if err != nil {
		return nil, err
	}
	d := &rpDialog{owner: owner, peer: peer, session: session}
	if ring == nil && invitation == "" {
		return d, nil
	}
	if ring == nil || invitation == "" {
		return nil, ErrAccount
	}
	if !c.matchesInvitation(peer, invitation, ring, now) {
		return nil, ErrAccount
	}
	d.room, d.route = ring.head.text(2), bytes.Clone(ring.head.binary(5))
	d.ringTx = ring.head.text(3)
	if group != nil {
		d.peer, d.group = ring.body.text(1), group
	}
	return d, nil
}

func (c *Core) matchesInvitation(peer, invitation string, ring *rpSignal, now time.Time) bool {
	f := &c.calls
	f.Lock()
	defer f.Unlock()
	rec, ok := f.seen[invitation]
	return ok && ring != nil && ring.body.text(1) == rec.caller && rec.available(peer, now) &&
		((rec.group && c.groupChat(c.Owner(), ring) == peer) || (!rec.group && ring.privateRing(c.Owner(), peer, rec.event.Video))) &&
		rec.route == sha256.Sum256(ring.head.binary(5))
}

func (c *Core) matchesCallKind(peer, invitation, action string, now time.Time) bool {
	f := &c.calls
	f.Lock()
	defer f.Unlock()
	r := f.seen[invitation]
	if len(invitation) != 64 || !r.available(peer, now) {
		return false
	}
	switch action {
	case "accept":
		return true
	case "decline":
		return r.event.Rejectable && !r.group
	}
	return false
}

func (c *Core) invitationStop(peer, invitation string, now time.Time) <-chan struct{} {
	f := &c.calls
	f.Lock()
	defer f.Unlock()
	r := f.seen[invitation]
	if !r.available(peer, now) {
		return nil
	}
	return r.stop
}

// Claim at the last possible moment, after preparing the offer. Never reuse
// an invitation on a new ticket, even if a later send has uncertain delivery.
func (c *Core) claimInvitation(peer, invitation string, ring *rpSignal, now time.Time) bool {
	f := &c.calls
	f.Lock()
	defer f.Unlock()
	r := f.seen[invitation]
	if !r.available(peer, now) || ring == nil || ring.body.text(1) != r.caller ||
		(r.group && c.groupChat(c.Owner(), ring) != peer) || (!r.group && !ring.privateRing(c.Owner(), peer, r.event.Video)) ||
		r.route != sha256.Sum256(ring.head.binary(5)) {
		return false
	}
	r.claimed = true
	r.route = [sha256.Size]byte{}
	f.seen[invitation] = r
	return true
}

func (c *Core) releaseInvitation(invitation string) {
	f := &c.calls
	f.Lock()
	defer f.Unlock()
	if r := f.seen[invitation]; r.claimed && r.stop != nil {
		r.withdraw()
		f.seen[invitation] = r
	}
}

func (s rpSignal) privateRing(owner, peer string, video bool) bool {
	ringType := s.body.number(4)
	if video && ringType != 1 && ringType != 5 || !video && ringType != 2 && ringType != 6 {
		return false
	}
	if s.op != 8 || s.head.number(1) != 4 || s.head.text(17) != owner || s.body.text(1) != peer ||
		s.head.text(2) == "" || s.head.text(3) == "" || len(s.head.binary(5)) == 0 ||
		s.body.fields(16).number(1) != 2 ||
		s.body.fields(16)[2] != false || (s.body[15] != nil && s.body.number(15) != 1) {
		return false
	}
	users, ok := s.body[2].([]any)
	if !ok || len(users) == 0 || len(users) > 2 {
		return false
	}
	for _, v := range users {
		id, ok := v.([]byte)
		if !ok || (string(id) != owner && string(id) != peer) {
			return false
		}
	}
	return true
}

func (d *rpDialog) message(kind int32, tx string, status int32, body rpFields) ([]byte, error) {
	if d.closed || tx == "" {
		return nil, errRPFrame
	}
	h := rpFields{1: kind, 2: d.room, 3: tx, 4: int16(0), 8: d.seq, 9: d.session, 13: int32(15), 18: int32(5), 22: []int32{}}
	if len(d.route) > 0 {
		h[5] = d.route
	}
	if status != 0 {
		h[6] = status
	}
	if status == 0 || kind == 4 {
		h[20] = rpFields{1: d.owner}
	}
	frame, err := frameRP(h, body)
	if err == nil {
		d.seq++
	}
	return frame, err
}

type rpAudioOffer struct {
	track string
	sdp   []byte
	// This is the serialized public state generated by the call's Signal
	// session. No private material or profile credentials belong here.
	publicState []byte
}

// Only the authenticated media implementation may supply a local description.
// A ring is a receipt, not consent to transmit. Joining an existing conference
// must never send a second outgoing invitation.
func (d *rpDialog) join(o rpAudioOffer) ([]byte, error) {
	if d.pending != "" || d.ringTx != "" || d.joined || d.closed || len(o.publicState) == 0 || len(o.publicState) > 32768 ||
		len(o.sdp) > 65536 || !bytes.HasPrefix(o.sdp, []byte("v=0\r\n")) ||
		bytes.Count(o.sdp, []byte("\nm=")) != 1 || !bytes.Contains(o.sdp, []byte("\nm=audio ")) ||
		!bytes.Contains(o.sdp, []byte("\na=x-dtls-auth:")) || !bytes.Contains(o.sdp, []byte("\na=fingerprint:")) ||
		!bytes.Contains(o.sdp, []byte("opus/48000")) || o.track == "" || len(o.track) > 128 ||
		strings.ContainsAny(o.track, " \n\t\r") {
		return nil, errRPFrame
	}
	status, tracks := rpLocalTracks(o.track, true)
	sync := rpMap{"E2eeState": rpFields{1: int32(1), 2: o.publicState}, "coplay": rpFields{1: int32(1), 2: []byte{0x32, 0}}}
	join := rpFields{
		1: rpFields{1: o.sdp}, 2: []int32{3, 4, 5, 6, 7, 8, 10, 11, 13}, 4: status,
		5:  `{"AddParticipantEnabled":false,"screen_sharing":false,"MW_AV_ESCALATION":false,"MultipleVideoStreamsAllowed":false,"GROUP_COWATCH":false,"sctpSecondPc":false}`,
		13: rpFields{1: tracks}, 15: rpFields{1: sync, 4: rpMap{}},
		// Mandate encrypted frames (mode 2) and request the SFU (path 1).
		// The second enforcement field is preventSfuMode.
		17: rpFields{1: int32(2), 2: false, 3: int32(0)}, 19: int32(1), 20: rpFields{1: int32(0)},
	}
	if d.room == "" {
		const topic = "joining_context"
		header := rpFields{2: topic}
		var peer, thread any = d.peer, nil
		recipients := []string{d.peer}
		if d.group != nil {
			if d.group.thread == "" || d.peer != d.group.chat || len(d.group.members) < 2 || len(d.group.members) >= rpMaxAudio {
				return nil, ErrGroupUnavailable
			}
			peer, thread = nil, d.group.thread
			header[3] = []string{}
			recipients = slices.Sorted(maps.Keys(d.group.members))
		}
		meta, err := json.Marshal(map[string]any{"peer_id": peer, "calling_tags": 2, "server_info_data": nil,
			"group_thread_id": thread, "link_url": nil, "live_broadcast_id": nil, "call_trigger": nil,
			"callable_post_id": nil, "ig_thread_id": nil, "meeting_id": nil})
		if err != nil {
			return nil, err
		}
		defer clear(meta)
		join[3] = recipients
		join[9] = []rpFields{{1: header, 3: rpFields{1: rpFields{1: topic, 2: meta}}}}
	}
	tx, err := rpID()
	if err != nil {
		return nil, err
	}
	frame, err := d.message(0, tx, 0, rpFields{1: join})
	if err == nil {
		d.pending = tx
		d.media.track = o.track
	}
	return frame, err
}

// Bind the SFU reply to the outstanding transaction before exposing its SDP
// and public endpoint data to the media verifier. This is not a connected call.
func (d *rpDialog) joinedReply(s rpSignal) error {
	if d.closed || d.joined || d.pending == "" || s.op != 2 || s.head.number(1) != 0 || s.head.number(6) != 200 ||
		s.head.text(3) != d.pending || s.head.text(2) == "" || (d.room != "" && s.head.text(2) != d.room) ||
		(d.group != nil && d.group.thread != "" && s.body[3] != nil && s.body.text(3) != d.owner) ||
		(s.head.text(17) != "" && s.head.text(17) != d.owner) {
		return errRPFrame
	}
	d.pending = ""
	d.room = s.head.text(2)
	if route := s.head.binary(5); len(route) > 0 {
		clear(d.route)
		d.route = bytes.Clone(route)
	}
	d.joined = true
	return nil
}

func (d *rpDialog) request(kind int32, body rpFields) ([]byte, error) {
	tx, err := rpID()
	if err != nil {
		return nil, err
	}
	if !d.joined || d.room == "" {
		return nil, errRPFrame
	}
	return d.message(kind, tx, 0, body)
}

func (d *rpDialog) subscribe() ([]byte, error) {
	return d.request(8, rpFields{14: rpFields{1: []rpFields{{1: "", 2: rpFields{1: int32(0)}, 3: int32(2)}}}})
}

func (d *rpDialog) hangup() ([]byte, error) {
	frame, err := d.request(2, rpFields{5: rpFields{1: int32(1)}})
	d.close()
	return frame, err
}

func (d *rpDialog) close() {
	if d.group != nil {
		d.group.close()
	}
	clear(d.route)
	*d = rpDialog{closed: true}
}

func (d *rpDialog) receipt() ([]byte, error) {
	if d.ringTx == "" || d.room == "" {
		return nil, errRPFrame
	}
	raw, err := d.message(4, d.ringTx, 200, rpFields{9: rpFields{2: int32(0)}})
	if err == nil {
		d.ringTx = ""
	}
	return raw, err
}

func (d *rpDialog) keyMessageTo(peer string, wrapped []byte) ([]byte, error) {
	if d.group != nil {
		if _, ok := d.group.members[peer]; !ok {
			return nil, ErrAccount
		}
	} else if peer != d.peer {
		return nil, ErrAccount
	}
	if len(wrapped) == 0 || len(wrapped) > 32768 {
		return nil, errRPFrame
	}
	to := rpFields{1: d.owner, 2: "", 3: []string{peer}, 5: []int32{}}
	envelope := rpFields{1: to, 3: rpFields{1: rpFields{1: "E2eeKey", 2: wrapped}}}
	return d.request(10, rpFields{17: rpFields{1: envelope}})
}

func (d *rpDialog) matches(s rpSignal) bool {
	return !d.closed && d.room != "" && s.head.text(2) == d.room && s.head.text(3) != "" &&
		(s.head.text(17) == "" || s.head.text(17) == d.owner)
}

// Called only after the selected peer, transport or media consumer has
// accepted this update. Do not acknowledge an unrelated conference.
func (d *rpDialog) acknowledge(s rpSignal) ([]byte, error) {
	if !d.matches(s) || (!d.joined && s.op != 10) {
		return nil, errRPFrame
	}
	tx := s.head.text(3)
	var kind int32
	body := rpFields{}
	switch s.op {
	case 3: // description update
		version := s.body.number(2)
		if version < 0 {
			return nil, errRPFrame
		}
		kind, body[4] = 1, rpFields{1: version}
	case 6: // ICE
		kind = 3
	case 10: // dismissed
		kind = 5
	case 11: // conference roster
		version := s.body.number(1)
		if version < 0 {
			return nil, errRPFrame
		}
		kind, body[12] = 6, rpFields{1: version}
	case 17: // data
		kind, body[19] = 10, rpFields{1: rpMap{}}
	case 30, 32: // state update or notification
		topic, version, _ := rpNotice(&s)
		if version < 0 || version > 1<<31-1 || len(topic) > 512 {
			return nil, errRPFrame
		}
		kind = 20
		if s.op == 32 {
			kind = 21
		}
		body[s.op+1] = rpFields{2: topic, 3: int32(version)}
	default:
		return nil, errRPFrame
	}
	if s.head.number(1) != int64(kind) {
		return nil, errRPFrame
	}
	frame, err := d.message(kind, tx, 200, body)
	if s.op == 10 {
		d.close()
	}
	return frame, err
}
