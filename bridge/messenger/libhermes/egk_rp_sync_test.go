// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"testing"
)

func rpLateDialog(sent *[]rpSignal) (*rpDialog, rpFeed) {
	d := &rpDialog{owner: "10", peer: "20", session: "s", room: "ROOM", joined: true, media: rpTrackState{track: "mine"}}
	f := rpFeed{transmit: func(_ context.Context, b []byte) error {
		s, err := parseRPSignal(b)
		*sent = append(*sent, s)
		return err
	}}
	return d, f
}

func TestRPLateEndpoint(t *testing.T) {
	for _, op := range []int16{30, 32} {
		var sent []rpSignal
		d, f := rpLateDialog(&sent)
		a, b := rpPair(t)
		m := newRPMedia(nil, false)
		m.keys = a
		defer m.close()
		defer b.erase()
		state := rpState(t, b, b.device, b.local)
		kind, slot := int32(20), int16(1)
		if op == 32 {
			kind, slot = 21, 5
		}
		h := rpFields{1: kind, 2: "ROOM", 3: "tx"}
		body := rpFields{op: rpFields{slot: rpFields{1: rpMap{"E2eeState": rpFields{1: int32(3), 2: state}}}}}
		for range 2 {
			if err := d.process(t.Context(), f, m, rpExample(t, h, body)); err != nil {
				t.Fatal(op, err)
			}
		}
		if len(sent) != 3 || sent[0].op != op+1 || sent[0].body.text(2) != "E2eeState" || sent[0].body.number(3) != 3 || sent[1].op != 17 || sent[2].op != op+1 {
			t.Fatal("expected sync confirmation and one key exchange", op, len(sent))
		}
	}
}

func TestRPTrackRefresh(t *testing.T) {
	var sent []rpSignal
	d, f := rpLateDialog(&sent)
	a, b := rpPair(t)
	m := newRPMedia(nil, false)
	m.keys = a
	defer m.close()
	defer b.erase()
	roster := rpFields{11: rpFields{1: int64(1), 2: rpMap{"20": rpFields{1: int32(9)}}}}
	if err := d.process(t.Context(), f, m, rpExample(t, rpFields{1: int32(6), 2: "ROOM", 3: "roster"}, roster)); err != nil {
		t.Fatal(err)
	}
	if len(sent) != 2 || sent[0].op != 12 || sent[1].op != 15 || d.media.pending == "" || sent[1].body.number(1) != sent[1].body.number(2) {
		t.Fatal("missing refresh")
	}
	tracks := rpMap{"theirs": rpFields{1: true, 4: "20", 5: int32(0)}, "other": rpFields{1: true, 4: "55", 5: int32(0)}}
	h := rpFields{1: int32(9), 2: "ROOM", 3: d.media.pending, 6: int32(200)}
	response := rpFields{16: rpFields{1: int64(0), 3: rpFields{1: tracks}, 7: rpMap{"E2eeState": rpFields{1: int32(3), 2: rpState(t, b, b.device, b.local)}}}}
	if err := d.process(t.Context(), f, m, rpExample(t, h, response)); err != nil {
		t.Fatal(err)
	}
	if len(sent) != 4 || sent[2].op != 14 || sent[3].op != 17 || d.media.pending != "" {
		t.Fatal("missing directed subscription or key")
	}
	targets := sent[2].body[1].([]any)
	if len(targets) != 1 || targets[0].(rpFields).text(4) != "theirs" {
		t.Fatal("unexpected subscription")
	}
}

func TestRPKeyRetransmit(t *testing.T) {
	var sent []rpSignal
	d, f := rpLateDialog(&sent)
	m := &rpTestMedia{}
	send := func(payload string) error {
		body := rpFields{17: rpFields{1: rpFields{3: rpFields{1: rpFields{1: "E2eeKey", 2: payload}}}}}
		return d.process(t.Context(), f, m, rpExample(t, rpFields{1: int32(10), 2: "ROOM", 3: "key"}, body))
	}
	if send("same") != nil || send("same") != nil || send("different") != ErrEncryption || len(m.actions) != 1 || len(sent) != 2 || sent[0].op != 19 || sent[1].op != 19 {
		t.Fatal("key retransmission not handled safely")
	}
}

func TestRPMuteConflict(t *testing.T) {
	var sent []rpSignal
	d, f := rpLateDialog(&sent)
	m := &rpTestMedia{}
	d.media.desired = true
	if err := d.pushTrack(t.Context(), f, true, false); err != nil {
		t.Fatal(err)
	}
	conflict := func() error {
		return d.process(t.Context(), f, m, rpExample(t, rpFields{1: int32(9), 2: "ROOM", 3: d.media.pending, 6: int32(409)}, rpFields{16: rpFields{1: int64(5)}}))
	}
	if conflict() != nil || len(sent) != 2 || sent[1].body.number(1) != 5 || sent[1].body.number(2) != 6 || !d.media.muted || conflict() != errRPFrame || len(sent) != 2 {
		t.Fatal("unbounded or inconsistent mute update")
	}
}
