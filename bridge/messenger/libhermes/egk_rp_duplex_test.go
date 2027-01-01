// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"encoding/binary"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/pion/logging"
	"github.com/pion/transport/v5/vnet"
	"github.com/pion/webrtc/v4"
)

// Both endpoints live on an isolated Pion router. No OS sockets, accounts,
// external signalling, TURN servers or actual audio devices are involved.
func TestRPVirtualDuplex(t *testing.T) {
	r, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: "1.2.3.0/24", LoggerFactory: logging.NewDefaultLoggerFactory()})
	if err != nil {
		t.Fatal(err)
	}
	nic := func(ip string) *vnet.Net {
		n, err := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{ip}})
		if err != nil {
			t.Fatal(err)
		}
		if err = r.AddNet(n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	n1, n2 := nic("1.2.3.100"), nic("1.2.3.101")
	if err = r.Start(); err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	a, b := rpPair(t)
	endpoint := func(n *vnet.Net, k *rpKeys) *rpMedia {
		var se webrtc.SettingEngine
		se.SetNet(n)
		se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
		pc, track, err := newRPPeer(nil, strings.TrimPrefix(k.local, k.owner+":"), se)
		if err != nil {
			t.Fatal(err)
		}
		m := newRPMedia(nil, false)
		m.pc, m.local, m.keys = pc, track, k
		pc.OnConnectionStateChange(m.transport)
		pc.OnTrack(m.receive)
		return m
	}
	l, h := endpoint(n1, a), endpoint(n2, b)
	defer l.close()
	defer h.close()
	describe := func(m *rpMedia, sdp webrtc.SessionDescription) webrtc.SessionDescription {
		complete := webrtc.GatheringCompletePromise(m.pc)
		if err := m.pc.SetLocalDescription(sdp); err != nil {
			t.Fatal(err)
		}
		select {
		case <-complete:
		case <-time.After(4 * time.Second):
			t.Fatal("ICE gathering stalled on vnet")
		}
		return *m.pc.LocalDescription()
	}
	offer, err := l.pc.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	local := describe(l, offer)
	signed, err := a.signedSDP(rpOfferDescription(local.SDP))
	if err != nil || !bytes.Contains(signed, []byte("a=x-dtls-auth:")) || bytes.Contains(signed, []byte("1.2.3.100")) {
		t.Fatal("offer privacy or signature", err)
	}
	// Pass both joins and the two encrypted key messages through the
	// production frame codec. Only the routing service is simulated here.
	var outgoing []rpSignal
	relay := rpFeed{transmit: func(_ context.Context, data []byte) error {
		frame, err := parseRPSignal(data)
		if err == nil {
			outgoing = append(outgoing, frame)
		}
		return err
	}}
	left := &rpDialog{owner: a.owner, peer: a.peer, session: "left"}
	right := &rpDialog{owner: b.owner, peer: b.peer, session: "right", room: "ROOM"}
	defer left.close()
	defer right.close()
	join := func(d *rpDialog, m *rpMedia, desc []byte) rpFields {
		state, err := m.keys.publicState()
		if err != nil {
			t.Fatal(err)
		}
		defer clear(state)
		req, err := d.join(rpAudioOffer{track: m.local.ID(), sdp: desc, publicState: state})
		if err != nil {
			t.Fatal(err)
		}
		defer clear(req)
		frame, err := parseRPSignal(req)
		if err != nil || frame.op != 1 || frame.head.text(3) != d.pending {
			t.Fatal("join request", err)
		}
		defer frame.erase()
		syncs := frame.body.fields(15)[1].(rpMap)
		var public rpFields
		if err = readRP(syncs["E2eeState"].(rpFields).binary(2), &public); err != nil {
			t.Fatal(err)
		}
		defer wipeRP(public)
		encoded, err := writeRP(rpFields{5: rpMap{m.keys.local: rpFields{1: public.binary(1), 3: int32(public.number(6))}}})
		if err != nil {
			t.Fatal(err)
		}
		return rpFields{1: int32(1), 2: encoded}
	}
	leftState := join(left, l, signed)
	// The virtual router needs host candidates. The signed description
	// sent to the relay above intentionally omits those local addresses.
	if err = h.pc.SetRemoteDescription(local); err != nil {
		t.Fatal(err)
	}
	answer, err := h.pc.CreateAnswer(nil)
	if err != nil {
		t.Fatal(err)
	}
	remote := describe(h, answer)
	signedAnswer, err := b.signedSDP(rpOfferDescription(remote.SDP))
	if err != nil {
		t.Fatal(err)
	}
	rightState := join(right, h, signedAnswer)
	joined := func(d *rpDialog, m *rpMedia, body rpFields) rpSignal {
		outgoing = nil
		head := rpFields{1: int32(0), 2: "ROOM", 3: d.pending, 6: int32(200)}
		if err := d.process(t.Context(), relay, m, rpExample(t, head, rpFields{2: body})); err != nil {
			t.Fatal("join reply", err)
		}
		if len(outgoing) != 2 || outgoing[0].op != 14 || outgoing[1].op != 17 {
			t.Fatal("missing subscription or key")
		}
		return outgoing[1]
	}
	toRight := joined(left, l, rpFields{1: rpFields{1: []byte(remote.SDP)}, 8: rpMap{"E2eeState": rightState}})
	toLeft := joined(right, h, rpFields{8: rpMap{"E2eeState": leftState}})
	wait := func(test func() bool, what string) {
		until := time.Now().Add(5 * time.Second)
		for !test() {
			if time.Now().After(until) {
				t.Fatal(what)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	wait(func() bool {
		return l.pc.ConnectionState() == webrtc.PeerConnectionStateConnected && h.pc.ConnectionState() == webrtc.PeerConnectionStateConnected
	}, "DTLS failed")
	if state, _, stage, _ := l.status(); state == "connected" || stage != "joined" {
		t.Fatal("transport without verified keys marked connected")
	}
	for dest, frame := range map[*rpDialog]rpSignal{left: toLeft, right: toRight} {
		m := l
		if dest == right {
			m = h
		}
		outgoing = nil
		if err = dest.process(t.Context(), relay, m, frame); err != nil || len(outgoing) != 1 || outgoing[0].op != 19 {
			t.Fatal("receive key", err)
		}
		wait(func() bool { s, _, stage, _ := m.status(); return s == "connected" && stage == "connected" }, "media not authenticated")
	}
	tone := make([]byte, 1920)
	for i := range 960 {
		v := int16(math.Sin(float64(i)*math.Pi/48) * 12000)
		binary.LittleEndian.PutUint16(tone[2*i:], uint16(v))
	}
	for _, pair := range [][2]*rpMedia{{l, h}, {h, l}} {
		got := false
		for range 40 {
			if _, err = pair[0].exchange(tone); err != nil {
				t.Fatal(err)
			}
			time.Sleep(20 * time.Millisecond)
			samples, err := pair[1].exchange(nil)
			if err != nil {
				t.Fatal(err)
			}
			if len(samples) == 1920 && !bytes.Equal(samples, make([]byte, 1920)) {
				got = true
				break
			}
		}
		if !got {
			t.Fatal("synthetic audio did not pass through WebRTC")
		}
	}
	l.finish("ended", nil)
	if samples, err := l.exchange(tone); len(samples) != 0 || err != nil {
		t.Fatal("late audio")
	}
}
