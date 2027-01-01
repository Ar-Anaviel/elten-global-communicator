// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"maps"
	"testing"
	"time"
)

// Synthetic endpoints exercise the real Signal, SFrame and Opus paths.
// No network, account, capture or output device is involved.
type rpRoomTest struct {
	t      *testing.T
	people map[string]*rpMedia
	trust  map[string][]byte
}

func newRPRoomTest(t *testing.T) *rpRoomTest {
	room := &rpRoomTest{t: t, people: map[string]*rpMedia{}, trust: map[string][]byte{}}
	members := map[string]string{"10": "A", "20": "B", "30": "C", "40": "D"}
	for user := range members {
		id := rpIdentity(t)
		room.trust[user] = id.PublicKey().PublicKey().Serialize()
		k, err := newRPKeys(user, "50", 5, id, func(_ context.Context, id string, d uint16, p []byte) bool {
			return d == 5 && bytes.Equal(room.trust[id], p)
		})
		if err != nil {
			t.Fatal(err)
		}
		m := newRPMedia(nil, true)
		m.keys, m.up = k, true
		m.group = newRPGroup("50", maps.Clone(members))
		delete(m.group.members, user)
		room.people[user] = m
		t.Cleanup(m.group.close)
		t.Cleanup(m.close)
	}
	return room
}

func (r *rpRoomTest) state(users ...string) *rpSignal {
	endpoints := rpMap{}
	for _, user := range users {
		k := r.people[user].keys
		var state rpFields
		if readRP(rpState(r.t, k, k.device, k.local), &state) != nil {
			r.t.Fatal("endpoint state")
		}
		endpoints[k.local] = state[5].(rpMap)[k.local]
	}
	raw, err := writeRP(rpFields{5: endpoints})
	if err != nil {
		r.t.Fatal(err)
	}
	return &rpSignal{op: 16, body: rpFields{7: rpMap{"E2eeState": rpFields{2: raw}}}}
}

func rpRoomDelta(user string, status int64) *rpSignal {
	return &rpSignal{op: 11, body: rpFields{2: rpMap{user: rpFields{1: status}}}}
}
func rpRoomPayload(payload []byte) *rpSignal {
	return &rpSignal{op: 17, body: rpFields{1: rpFields{3: rpFields{1: rpFields{1: []byte("E2eeKey"), 2: payload}}}}}
}

func (r *rpRoomTest) signal(user string, s *rpSignal) map[string][]byte {
	r.t.Helper()
	m := r.people[user]
	out, err := m.update(r.t.Context(), s)
	if err != nil {
		r.t.Fatalf("participant %s, op %d: %v", user, s.op, err)
	}
	packets := map[string][]byte{}
	for i, p := range out {
		to := m.group.destinations[i]
		if packets[to] != nil || !m.group.active[to] && m.group.frozen {
			r.t.Fatal("invalid destination")
		}
		packets[to] = p
	}
	if len(out) > 0 {
		if err = m.groupKeysSent(r.t.Context()); err != nil {
			r.t.Fatal("sent", err)
		}
	}
	return packets
}

func (r *rpRoomTest) start(users ...string) {
	r.t.Helper()
	state := r.state(users...)
	shares := map[string]map[string][]byte{}
	for _, user := range users {
		shares[user] = r.signal(user, state)
		if len(shares[user]) != len(users)-1 {
			r.t.Fatal("missing initial key")
		}
	}
	for _, packets := range shares {
		for to, p := range packets {
			r.signal(to, rpRoomPayload(p))
		}
	}
	r.audio(users...)
}

