package meowcaller

import (
	"context"
	"net"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"go.mau.fi/whatsmeow"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
)

func TestEGKVoiceDelayedOfferKeepsOrdinaryEvents(t *testing.T) {
	wa := whatsmeow.NewClient(&store.Device{}, waLog.Noop)
	defer wa.RemoveEventHandlers()
	offers, ordinary := 0, 0
	gate := func(*events.CallOffer) bool { offers++; return false }
	wa.EnableDecryptedEventBuffer = true
	if _, err := NewVoiceClient(wa, gate); err == nil {
		t.Fatal("plaintext buffer enabled")
	}
	wa.EnableDecryptedEventBuffer = false
	c, err := NewVoiceClient(wa, gate)
	if err != nil || c.diag != nil {
		t.Fatal("voice setup")
	}
	if _, err = NewVoiceClient(wa, gate); err == nil {
		t.Fatal("duplicate engine")
	}
	wa.AddEventHandler(func(any) { ordinary++ })
	j := types.NewJID("1234", types.HiddenUserServer)
	ev := events.CallOffer{
		BasicCallMeta: types.BasicCallMeta{CallID: "test", Timestamp: time.Now(), From: j, CallCreator: j},
		Data:          &waBinary.Node{Tag: "offer"},
	}
	dispatch := wa.DangerousInternals().DispatchEvent
	dispatch(&ev)
	ev.Data.Content = []waBinary.Node{{Tag: "video"}}
	dispatch(&ev)
	ev.GroupJID = types.NewJID("123", types.GroupServer)
	ev.Data.Content = nil
	dispatch(&ev)
	if offers != 1 || ordinary != 3 || c.eng.lookup(ev.CallID) != nil {
		t.Fatal("incoming handler should not consume or prepare an invitation")
	}
	call := &Call{eng: c.eng, id: "local", phase: CallPhaseCalling}
	c.eng.calls[call.id] = &engineCall{call: call, direction: CallDirectionOutgoing, from: j, creator: j}
	m := types.BasicCallMeta{CallID: call.id, From: types.NewJID("9999", types.HiddenUserServer), CallCreator: j}
	dispatch(&events.CallTerminate{BasicCallMeta: m})
	if call.State() != CallPhaseCalling {
		t.Fatal("another contact ended the call")
	}
	m.From = j
	dispatch(&events.CallTerminate{BasicCallMeta: m})
	if call.State() != CallPhaseEnded || ordinary != 5 {
		t.Fatal("missed terminal event")
	}
}

func TestEGKVoiceOffer(t *testing.T) {
	j := types.NewJID("1234", types.HiddenUserServer)
	ev := events.CallOffer{
		BasicCallMeta: types.BasicCallMeta{CallID: "test", Timestamp: time.Now(), From: j, CallCreator: j},
		Data:          &waBinary.Node{Tag: "offer"},
	}
	if !eligibleVoice(&ev) {
		t.Fatal("private call filtered")
	}
	ev.Data.Content = []waBinary.Node{{Tag: "video"}}
	if eligibleVoice(&ev) {
		t.Fatal("video offer")
	}
	ev.Data.Content = nil
	ev.Data.Attrs = waBinary.Attrs{"media": "video"}
	if eligibleVoice(&ev) {
		t.Fatal("video declared by media attribute")
	}
	ev.Data.Attrs = waBinary.Attrs{"media": "audio"}
	if !eligibleVoice(&ev) {
		t.Fatal("audio declared by media attribute")
	}
	ev.Data.Attrs = waBinary.Attrs{"is_call_ended": "1"}
	if eligibleVoice(&ev) {
		t.Fatal("ended call")
	}
	ev.Data.Attrs = nil
	ev.GroupJID = types.NewJID("1234", types.GroupServer)
	if eligibleVoice(&ev) {
		t.Fatal("group call")
	}
	ev.GroupJID = types.EmptyJID
	ev.Timestamp = time.Now().Add(-65 * time.Second)
	if eligibleVoice(&ev) {
		t.Fatal("expired call")
	}
}

func TestEGKVoiceOfferRequiresLiveCodec(t *testing.T) {
	c := &Client{log: resolveConfig(nil).log}
	c.eng = newEngine(c)
	j := types.NewJID("1234", types.HiddenUserServer)
	ev := events.CallOffer{
		BasicCallMeta: types.BasicCallMeta{CallID: "test", Timestamp: time.Now(), From: j, CallCreator: j},
		Data:          &waBinary.Node{Tag: "offer"},
	}
	for settings, want := range map[string]bool{
		`{"encode":{"use_mlow_codec_v1":"true","frame_ms":"60"}}`:  true,
		`{"encode":{"use_mlow_codec_v1":"false","frame_ms":"60"}}`: false,
		`{"encode":{"use_mlow_codec_v1":"true","frame_ms":"20"}}`:  false,
	} {
		ev.Data.Content = []waBinary.Node{{Tag: "voip_settings", Content: []byte(settings)}}
		if got := c.SupportsVoiceOffer(&ev); got != want {
			t.Errorf("%s: supported %v", settings, got)
		}
	}
}

