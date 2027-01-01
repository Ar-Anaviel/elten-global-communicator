// Explicit, short-lived audio invitations and confirmed group-bound calls.
package meowcaller

import (
	"context"
	"slices"
	"time"

	"github.com/purpshell/meowcaller/signaling"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// A sent offer is not an answered call. The bridge waits for a verified
// room acknowledgement and the media engine's first decoded audio packet.
func (c *Call) VoiceGroupConfirmed() bool {
	c.eng.mu.Lock()
	defer c.eng.mu.Unlock()
	m := c.eng.calls[c.id]
	return m != nil && m.call == c && m.group && m.direction == CallDirectionOutgoing &&
		m.voiceAnswered && !m.voiceClosing && m.groupUpdate != nil
}

// Keep every user and every device within the original confirmed set.
// Later updates can omit people who declined, but cannot invite outsiders.
func validVoiceTargets(u *signaling.GroupCallUpdate, self types.JID, targets []types.JID) bool {
	if len(targets) < 2 || len(targets) > 31 || len(u.Participants) == 0 || len(u.Participants) > len(targets)+1 ||
		u.ConnectedLimit < uint32(len(targets)+1) {
		return false
	}
	seen := make(map[types.JID]bool, len(u.Participants))
	for _, p := range u.Participants {
		if seen[p.JID] || (p.JID != self.ToNonAD() && !slices.Contains(targets, p.JID)) {
			return false
		}
		seen[p.JID] = true
		for _, device := range p.Devices {
			if device.JID.ToNonAD() != p.JID {
				return false
			}
		}
	}
	return true
}

// Consume every group response, including malformed ones. None may fall
// through to the private call relay handler or activate an incoming offer.
func (e *engine) voiceGroupAck(ack *waBinary.Node) bool {
	u, group, err := signaling.ParseInitialGroupCallAck(ack)
	if !group {
		return false
	}
	if err != nil || u == nil || u.GroupJID.Server != types.GroupServer || u.Media != "audio" ||
		u.CallID == "" || u.TransactionID == 0 || u.CallCreator.IsEmpty() {
		return true
	}
	infoCount, relayCount := 0, 0
	for _, child := range ack.GetChildren() {
		switch child.Tag {
		case "group_info":
			infoCount++
		case "relay":
			relayCount++
			if id := child.AttrGetter().OptionalString("call-id"); id != "" && id != u.CallID {
				return true
			}
		case "video", "link", "call_link", "error":
			return true
		}
	}
	a := ack.AttrGetter()
	id, from := a.String("id"), a.JID("from")
	if infoCount != 1 || relayCount > 1 || id == "" || a.String("class") != "call" ||
		a.String("type") != "offer" || !a.OK() {
		return true
	}
	e.mu.Lock()
	m := e.calls[u.CallID]
	if m == nil || !m.group || m.direction != CallDirectionOutgoing || m.voiceClosing || m.voiceAnswered ||
		m.groupUpdate != nil || m.localVideo || m.remoteVideo || m.creator != u.CallCreator ||
		m.voiceOfferID != id || m.voiceGroup != u.GroupJID || from != m.from || !validVoiceTargets(u, m.creator, m.voiceTargets) {
		e.mu.Unlock()
		return true
	}
	e.applyVoipSettingsCodec(m, ack, u.CallID)
	if m.voiceIncompatible {
		e.mu.Unlock()
		return true
	}
	m.voiceAnswered = true
	e.mu.Unlock()
	update := groupCallUpdateFromSignaling(*u)
	if e.applyGroupUpdate(update) && update.RekeyRequested {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if e.distributeRequestedGroupEpoch(ctx, update) != nil {
			e.finishCall(u.CallID, "failed")
		}
	}
	return true
}

func voiceGroupSnapshot(ev *events.CallOffer) *signaling.GroupCallUpdate {
	if ev == nil || ev.Data == nil || ev.Data.Tag != "offer" || ev.CallID == "" ||
		ev.GroupJID.Server != types.GroupServer || ev.GroupJID.User == "" || !voiceUser(ev.CallCreator) ||
		ev.Timestamp.After(time.Now().Add(10*time.Second)) || time.Since(ev.Timestamp) >= time.Minute ||
		signaling.OfferHasVideo(ev.Data) {
		return nil
	}
	if ev.From != types.NewJID(ev.CallID, "call") && ev.From != ev.GroupJID && ev.From.ToNonAD() != ev.CallCreator.ToNonAD() {
		return nil
	}
	attrs := ev.Data.AttrGetter()
	group := attrs.OptionalJIDOrEmpty("group-jid")
	if !attrs.OK() || !group.IsEmpty() && group != ev.GroupJID {
		return nil
	}
	info := ev.Data.GetChildByTag("group_info")
	for _, node := range []*waBinary.Node{ev.Data, &info} {
		a := node.AttrGetter()
		if flag, present := node.Attrs["joinable"]; present && flag != "1" {
			return nil
		}
		if media := a.OptionalString("media"); media != "" && media != "audio" {
			return nil
		}
		if a.OptionalBool("is_call_ended") || a.OptionalString("terminate_reason") != "" || !a.OK() {
			return nil
		}
	}
	u, ok, err := signaling.ParseGroupInviteSnapshot(ev.Data)
	if err != nil || !ok || u == nil || u.CallID != ev.CallID || u.CallCreator != ev.CallCreator ||
		u.Media != "audio" || len(u.Participants) == 0 || len(u.Participants) > 256 ||
		u.GroupJID.IsEmpty() && group.IsEmpty() || !u.GroupJID.IsEmpty() && u.GroupJID != ev.GroupJID {
		return nil
	}
	u.GroupJID = ev.GroupJID
	return u
}

// A room update is not an incoming call. Only prepare the server's own
// room after the user has selected it and the bridge has checked membership.
func (c *Client) PrepareVoiceRoom(u *signaling.GroupCallUpdate) *Call {
	if u == nil || !u.Joinable || u.TransactionID == 0 || u.Media != "audio" || u.RekeyRequested ||
		u.GroupJID.Server != types.GroupServer || !voiceUser(u.CallCreator) || u.CallID == "" || u.Relay != nil {
		return nil
	}
	self := c.wa.Store.GetLID().ToNonAD()
	for _, p := range u.Participants {
		if !self.IsEmpty() && p.JID == self && (p.State == "invited" || p.State == "ringing") {
			return c.prepareVoiceGroup(u, u.TransactionID)
		}
	}
	return nil
}

func (c *Client) prepareVoiceGroup(u *signaling.GroupCallUpdate, revision uint32) *Call {
	e := c.eng
	call := &Call{eng: e, id: u.CallID, peer: u.CallCreator, phase: CallPhaseRinging}
	e.mu.Lock()
	if e.calls[u.CallID] != nil {
		e.mu.Unlock()
		return nil
	}
	m := e.entry(u.CallID)
	m.voiceRoomRevision = revision
	m.call, m.direction, m.group = call, CallDirectionIncoming, true
	m.creator, m.from, m.voiceGroup = u.CallCreator, types.NewJID(u.CallID, "call"), u.GroupJID
	m.selfLID, m.peerLID = c.wa.Store.GetLID().String(), u.CallCreator.String()
	e.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	pre, err := signaling.BuildActiveGroupPreaccept(u.CallID, u.CallCreator, e.nextCallNodeID(), false)
	if err != nil || !e.applyGroupUpdate(groupCallUpdateFromSignaling(*u)) || e.transmitCallNode(ctx, pre) != nil {
		e.finishCall(u.CallID, "failed")
		return nil
	}
	if e.lookup(u.CallID) != m {
		return nil
	}
	return call
}

// Only the room can end the entire call. Individual participants leaving
// are reflected in roster updates, not a local hangup.
func (e *engine) groupTerminated(meta types.BasicCallMeta) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	m := e.calls[meta.CallID]
	return m != nil && m.group && !m.voiceClosing && m.from == meta.From &&
		m.creator.ToNonAD() == meta.CallCreator.ToNonAD() && (meta.GroupJID.IsEmpty() || meta.GroupJID == m.voiceGroup)
}