func (r *rpRoomTest) audio(users ...string) {
	r.t.Helper()
	for _, user := range users {
		m := r.people[user]
		if m.codec == nil || m.mix == nil || m.group.change != nil || len(m.mix.speakers) != len(users)-1 {
			r.t.Fatalf("participant %s not ready", user)
		}
		frame, err := m.codec.encode(bytes.Repeat([]byte{9, 3}, 960))
		if err != nil {
			r.t.Fatal(err)
		}
		for _, other := range users {
			if user == other {
				continue
			}
			peer := r.people[other]
			stream := m.keys.local[len(user)+1:]
			if err = peer.acceptGroupPacket("", stream, frame); err != nil {
				r.t.Fatalf("audio %s to %s: %v", user, other, err)
			}
			pcm, err := peer.exchange(nil)
			if err != nil || len(pcm) != 1920 {
				r.t.Fatal("missing audio", err)
			}
		}
	}
}

func TestRPActiveGroupJoinAndLeave(t *testing.T) {
	r := newRPRoomTest(t)
	r.start("10", "30")
	a, b, c := r.people["10"], r.people["20"], r.people["30"]
	first := a.connected
	old := bytes.Clone(a.keys.tx)
	next := a.codec.tx.next
	added := r.state("10", "20", "30")
	join := rpRoomDelta("20", 9)
	fromB := r.signal("20", added)
	r.signal("10", rpRoomPayload(fromB["10"]))
	r.signal("30", added)
	if a.codec != nil || c.codec != nil || a.state != "connected" || c.state != "connected" {
		t.Fatal("did not suspend")
	}
	if pcm, err := a.exchange(make([]byte, 1920)); err != nil || pcm != nil {
		t.Fatal("stale audio")
	}
	r.signal("10", join)
	if a.codec != nil {
		t.Fatal("roster alone resumed audio")
	}
	fromA := r.signal("10", added)
	fromC := r.signal("30", join)
	if len(fromA) != 1 || len(fromC) != 1 || c.codec != nil {
		t.Fatal("join recipient set or premature resumption")
	}
	r.signal("30", rpRoomPayload(fromB["30"]))
	r.signal("20", rpRoomPayload(fromA["20"]))
	r.signal("20", rpRoomPayload(fromC["20"]))
	r.audio("10", "20", "30")
	if !bytes.Equal(b.group.sessions["10"].rx, next[:]) || bytes.Equal(old, a.keys.tx) {
		t.Fatal("incorrect join key")
	}
	if a.mix.speakers["30"].index != 0 || a.mix.speakers["20"].index != 1 || a.groupSlots[0] != 1 || a.groupSlots[1] != 0 {
		t.Fatal("mute moved to later arrival")
	}
	if !a.group.authorised(map[string]string{"20": "", "30": "", "55": ""}) || a.group.authorised(map[string]string{"30": ""}) {
		t.Fatal("chat membership affected wrong participants")
	}
	r.signal("10", rpRoomPayload(fromB["10"]))
	if a.codec == nil {
		t.Fatal("a duplicate paused the room")
	}
	oldKey := bytes.Clone(a.keys.tx)
	predicted := a.codec.tx.next
	oldSpeaker := a.group.sessions["30"]
	left := rpRoomDelta("30", 1)
	reduced := r.state("10", "20")
	r.signal("10", left)
	fromA = r.signal("10", reduced)
	if a.codec != nil || len(fromA) != 1 || fromA["20"] == nil || oldSpeaker.rx != nil || bytes.Equal(a.keys.tx, predicted[:]) || bytes.Equal(a.keys.tx, oldKey) {
		t.Fatal("unsafe departure")
	}
	r.signal("20", rpRoomPayload(fromA["20"]))
	r.signal("20", reduced)
	fromB = r.signal("20", left)
	if len(fromB) != 1 || fromB["10"] == nil {
		t.Fatal("invalid recipients")
	}
	r.signal("10", rpRoomPayload(fromB["10"]))
	r.audio("10", "20")
	if a.connected != first || a.mix.speakers["20"].index != 1 {
		t.Fatal("lost duration or mute")
	}
	if _, err := a.exchange(nil, 0); err != nil {
		t.Fatal("retired mute index", err)
	}
	r.signal("10", rpRoomDelta("20", 1))
	if a.state != "ended" || a.mix != nil {
		t.Fatal("last speaker left")
	}
}

