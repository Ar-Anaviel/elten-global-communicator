// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"time"
)

// RP and the encrypted chat notification can arrive in either order. Keep
// transport details in memory on this one login until both channels agree.
// A receipt is not an acceptance. No join or media before explicit consent.
type rpWaiting struct {
	ring  rpSignal
	until time.Time
}

func (c *Core) serveRP(ctx context.Context, f rpFeed, owner string, jobs <-chan *rpJob) error {
	pending := make(map[string]*rpWaiting)
	forget := func(room string) {
		if w := pending[room]; w != nil {
			w.ring.erase()
			delete(pending, room)
		}
	}
	defer func() {
		for room := range pending {
			forget(room)
		}
	}()
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	expire := func(now time.Time) {
		for room, w := range pending {
			if !w.until.After(now) {
				forget(room)
			}
		}
	}
	f.pending = func(s rpSignal) error {
		// During a call the active exchange owns the receive loop and the
		// listener's expiry ticker is not being read.
		now := time.Now()
		expire(now)
		room := s.head.text(2)
		if s.op == 10 && s.head.number(1) == 5 && pending[room] != nil {
			w := pending[room]
			d := rpDialog{owner: owner, session: w.ring.receiptSession, room: room, route: w.ring.head.binary(5), seq: 1}
			if !d.matches(s) {
				s.erase()
				return nil
			}
			b, err := d.acknowledge(s)
			if err == nil {
				forget(room)
				err = f.send(ctx, b, err)
			}
			s.erase()
			return err
		}
		peer := s.body.text(1)
		private := s.privateRing(owner, peer, false) || s.privateRing(owner, peer, true)
		if (len(pending) >= 8 && pending[room] == nil) || !callNumericID(peer) ||
			(!(private && c.privateVoicePeer(owner, peer) == nil) && c.ringGroup(owner, c.groupChat(owner, &s), &s) == nil) {
			s.erase()
			return nil
		}
		until := now.Add(time.Minute)
		var session string
		var err error
		if prev := pending[room]; prev != nil {
			if peer != prev.ring.body.text(1) || s.head.text(5) != prev.ring.head.text(5) || s.body.number(4) != prev.ring.body.number(4) {
				s.erase()
				return nil
			}
			session, until = prev.ring.receiptSession, prev.until
		} else {
			session, err = rpID()
			if err != nil {
				s.erase()
				return err
			}
		}
		d := rpDialog{owner: owner, peer: peer, session: session, room: room, route: s.head.binary(5), ringTx: s.head.text(3)}
		b, err := d.receipt()
		if err = f.send(ctx, b, err); err != nil {
			s.erase()
			return err
		}
		s.receiptSession = session
		forget(room)
		pending[room] = &rpWaiting{s, until}
		return nil
	}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case now := <-tick.C:
			expire(now)
		case job := <-jobs:
			feed := f
			if job.invite != "" {
				now := time.Now()
				for room, w := range pending {
					if w.until.After(now) && c.matchesInvitation(job.peer, job.invite, &w.ring, now) {
						feed.initial = &w.ring
						delete(pending, room)
						break
					}
				}
			}
			c.handleRP(ctx, feed, owner, job)
			if feed.initial != nil {
				feed.initial.erase()
			}
		case s, ok := <-f.incoming:
			if !ok {
				return ErrPending
			}
			if err := f.pending(s); err != nil {
				return err
			}
		}
	}
}

func (c *Core) waitRPRing(ctx context.Context, f rpFeed, owner, peer, invite string, stopped, withdrawn <-chan struct{}) (*rpSignal, error) {
	if f.initial != nil {
		return f.initial, nil
	}
	for {
		select {
		case <-ctx.Done():
			return nil, ErrPending
		case <-stopped:
			return nil, nil
		case <-withdrawn:
			return nil, ErrAccount
		case s, ok := <-f.incoming:
			if !ok {
				return nil, ErrPending
			}
			if c.matchesInvitation(peer, invite, &s, time.Now()) {
				return &s, nil
			}
			if f.pending == nil {
				s.erase()
			} else if err := f.pending(s); err != nil {
				return nil, err
			}
		}
	}
}

func (c *Core) declineRP(ctx context.Context, f rpFeed, owner, peer, invite string) error {
	wait, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	withdrawn := c.invitationStop(peer, invite, time.Now())
	if withdrawn == nil {
		return ErrAccount
	}
	ring, err := c.waitRPRing(wait, f, owner, peer, invite, nil, withdrawn)
	if err != nil {
		return err
	}
	defer ring.erase()
	d, err := c.newRPDialog(owner, peer, invite, ring, time.Now())
	if err != nil {
		return err
	}
	defer d.close()
	if ring.receiptSession != "" {
		d.session, d.seq = ring.receiptSession, 1
	} else {
		b, err := d.receipt()
		if err = f.send(wait, b, err); err != nil {
			return err
		}
	}
	if !c.claimInvitation(peer, invite, ring, time.Now()) {
		return ErrAccount
	}
	defer c.releaseInvitation(invite)
	tx, err := rpID()
	if err != nil {
		return err
	}
	b, err := d.message(2, tx, 0, rpFields{5: rpFields{1: int32(0), 2: ""}})
	return f.send(wait, b, err)
}
