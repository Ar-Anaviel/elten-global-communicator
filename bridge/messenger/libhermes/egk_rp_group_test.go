// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"encoding/binary"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	waTypes "go.mau.fi/whatsmeow/types"
)

func TestRPGroupInvitation(t *testing.T) {
	c, ev := callFixture(t)
	now := time.Now()
	c.store.EnsureThread("50", table.ENCRYPTED_OVER_WA_GROUP, folderInbox)
	for _, user := range []string{"10", "20", "30"} {
		c.store.AddParticipant("50", user, "", 0)
	}
	ev.Chat = waTypes.NewJID("50", waTypes.GroupServer)
	var invitation CallEvent
	c.SetCallHandler(func(e CallEvent) { invitation = e })
	ev.CallType = "video"
	c.forwardCall(&ev, now)
	if !invitation.Group || !invitation.Video || invitation.Voice || c.matchesCallKind("50", invitation.ID, "accept", now) {
		t.Fatal("group video must not be offered as a voice invitation")
	}
	ev.CallType, ev.ID = "voice", "group-voice"
	c.forwardCall(&ev, now)
	if !invitation.Group || !invitation.Voice || invitation.Rejectable || invitation.Chat != "50" {
		t.Fatal("group invite")
	}
	if c.voiceTarget("10", "50", "", "dial") || c.voiceTarget("10", "50", invitation.ID, "decline") || !c.voiceTarget("10", "50", invitation.ID, "accept") {
		t.Fatal("only explicit admission is supported")
	}
	ring := func() rpSignal {
		return rpExample(t, rpFields{1: int32(4), 2: "ROOM:test", 3: "41", 5: "private-data", 17: "10"},
			rpFields{8: rpFields{1: "20", 2: []string{"10", "30"}, 4: int32(0), 15: int32(1), 16: rpFields{1: int32(2), 2: false}, 24: rpFields{1: "50"}}})
	}
	for _, change := range []func(rpSignal){
		func(r rpSignal) { r.body[2] = []any{[]byte("40")} },
		func(r rpSignal) { r.body[1] = []byte("30") },
		func(r rpSignal) { r.body[4] = int64(3) },
		func(r rpSignal) { r.body[24] = rpFields{1: []byte("60")} },
		func(r rpSignal) { r.body[25] = []byte("link") },
		func(r rpSignal) {
			r.body[8] = []any{rpFields{3: rpFields{1: rpFields{1: []byte("joining_context"), 2: []byte(`{"group_thread_id":"88"}`)}}}}
		},
		func(r rpSignal) { delete(r.body, 16) },
		func(r rpSignal) { r.head[5] = []byte("different") },
	} {
		r := ring()
		change(r)
		if _, err := c.newRPDialog("10", "50", invitation.ID, &r, now); err == nil {
			t.Fatal("unbound room")
		}
	}
	r := ring()
	c.store.SetThreadFBKey("50", "888")
	c.store.Set(kvThreadMap+"888", "50")
	web := ring()
	web.body[24] = rpFields{1: []byte("888")}
	if !c.matchesInvitation("50", invitation.ID, &web, now) {
		t.Fatal("verified web key")
	}
	c.store.Set(kvWebMap+"888", "777")
	if c.matchesInvitation("50", invitation.ID, &web, now) {
		t.Fatal("ambiguous web key")
	}
	c.store.Set(kvWebMap+"888", "50")
	d, err := c.newRPDialog("10", "50", invitation.ID, &r, now)
	if err != nil || d.group == nil || d.peer != "20" {
		t.Fatal("missing group", err)
	}
	defer d.close()
	if _, err = d.receipt(); err != nil {
		t.Fatal(err)
	}
	wire, err := d.join(rpTestOffer())
	if err != nil {
		t.Fatal(err)
	}
	join, err := parseRPSignal(wire)
	if err != nil || join.body[3] != nil || join.body[9] != nil || join.head.text(2) != "ROOM:test" || join.body.fields(17).number(1) != 2 {
		t.Fatal("group join must not dial or switch off E2EE")
	}
	if !c.claimInvitation("50", invitation.ID, &r, now) || c.claimInvitation("50", invitation.ID, &r, now) {
		t.Fatal("admission is single use")
	}
	c.releaseInvitation(invitation.ID)
}