// The standard Whatsmeow handler sends its own acknowledgement. Consume only
// the two controls Meowcaller must acknowledge with an explicit type, and
// only while a selected group invitation or confirmed outgoing call owns it.
func (e *engine) handleVoiceGroup(node *waBinary.Node) bool {
	if node == nil || node.Tag != "call" {
		return false
	}
	children := node.GetChildren()
	if len(children) != 1 || (children[0].Tag != "group_update" && children[0].Tag != "enc_rekey") {
		return false
	}
	env, err := signaling.ParseCallControlEnvelope(node)
	if err != nil || node.AttrGetter().OptionalString("id") == "" || env.Timestamp.After(time.Now().Add(10*time.Second)) {
		return false
	}
	e.mu.Lock()
	m := e.calls[env.CallID]
	if m == nil || m.voiceClosing || !m.group || m.voiceGroup.IsEmpty() ||
		m.creator.ToNonAD() != env.CallCreator.ToNonAD() || m.groupUpdate == nil {
		e.mu.Unlock()
		return false
	}
	room, group, roster := m.from, m.voiceGroup, m.groupUpdate
	outgoing, creator, targets := m.direction == CallDirectionOutgoing, m.creator, m.voiceTargets
	if outgoing && (!m.voiceAnswered || env.CallCreator != creator) {
		e.mu.Unlock()
		return false
	}
	e.mu.Unlock()
	if env.Action.Tag == "group_update" {
		if env.From != room {
			return false
		}
		u, err := signaling.ParseGroupUpdate(&env.Action)
		if err != nil || u.Media != "audio" || !u.GroupJID.IsEmpty() && u.GroupJID != group || len(u.Participants) > 256 {
			return false
		}
		if outgoing && !validVoiceTargets(u, creator, targets) {
			return false
		}
	} else {
		if !voiceGroupMember(roster, env.From) || outgoing && !slices.Contains(targets, env.From.ToNonAD()) {
			return false
		}
	}
	return e.onCallRaw(node)
}

func voiceGroupMember(roster *groupCallUpdate, from types.JID) bool {
	if !voiceUser(from) {
		return false
	}
	for _, p := range roster.Participants {
		if p.JID.ToNonAD() != from.ToNonAD() && p.PN.ToNonAD() != from.ToNonAD() {
			continue
		}
		if len(p.Devices) == 0 {
			return true
		}
		for _, device := range p.Devices {
			if device.JID.Device == from.Device && device.JID.ToNonAD() == p.JID.ToNonAD() {
				return true
			}
		}
	}
	return false
}