func TestEGKVoiceAnswerAndForget(t *testing.T) {
	c := &Client{log: resolveConfig(nil).log}
	e := newEngine(c)
	c.eng = e
	sends := 0
	e.sendCallNode = func(_ context.Context, node waBinary.Node) error {
		sends++
		if _, ok := node.GetOptionalChildByTag("accept"); !ok {
			t.Fatal("unexpected signalling")
		}
		return nil
	}
	call := &Call{eng: e, phase: CallPhaseRinging, id: "local"}
	key := []byte{1, 2}
	m := &engineCall{call: call, direction: CallDirectionIncoming, callKey: key}
	e.calls[call.id] = m
	m.relay = &relayData{}
	e.maybeStartMedia(call.id)
	if m.started || m.cancel != nil || sends != 0 {
		t.Fatal("unsolicited transport before user answer")
	}
	m.relay = nil
	if err := call.Answer(); err != nil || !m.voiceAnswered || sends != 1 || call.Answer() == nil {
		t.Fatal("answer must use exactly one confirmation")
	}
	c.ForgetVoice(call.id)
	c.ForgetVoice(call.id)
	if call.Hangup() == nil || call.Answer() == nil {
		t.Fatal("terminal call allowed stale action")
	}
	if sends != 1 || e.lookup(call.id) != nil || call.State() != CallPhaseEnded || key[0] != 0 || key[1] != 0 {
		t.Fatal("failed local shutdown")
	}
}

func TestEGKVoiceFirstAnswerSelectsOnlyInvitedDevice(t *testing.T) {
	wa := whatsmeow.NewClient(&store.Device{}, waLog.Noop)
	defer wa.RemoveEventHandlers()
	c, err := NewVoiceClient(wa, func(*events.CallOffer) bool { return false })
	if err != nil {
		t.Fatal(err)
	}
	e := c.eng
	creator := types.NewJID("111", types.HiddenUserServer)
	peer := types.NewJID("222", types.HiddenUserServer)
	phone, desktop, other, unknown := peer, peer, peer, peer
	desktop.Device, other.Device, unknown.Device = 2, 3, 4
	call := &Call{eng: e, phase: CallPhaseRinging, id: "local", peer: peer}
	m := &engineCall{
		call: call, direction: CallDirectionOutgoing, from: peer, creator: creator,
		voiceDevices: []types.JID{phone, desktop, other, other, creator},
	}
	e.calls[call.id] = m
	dismissals := make(map[types.JID]int)
	e.sendCallNode = func(_ context.Context, node waBinary.Node) error {
		action, ok := node.GetOptionalChildByTag("terminate")
		if !ok || node.Attrs["id"] == nil || action.Attrs["reason"] != "accepted_elsewhere" ||
			action.Attrs["call-id"] != call.id || action.Attrs["call-creator"] != creator {
			t.Fatal("invalid dismissal")
		}
		dismissals[node.Attrs["to"].(types.JID)]++
		return errVoice // One device being offline must not end the call.
	}
	dispatch := wa.DangerousInternals().DispatchEvent
	meta := types.BasicCallMeta{CallID: call.id, CallCreator: creator, From: unknown}
	accept := func() { dispatch(&events.CallAccept{BasicCallMeta: meta, Data: &waBinary.Node{Tag: "accept"}}) }
	accept()
	if m.voiceAnswered || len(dismissals) != 0 {
		t.Fatal("uninvited device took over")
	}
	meta.From = desktop
	meta.From.RawAgent = 1
	accept()
	accepted := 0
	call.OnPeerAccept(func() { accepted++ })
	accept()
	meta.From = other
	accept()
	dispatch(&events.CallReject{BasicCallMeta: meta})
	dispatch(&events.CallTerminate{BasicCallMeta: meta})
	if accepted != 1 || m.from.Device != desktop.Device || !m.voiceAnswered || call.State() != CallPhaseConnecting {
		t.Fatal("late sibling event changed the active call")
	}
	if len(dismissals) != 2 || dismissals[phone] != 1 || dismissals[other] != 1 {
		t.Fatal("wrong recipients or repeated dismissal")
	}
	meta.From = desktop
	dispatch(&events.CallTerminate{BasicCallMeta: meta})
	if call.State() != CallPhaseEnded {
		t.Fatal("selected device could not end the call")
	}
}