func TestRPGroupConsecutiveDepartures(t *testing.T) {
	r := newRPRoomTest(t)
	r.start("10", "20", "30", "40")
	for _, step := range []struct {
		left string
		stay []string
	}{
		{"40", []string{"10", "20", "30"}},
		{"30", []string{"10", "20"}},
	} {
		state := r.state(step.stay...)
		shares := map[string]map[string][]byte{}
		for _, id := range step.stay {
			r.signal(id, state)
			shares[id] = r.signal(id, rpRoomDelta(step.left, 1))
			if len(shares[id]) != len(step.stay)-1 || shares[id][step.left] != nil {
				t.Fatal("departure recipients")
			}
			if r.people[id].codec != nil {
				t.Fatal("not all senders have supplied fresh keys")
			}
		}
		for _, messages := range shares {
			for to, p := range messages {
				r.signal(to, rpRoomPayload(p))
			}
		}
		r.audio(step.stay...)
	}
	a := r.people["10"]
	if _, err := a.update(t.Context(), r.state("10", "20", "30")); err != ErrGroupChanged {
		t.Fatal("retired endpoint", err)
	}
}

func TestRPGroupCannotResumeOnUnconfirmedUpdate(t *testing.T) {
	r := newRPRoomTest(t)
	r.start("10", "20", "30")
	a := r.people["10"]
	if !a.group.authorised(map[string]string{"20": "", "30": ""}) || a.group.authorised(nil) {
		t.Fatal("chat edit")
	}
	r.signal("10", rpRoomDelta("40", 7))
	if a.codec == nil {
		t.Fatal("ringing without admission paused the room")
	}
	r.signal("10", rpRoomDelta("30", 1))
	r.signal("10", r.state("10", "20", "30"))
	if a.codec != nil || a.group.change == nil {
		t.Fatal("old state resumed audio")
	}
	a.group.change.deadline = time.Now().Add(-time.Second)
	if _, e := a.update(t.Context(), r.state("10", "20")); e != ErrGroupChanged || a.codec != nil {
		t.Fatal("expired change resumed", e)
	}
}

func TestRPGroupRetransmissionAndWithdrawal(t *testing.T) {
	r := newRPRoomTest(t)
	r.start("10", "20")
	a := r.people["10"]
	state := func(version int64, users ...string) *rpSignal {
		s := r.state(users...)
		s.body[7].(rpMap)["E2eeState"].(rpFields)[1] = version
		return s
	}
	r.signal("10", state(5, "10", "20"))
	r.signal("10", state(4, "10", "20", "30"))
	if a.codec == nil {
		t.Fatal("obsolete state paused call")
	}
	r.signal("10", state(6, "10", "20", "30"))
	if a.codec != nil {
		t.Fatal("unconfirmed change transmitted audio")
	}
	r.signal("10", state(7, "10", "20"))
	r.signal("10", state(6, "10", "20", "30"))
	out := r.signal("10", rpRoomDelta("30", 9))
	if len(out) != 0 || a.group.sessions["30"] != nil || a.codec != nil {
		t.Fatal("withdrew state but admitted device")
	}
	out = r.signal("10", state(8, "10", "20", "30"))
	if len(out) != 1 || out["30"] == nil || a.codec != nil {
		t.Fatal("failed to wait for new key")
	}
}

func TestRPGroupRejectUnknownDeviceOnJoin(t *testing.T) {
	r := newRPRoomTest(t)
	r.start("10", "20")
	r.signal("10", rpRoomDelta("30", 9))
	delete(r.trust, "30")
	m := r.people["10"]
	if _, e := m.update(t.Context(), r.state("10", "20", "30")); e != ErrEncryption || m.codec != nil {
		t.Fatal("unknown device admitted", e)
	}
}