// Three separate identities with no real network, accounts or audio devices.
// Use Signal, the RP wire codec, SFrame and Opus on all three sides.
func TestRPGroupThreeSpeakers(t *testing.T) {
	testRPGroupSpeakers(t, "")
}

func TestRPGroupStagedParticipants(t *testing.T) {
	for _, order := range []string{"roster-first", "key-first", "outgoing"} {
		t.Run(order, func(t *testing.T) { testRPGroupSpeakers(t, order) })
	}
}

func testRPGroupSpeakers(t *testing.T, order string) {
	ctx := t.Context()
	trusted := map[string][]byte{}
	makePeer := func(user, other string) *rpKeys {
		id := rpIdentity(t)
		trusted[user] = id.PublicKey().PublicKey().Serialize()
		k, err := newRPKeys(user, other, 5, id, func(_ context.Context, id string, d uint16, p []byte) bool {
			return d == 5 && bytes.Equal(trusted[id], p)
		})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(k.erase)
		return k
	}
	root := makePeer("10", "20")
	peers := []*rpKeys{makePeer("20", "10"), makePeer("30", "10")}
	g := &rpGroup{members: map[string]string{"20": "Anna", "30": "Ola"}, sessions: map[string]*rpKeys{}, tracks: map[string]string{}}
	defer g.close()
	m := newRPMedia(nil, true)
	m.keys = root
	m.group = g
	m.up = true
	if order == "outgoing" {
		g.thread = "888"
		g.called = map[string]int64{"20": 9, "30": 7}
		g.active = map[string]bool{"20": true}
	}
	defer m.close()
	endpoints := rpMap{}
	for _, p := range peers {
		var state rpFields
		if readRP(rpState(t, p, p.device, p.local), &state) != nil {
			t.Fatal("participant")
		}
		endpoints[p.local] = state[5].(rpMap)[p.local]
	}
	raw, err := writeRP(rpFields{5: endpoints})
	if err != nil {
		t.Fatal(err)
	}
	var early [][]byte
	if order == "roster-first" {
		g.active = map[string]bool{"20": true, "30": true}
	}
	if order == "key-first" {
		early, err = peers[1].observe(ctx, rpState(t, root, root.device, root.local))
		if err != nil || len(early) != 1 || g.receive(ctx, root, early[0]) != nil {
			t.Fatal("early participant key", err)
		}
	}
	first := raw
	if order != "" {
		first = rpState(t, peers[0], peers[0].device, peers[0].local)
	}
	outgoing, err := g.observe(ctx, root, first)
	if err != nil || len(outgoing) != len(g.destinations) || (order == "" && len(outgoing) != 2) || (order != "" && len(outgoing) != 1) {
		t.Fatal("separate recipient messages", err)
	}
	if err = m.enableGroupAudio(ctx); err != nil || m.codec != nil {
		t.Fatal("opened before remote keys")
	}
	d := &rpDialog{owner: "10", room: "ROOM", session: "local", peer: "20", joined: true, group: g}
	tracks := rpMap{}
	for i, p := range peers {
		index := i
		if i == 1 && order != "" {
			outgoing, err = g.observe(ctx, root, raw)
			if err != nil || len(outgoing) != 1 || len(g.destinations) != 1 {
				t.Fatal("only the new participant needs a key", err)
			}
			index = 0
		}
		if g.destinations[index] != p.owner {
			t.Fatal("wrong recipient")
		}
		wire, e := d.keyMessageTo(g.destinations[index], outgoing[index])
		if e != nil {
			t.Fatal(e)
		}
		msg, e := parseRPSignal(wire)
		if e != nil {
			t.Fatal(e)
		}
		recipients := msg.body.fields(1).fields(1)[3].([]any)
		if len(recipients) != 1 || string(recipients[0].([]byte)) != p.owner {
			t.Fatal("broadcast")
		}
		if i != 1 || early == nil {
			response, e := p.observe(ctx, rpState(t, root, root.device, root.local))
			if e != nil || len(response) != 1 || g.receive(ctx, root, response[0]) != nil {
				t.Fatal("remote key", e)
			}
		}
		if e = p.receive(ctx, outgoing[index]); e != nil || !bytes.Equal(p.rx, root.tx) {
			t.Fatal("Signal peer", e)
		}
		if e = m.enableGroupAudio(ctx); e != nil {
			t.Fatal(e)
		}
		if i == 0 && m.codec != nil {
			t.Fatal("partial room")
		}
		tracks["track"+p.owner] = rpFields{1: true, 4: []byte(p.owner), 5: int64(0)}
	}
	if order == "outgoing" {
		if m.codec != nil || m.state == "connected" {
			t.Fatal("started audio while an invitee was still ringing")
		}
		if _, err := m.update(ctx, &rpSignal{op: 11, body: rpFields{2: rpMap{"30": rpFields{1: int64(9)}}}}); err != nil {
			t.Fatal("last participant joined after key exchange", err)
		}
	}
	if m.state != "connected" || len(m.groupNames) != 2 || m.groupNames[0] != "Anna" || m.groupNames[1] != "Ola" {
		t.Fatal("ready roster")
	}
	sub, err := g.subscriptions(d, tracks)
	if err != nil || len(sub) == 0 {
		t.Fatal("audio subscription", err)
	}
	m.bindGroupTracks(g.tracks)
	pcm := make([]byte, 1920)
	for i := range 960 {
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16((i%100)*100))
	}
	for _, p := range peers {
		codec, e := newRPAudio(p.tx, p.rx)
		if e != nil {
			t.Fatal(e)
		}
		packet, e := codec.encode(pcm)
		codec.close()
		if e != nil || m.acceptGroupPacket("track"+p.owner, "", packet) != nil || len(m.mix.speakers[p.owner].pcm) != 1920 {
			t.Fatal("remote audio")
		}
		if m.acceptGroupPacket("track"+p.owner, "", packet) != nil || len(m.mix.speakers[p.owner].pcm) != 1920 {
			t.Fatal("duplicate audio")
		}
	}
	mixed, e := m.exchange(nil)
	if e != nil || len(mixed) != 1920 || bytes.Equal(mixed, make([]byte, 1920)) {
		t.Fatal("silent mix")
	}
	if _, err = g.observe(ctx, root, rpState(t, peers[0], 5, peers[0].local)); err != ErrGroupChanged {
		t.Fatal("departure must stop audio", err)
	}
	if _, err = g.session(root, "40"); err != ErrGroupChanged {
		t.Fatal("new member accepted with old sender state")
	}
	m.finish("failed", ErrGroupChanged)
	if m.mix != nil || m.groupNames != nil {
		t.Fatal("retained participant data")
	}
}

func TestRPGroupMixClampsAndDoesNotWaitForSilence(t *testing.T) {
	a := &rpGroupAudio{speakers: map[string]*rpGroupSource{"a": {}, "b": {}, "c": {}}}
	for _, id := range []string{"a", "b"} {
		pcm := make([]byte, 1920)
		binary.LittleEndian.PutUint16(pcm, 30000)
		binary.LittleEndian.PutUint16(pcm[2:], 35536)
		a.speakers[id].pcm = pcm
	}
	mixed := a.next()
	if binary.LittleEndian.Uint16(mixed) != 32767 || binary.LittleEndian.Uint16(mixed[2:]) != 32768 || a.next() != nil {
		t.Fatal("clipping or repeated samples")
	}
}