func TestEGKVoiceRelayTimeoutAndCancellation(t *testing.T) {
	for _, mode := range []string{"lost", "cancelled", "still ringing", "no first reply", "muted"} {
		t.Run(mode, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				e := newEngine(&Client{log: resolveConfig(nil).log})
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				call := &Call{eng: e, phase: CallPhaseActive, id: "call"}
				m := &engineCall{call: call, voiceAnswered: mode != "still ringing", cancel: cancel}
				e.calls[call.id] = m
				var packets atomic.Uint64
				if mode != "no first reply" {
					packets.Add(1)
				}
				var closed, sent int
				var reason string
				call.OnEnd(func(r string) { reason = r })
				e.sendCallNode = func(_ context.Context, node waBinary.Node) error {
					if _, ok := node.GetOptionalChildByTag("terminate"); ok {
						sent++
					}
					return errVoice
				}
				stop := e.watchVoiceRelay(ctx, call, &packets, func() error { closed++; return nil })
				synctest.Wait()
				for i := 0; i < 4; i++ {
					time.Sleep(7 * time.Second)
					if mode == "muted" {
						packets.Add(1) // Relay replies without microphone data.
					}
				}
				synctest.Wait()
				if closed != 0 || sent != 0 || reason != "" {
					t.Fatal("premature timeout")
				}
				if mode == "cancelled" {
					cancel()
					synctest.Wait()
					if closed != 1 {
						t.Fatal("blocked receiver left open on cancellation")
					}
				}
				time.Sleep(10 * time.Second)
				synctest.Wait()
				if mode == "lost" || mode == "no first reply" {
					if sent != 1 || closed != 1 || reason != "media_ended" || call.State() != CallPhaseEnded || call.Hangup() == nil {
						t.Fatal("lost relay should terminate only once even if signalling fails")
					}
				} else if sent != 0 || reason != "" {
					t.Fatal("unrelated state mistaken for relay loss")
				}
				stop()
				if closed != 1 {
					t.Fatal("relay release count", closed)
				}
			})
		})
	}
}

func TestEGKVoicePhoneWinsOverProvisionalDevice(t *testing.T) {
	e := newEngine(&Client{log: resolveConfig(nil).log})
	phone := types.NewJID("222", types.HiddenUserServer)
	desktop := phone
	desktop.Device = 4
	call := &Call{eng: e, phase: CallPhaseRinging, id: "local", peer: phone}
	var selected []string
	m := &engineCall{
		call: call, direction: CallDirectionOutgoing, from: phone, peerLID: desktop.String(),
		voiceDevices: []types.JID{phone, desktop},
		rekeyPeer: func(peer string) error {
			selected = append(selected, peer)
			return nil
		},
	}
	e.calls[call.id] = m
	e.acceptVoicePeer(&events.CallAccept{
		BasicCallMeta: types.BasicCallMeta{CallID: call.id, From: phone},
		Data:          &waBinary.Node{Tag: "accept"},
	})
	e.onRelay(call.id, &waBinary.Node{
		Tag: "relay", Attrs: waBinary.Attrs{"peer_pid": "1"},
		Content: []waBinary.Node{{Tag: "participant", Attrs: waBinary.Attrs{"pid": "1", "jid": desktop}}},
	})
	if m.peerLID != phone.String() || len(selected) != 1 || selected[0] != phone.String() {
		t.Fatal("late allocation overrode the phone that answered")
	}
}

func TestEGKVoiceRelay(t *testing.T) {
	for _, host := range []string{"127.0.0.1", "10.1.2.3", "100.64.5.6", "0.0.0.0", "169.254.1.2", "224.1.2.3"} {
		if publicVoiceRelay(&net.UDPAddr{IP: net.ParseIP(host), Port: 443}) {
			t.Fatal("accepted nonpublic relay")
		}
	}
	if !publicVoiceRelay(&net.UDPAddr{IP: net.ParseIP("203.0.113.1"), Port: 443}) {
		t.Fatal("valid relay filtered")
	}
	for _, cross := range []bool{false, true} {
		e := newEngine(&Client{log: resolveConfig(nil).log})
		j := types.NewJID("1234", types.HiddenUserServer)
		ev := &events.CallRelayLatency{BasicCallMeta: types.BasicCallMeta{CallID: "test", From: j, CallCreator: j}}
		attributes := waBinary.Attrs{"relay_name": "selected", "is_fna": "1", "c2r_rtt": "32"}
		field := "latency"
		if cross {
			attributes["xtoken_id"] = "2"
			field = "xlatency"
		} else {
			attributes["token_id"] = "2"
		}
		rd := parseRelayData(&waBinary.Node{Tag: "relay", Content: []waBinary.Node{
			{Tag: "te2", Attrs: waBinary.Attrs{"relay_name": "other"}, Content: []byte{203, 0, 113, 2, 1, 187}},
			{Tag: "te2", Attrs: attributes, Content: []byte{203, 0, 113, 1, 1, 187}},
		}})
		e.calls["test"] = &engineCall{direction: CallDirectionIncoming, relay: rd}
		sends := 0
		e.sendCallNode = func(_ context.Context, node waBinary.Node) error {
			child, ok := node.GetOptionalChildByTag("relaylatency", "te")
			if !ok || child.Attrs["relay_name"] != "selected" || child.Attrs[field] == nil {
				t.Fatal("reported wrong relay")
			}
			sends++
			if sends == 1 {
				return errVoice
			}
			return nil
		}
		for i := 0; i < 3; i++ {
			e.reportVoiceRelay(ev)
		}
		if sends != 2 {
			t.Fatal("relay should retry once on failure")
		}
	}
}
