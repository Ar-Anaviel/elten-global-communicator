//go:build egk_voice

package main

import (
	"context"
	"strings"
	"sync/atomic"

	mc "github.com/purpshell/meowcaller"
	"github.com/purpshell/meowcaller/signaling"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const voiceCodec = "pcm48"

type meowEngine struct{ client *mc.Client }
type meowLink struct {
	engine        *meowEngine
	call          *mc.Call
	outgoingGroup bool
	accepted      atomic.Bool
	ended         atomic.Pointer[string]
}

// Only prepare an offer via the user's explicit Answer command. No auto-answer,
// diagnostic recorder or peer-selected video.
func newVoiceEngine(client *whatsmeow.Client) voiceBackend {
	c, err := mc.NewVoiceClient(client, func(*events.CallOffer) bool { return false })
	if err != nil || c == nil {
		return nil
	}
	return &meowEngine{client: c}
}

func (e *meowEngine) dial(ctx context.Context, peer types.JID) voiceLink {
	c, err := e.client.Call(ctx, peer.String())
	if err != nil || c == nil {
		return nil
	}
	link := &meowLink{engine: e, call: c}
	c.OnPeerAccept(func() { link.accepted.Store(true) })
	return link
}

func (e *meowEngine) dialGroup(ctx context.Context, group types.JID, targets []string, check func() bool) voiceLink {
	c, err := e.client.GroupCallWithOptions(ctx, targets, mc.GroupCallOptions{GroupJID: group.String(), VerifyGroup: check})
	if err != nil || c == nil {
		return nil
	}
	return &meowLink{engine: e, call: c, outgoingGroup: true}
}

func (e *meowEngine) supports(ev *events.CallOffer) bool { return e.client.SupportsVoiceOffer(ev) }

func (e *meowEngine) prepare(ev *events.CallOffer) voiceLink {
	return e.preparedLink(e.client.PrepareVoice(ev), ev.CallID, ev.CallCreator)
}

func (e *meowEngine) prepareRoom(room *signaling.GroupCallUpdate) voiceLink {
	return e.preparedLink(e.client.PrepareVoiceRoom(room), room.CallID, room.CallCreator)
}

func (e *meowEngine) preparedLink(c *mc.Call, id string, creator types.JID) voiceLink {
	if c == nil {
		return nil
	}
	if c.ID() != id || c.Peer().ToNonAD() != creator.ToNonAD() || c.IsVideo() || c.State() != mc.CallPhaseRinging {
		e.client.ForgetVoice(c.ID())
		return nil
	}
	return &meowLink{engine: e, call: c}
}

func (l *meowLink) answer() bool {
	if l.call.Answer() != nil {
		return false
	}
	l.accepted.Store(true)
	return true
}

func voiceOutcome(reason string) string {
	switch {
	case reason == "rejected":
		return "declined"
	case reason == "failed", reason == "media_ended", strings.HasPrefix(reason, "server:"):
		return "failed"
	default:
		return callOutcome(reason)
	}
}

func (l *meowLink) attach(p *voicePCM) {
	l.call.OnEnd(func(reason string) { state := voiceOutcome(reason); l.ended.Store(&state) })
	l.call.Receive(p)
	l.call.Play(p)
}

func (l *meowLink) groupMembers() []voiceMember {
	if l.call.IsVideo() {
		return nil
	}
	state, ok := l.call.GroupState()
	if !ok {
		return nil
	}
	return connectedVoiceMembers(state)
}

func connectedVoiceMembers(state mc.GroupCallState) []voiceMember {
	// Transaction zero can be a provisional list of invitation targets.
	if state.TransactionID == 0 || len(state.Participants) > maxVoiceMembers {
		return nil
	}
	members := make([]voiceMember, 0, len(state.Participants))
	for _, p := range state.Participants {
		if p.State == "connected" {
			members = append(members, voiceMember{jid: p.JID.ToNonAD(), pn: p.PN.ToNonAD()})
		}
	}
	return members
}

func (l *meowLink) state() string {
	if l.call.VoiceIncompatible() {
		return "failed"
	}
	switch l.call.State() {
	case mc.CallPhaseCalling:
		if l.outgoingGroup && l.call.VoiceGroupConfirmed() {
			return "ringing"
		}
		return "dialling"
	case mc.CallPhaseRinging:
		return "ringing"
	case mc.CallPhaseConnecting:
		return "connecting"
	case mc.CallPhaseActive:
		if l.accepted.Load() || l.outgoingGroup && l.call.VoiceGroupConfirmed() {
			return "connected"
		}
		return "ringing"
	case mc.CallPhaseEnded:
		if end := l.ended.Load(); end != nil && (*end == "missed" || *end == "declined" || *end == "failed") {
			return *end
		}
		return "ended"
	default:
		return "failed"
	}
}

func (l *meowLink) stop(hangup bool) {
	if hangup && l.call.State() != mc.CallPhaseEnded {
		_ = l.call.Hangup()
	}
	l.engine.client.ForgetVoice(l.call.ID())
}
