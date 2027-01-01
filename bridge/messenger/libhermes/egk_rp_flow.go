// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"crypto/sha256"
	"time"
)

// A successful join means the SFU accepted the transaction, not that the
// microphone may transmit. Media must authenticate the selected device,
// pin the SFU transport and enforce SFrame in both directions. The
// signalling layer sees only public state and already-wrapped key messages.
// There is intentionally no plain WebRTC fallback.
type rpSecureMedia interface {
	advance(rpStage)
	offer(context.Context, string, string, *rpSignal, *rpGroup) (rpAudioOffer, error)
	update(context.Context, *rpSignal) (wrapped [][]byte, err error)
	done() <-chan struct{}
	changes() <-chan bool
	finish(string, error)
	participant(*rpSignal)
}

func (f rpFeed) send(ctx context.Context, b []byte, err error) error {
	defer clear(b)
	if err != nil {
		return err
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return f.transmit(ctx, b)
}

func (d *rpDialog) rosterOK(s rpSignal) bool {
	if s.op != 11 {
		return true
	}
	roster, ok := s.body[2].(rpMap)
	if !ok {
		return false
	}
	for id := range roster {
		if id != d.owner && (d.group != nil || id != d.peer) {
			if d.group != nil {
				if _, ok := d.group.members[id]; ok {
					continue
				}
			}
			return false
		}
	}
	return true
}

func (d *rpDialog) process(ctx context.Context, f rpFeed, m rpSecureMedia, s rpSignal) error {
	defer s.erase()
	response := s.op == 2 && s.head.text(3) == d.pending && d.pending != ""
	mediaReply := s.op == 16
	if response {
		if err := d.joinedReply(s); err != nil {
			return err
		}
		m.advance(rpJoined)
	} else {
		if !d.matches(s) {
			return nil
		}
		if s.op == 10 {
			if s.head.number(1) == 5 {
				m.participant(&s)
			}
			b, err := d.acknowledge(s)
			return f.send(ctx, b, err)
		}
		if !d.joined {
			return nil
		}
		expected, known := map[int16]int64{3: 1, 6: 3, 11: 6, 16: 9, 17: 10, 30: 20, 32: 21}[s.op]
		if !known {
			return nil
		}
		if s.head.number(1) != expected {
			return errRPFrame
		}
		if mediaReply {
			if d.media.pending == "" || d.media.pending != s.head.text(3) {
				return nil
			}
			d.media.pending = ""
			version := s.body.number(1)
			if version < 0 || version > 1<<31-1 {
				return errRPFrame
			}
			d.media.version = version
			if s.head.number(6) == 409 && !d.media.retry {
				d.media.retry = true
				return d.pushTrack(ctx, f, d.media.muted, d.media.refreshing)
			}
			if s.head.number(6) != 200 || (s.body[6] != nil && s.body.number(6) != 1) {
				return errRPFrame
			}
			d.media.retry = false
		}
	}
	if s.op == 11 {
		version := s.body.number(1)
		if version < 0 {
			return errRPFrame
		}
		// Still receipt a retransmission. An older ring or departure must
		// never change the result of a more recent participant update.
		if d.rosterSeen && version <= d.rosterVersion {
			b, err := d.acknowledge(s)
			return f.send(ctx, b, err)
		}
		if !d.rosterOK(s) {
			if d.group != nil {
				return ErrGroupChanged
			}
			return ErrAccount
		}
		d.rosterSeen, d.rosterVersion = true, version
	}
	if s.op == 17 {
		data := s.body.fields(1).fields(3).fields(1)
		if data.text(1) == "E2eeKey" {
			digest := sha256.Sum256(data.binary(2))
			if d.keyTx == s.head.text(3) {
				if d.keyDigest != digest {
					return ErrEncryption
				}
				b, err := d.acknowledge(s)
				return f.send(ctx, b, err)
			}
			d.keyTx, d.keyDigest = s.head.text(3), digest
		}
	}
	if live, ok := m.(*rpMedia); ok && live.staleDescription(&s) {
		b, err := d.acknowledge(s)
		return f.send(ctx, b, err)
	}
	// The consumer borrows the current frame and owns verification. The
	// raw SDP, TURN credentials and endpoint records are discarded on return.
	wrapped, err := m.update(ctx, &s)
	defer func() {
		for _, payload := range wrapped {
			clear(payload)
		}
	}()
	if err != nil {
		return err
	}
	if len(wrapped) > 32 {
		return ErrEncryption
	}
	if !response && !mediaReply {
		b, err := d.acknowledge(s)
		if err = f.send(ctx, b, err); err != nil {
			return err
		}
	}
	b, err := d.remoteSubscription(&s)
	if d.group != nil && err == nil {
		if live, ok := m.(*rpMedia); ok {
			live.bindGroupTracks(d.group.tracks)
		}
	}
	if response && err == nil && b == nil {
		b, err = d.subscribe()
	}
	if err != nil {
		return err
	}
	if b != nil {
		if err = f.send(ctx, b, nil); err != nil {
			return err
		}
	}
	for i, payload := range wrapped {
		to := d.peer
		if d.group != nil {
			if len(d.group.destinations) != len(wrapped) {
				return ErrEncryption
			}
			to = d.group.destinations[i]
		}
		b, err = d.keyMessageTo(to, payload)
		if err = f.send(ctx, b, err); err != nil {
			return err
		}
	}
	if d.group != nil && len(wrapped) != 0 {
		if live, ok := m.(*rpMedia); ok {
			if err = live.groupKeysSent(ctx); err != nil {
				return err
			}
		}
	}
	if s.op == 11 && !d.media.refreshed && d.media.pending == "" {
		roster, _ := s.body[2].(rpMap)
		person, _ := roster[d.peer].(rpFields)
		if person.number(1) == 9 || d.group != nil && len(d.group.active) != 0 {
			d.media.refreshed = true
			return d.pushTrack(ctx, f, d.media.muted, true)
		}
	}
	if mediaReply && d.media.desired != d.media.muted {
		return d.pushTrack(ctx, f, d.media.desired, false)
	}
	return nil
}

func (c *Core) exchangeRPVoice(ctx context.Context, f rpFeed, owner, peer, invite, groupID string, m rpSecureMedia) (result error) {
	if m == nil || f.transmit == nil || f.incoming == nil {
		return ErrEncryption
	}
	if groupID != "" && invite != "" {
		return ErrAccount
	}
	var ring *rpSignal
	var withdrawn <-chan struct{}
	if invite != "" {
		withdrawn = c.invitationStop(peer, invite, time.Now())
		if withdrawn == nil {
			return ErrAccount
		}
		wait, cancel := context.WithTimeout(ctx, 12*time.Second)
		var err error
		ring, err = c.waitRPRing(wait, f, owner, peer, invite, m.done(), withdrawn)
		cancel()
		if err != nil || ring == nil {
			select {
			case <-withdrawn:
				return nil
			default:
				return err
			}
		}
		defer ring.erase()
	}
	var d *rpDialog
	var err error
	if groupID != "" {
		group := c.outgoingGroup(owner, c.store.GetThread(peer))
		if group.dialID(owner) != groupID {
			return ErrGroupChanged
		}
		d = &rpDialog{owner: owner, peer: peer, group: group}
		d.session, err = rpID()
	} else {
		d, err = c.newRPDialog(owner, peer, invite, ring, time.Now())
	}
	if err != nil {
		return err
	}
	defer d.close()
	if ring != nil {
		if ring.receiptSession != "" {
			d.ringTx = ""
			d.session, d.seq = ring.receiptSession, 1
		} else {
			b, err := d.receipt()
			if err = f.send(ctx, b, err); err != nil {
				return err
			}
		}
	}
	m.advance(rpOffer)
	setup, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	go func() {
		select {
		case <-setup.Done():
		case <-withdrawn:
			cancel()
		case <-m.done():
			cancel()
		}
	}()
	offer, err := m.offer(setup, owner, d.peer, ring, d.group)
	cancel()
	defer clear(offer.sdp)
	defer clear(offer.publicState)
	select {
	case <-m.done():
		return nil
	case <-withdrawn:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	default:
	}
	if err == ErrGroupUnavailable || err == ErrGroupChanged {
		return err
	}
	if err != nil {
		return ErrEncryption
	}
	if groupID != "" {
		if !c.voiceTarget(owner, peer, groupID, "dial_group") {
			return ErrGroupChanged
		}
	} else if d.group != nil {
		if !d.group.sameMembers(c.groupMembers(owner, peer)) {
			return ErrAccount
		}
	} else if err = c.privateVoicePeer(owner, peer); err != nil {
		return err
	}
	if ring != nil {
		if !c.claimInvitation(peer, invite, ring, time.Now()) {
			return ErrAccount
		}
		defer c.releaseInvitation(invite)
	}
	withdraw := withdrawn
	m.advance(rpJoin)
	join, err := d.join(offer)
	clear(offer.sdp)
	clear(offer.publicState)
	if err = f.send(ctx, join, err); err != nil {
		return err
	}
	m.advance(rpJoinSent)
	defer func() {
		// Stop both directions before any potentially blocking network write.
		if result == nil {
			m.finish("ended", nil)
		} else if result == ErrGroupChanged {
			m.finish("failed", ErrGroupChanged)
		} else if result == ErrEncryption {
			m.finish("failed", ErrEncryption)
		} else {
			m.finish("failed", nil)
		}
		if !d.closed && d.joined && ctx.Err() == nil {
			stop, cancel := context.WithTimeout(ctx, 2*time.Second)
			defer cancel()
			b, err := d.hangup()
			_ = f.send(stop, b, err)
		}
	}()
	deadline := time.NewTimer(15 * time.Second)
	defer deadline.Stop()
	expired := deadline.C
	var membership <-chan time.Time
	if d.group != nil {
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		membership = ticker.C
	}
	done := m.done()
	stopping := false
	stop := func() {
		stopping = true
		done, withdraw = nil, nil
		deadline.Reset(3 * time.Second)
	}
	for !d.closed {
		select {
		case <-membership:
			if d.group.expired(time.Now()) || !d.group.authorised(c.groupMembers(owner, peer)) {
				return ErrGroupChanged
			}
		case muted := <-m.changes():
			if !d.joined || stopping {
				continue
			}
			d.media.desired = muted
			if d.media.pending == "" && d.media.desired != d.media.muted {
				if err := d.pushTrack(ctx, f, muted, false); err != nil {
					return err
				}
			}
		case <-ctx.Done():
			return ctx.Err()
		case <-expired:
			return ErrPending
		case <-done:
			if d.joined {
				return nil
			}
			// Wait briefly for a late reply only to release the assigned
			// room. Do not subscribe to media or issue any key messages.
			stop()
		case <-withdraw:
			if d.joined {
				return nil
			}
			m.finish("ended", nil)
			stop()
		case s, ok := <-f.incoming:
			if !ok {
				return ErrPending
			}
			if f.pending != nil && (s.op == 8 || s.op == 10) && s.head.text(2) != d.room {
				if err := f.pending(s); err != nil {
					return err
				}
				continue
			}
			select {
			case <-done:
				if d.joined {
					s.erase()
					return nil
				}
				stop()
			case <-withdraw:
				if d.joined {
					s.erase()
					return nil
				}
				m.finish("ended", nil)
				stop()
			default:
			}
			if stopping {
				matched := s.op == 2 && s.head.text(3) == d.pending
				if matched {
					err = d.joinedReply(s)
				}
				s.erase()
				if matched {
					return err
				}
				continue
			}
			if err = d.process(ctx, f, m, s); err != nil {
				return err
			}
			if d.joined {
				expired = nil
			}
		}
	}
	return nil
}
