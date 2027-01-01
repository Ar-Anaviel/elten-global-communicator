// EGK's voice-only adapter for the MIT-licensed Meowcaller client.
package meowcaller

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/purpshell/meowcaller/signaling"
	"go.mau.fi/whatsmeow"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

var errVoice = errors.New("voice call unavailable")

// NewVoiceClient never enables diagnostic recording. A rejected gate still
// permits ordinary Whatsmeow listeners to display and decline invitations.
func NewVoiceClient(wa *whatsmeow.Client, gate func(*events.CallOffer) bool) (*Client, error) {
	if wa == nil || wa.Store == nil || gate == nil || wa.EnableDecryptedEventBuffer {
		return nil, errVoice
	}
	c := &Client{wa: wa, log: resolveConfig(nil).log}
	e := newEngine(c)
	c.eng = e
	e.rawCallHookErr = errVoice // no general raw adapter for call links or room controls
	if err := e.installCallAckHook(); err != nil {
		return nil, err
	}
	e.voiceGroupHook = true
	wa.AddEventHandler(func(event any) {
		switch ev := event.(type) {
		case *events.CallOffer:
			if eligibleVoice(ev) && gate(ev) {
				c.PrepareVoice(ev)
			}
		case *events.CallPreAccept:
			if e.voicePeer(ev.BasicCallMeta) {
				e.onPreAccept(ev)
			}
		case *events.CallAccept:
			if e.voicePeer(ev.BasicCallMeta) {
				e.acceptVoicePeer(ev)
			}
		case *events.CallTransport:
			if e.voicePeer(ev.BasicCallMeta) {
				e.onRelay(ev.CallID, ev.Data)
			}
		case *events.CallRelayLatency:
			if e.voicePeer(ev.BasicCallMeta) {
				e.onRelay(ev.CallID, ev.Data)
				e.reportVoiceRelay(ev)
			}
		case *events.CallReject:
			if e.voicePeer(ev.BasicCallMeta) {
				e.onReject(ev)
			}
		case *events.CallTerminate:
			if e.voicePeer(ev.BasicCallMeta) || e.groupTerminated(ev.BasicCallMeta) {
				e.onTerminate(ev.CallID, ev.Reason)
			}
		}
	})
	return c, nil
}

func (e *engine) installCallAckHook() error {
	if e == nil || e.c == nil || e.c.wa == nil {
		return errVoice
	}
	return e.c.wa.RegisterVoiceHandlers(func(node *waBinary.Node) {
		// Dismissing another device may fail without affecting the active one.
		if node.AttrGetter().OptionalString("type") != "terminate" {
			e.onCallAck(node)
		}
	}, e.handleVoiceGroup)
}

// Never let an invitation turn a relay connection into a local connection.
func publicVoiceRelay(addr *net.UDPAddr) bool {
	ip := addr.IP.To4()
	return addr.Port > 0 && addr.Port <= 65535 && ip != nil && ip.IsGlobalUnicast() &&
		!ip.IsPrivate() && ip[0] != 0 && ip[0] < 224 && !(ip[0] == 100 && ip[1]&192 == 64)
}

func voiceTokenID(endpoint *waBinary.Node) (uint32, bool) {
	attrs := endpoint.AttrGetter()
	if id, err := strconv.ParseUint(attrs.OptionalString("token_id"), 10, 32); err == nil {
		return uint32(id), false
	}
	id, err := strconv.ParseUint(attrs.OptionalString("xtoken_id"), 10, 32)
	return uint32(id), err == nil
}

// Report the selected inbound endpoint, not the peer's list of probes.
// The first successful report is final. A failed send permits a retry.
func (e *engine) reportVoiceRelay(ev *events.CallRelayLatency) {
	e.mu.Lock()
	m := e.calls[ev.CallID]
	if m == nil || m.direction != CallDirectionIncoming || m.group || m.voiceRelaySent || m.relay == nil {
		e.mu.Unlock()
		return
	}
	ep := getMediaRelayEndpoint(m.relay, true)
	if ep == nil || len(ep.addresses) == 0 || ep.relayName == "" {
		e.mu.Unlock()
		return
	}
	m.voiceRelaySent = true
	e.mu.Unlock()
	addr := ep.addresses[0]
	latency := ep.latency
	if latency == 0 {
		latency = 40
	}
	ip := net.ParseIP(addr.ipv4).To4()
	if ip == nil || addr.port == 0 {
		return
	}
	response := signaling.BuildRelayLatency(&signaling.RelayLatencyParams{
		CallID: ev.CallID, To: ev.From, CallCreator: ev.CallCreator,
		RelayName: ep.relayName, LatencyMs: latency,
		AddressBytes: binary.BigEndian.AppendUint16(ip, addr.port),
	})
	if ep.crossRegion {
		child, ok := response.GetOptionalChildByTag("relaylatency", "te")
		if !ok {
			return
		}
		child.Attrs["xlatency"] = child.Attrs["latency"]
		delete(child.Attrs, "latency")
	}
	response.Attrs["id"] = e.nextCallNodeID()
	if e.transmitCallNode(context.Background(), response) != nil {
		e.mu.Lock()
		m.voiceRelaySent = false
		e.mu.Unlock()
	}
}

func voiceUser(jid types.JID) bool {
	return jid.User != "" && (jid.Server == types.HiddenUserServer || jid.Server == types.DefaultUserServer)
}

func (e *engine) voicePeer(meta types.BasicCallMeta) bool {
	if !meta.GroupJID.IsEmpty() || !voiceUser(meta.From) {
		return false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	m := e.calls[meta.CallID]
	if m == nil || m.voiceClosing || m.from.ToNonAD() != meta.From.ToNonAD() || m.creator.ToNonAD() != meta.CallCreator.ToNonAD() {
		return false
	}
	// A delayed reject or terminate from another device must not end the call.
	return m.direction != CallDirectionOutgoing || !m.voiceAnswered || m.from.Device == meta.From.Device
}

// Only the first answer to our outgoing invitation selects a device.
// Compare the user and device, ignoring the optional JID agent field.
func (e *engine) acceptVoicePeer(ev *events.CallAccept) {
	e.mu.Lock()
	m := e.calls[ev.CallID]
	if m == nil || m.group || m.direction != CallDirectionOutgoing || m.voiceAnswered || m.voiceClosing {
		e.mu.Unlock()
		return
	}
	targets := make(map[uint16]types.JID)
	for _, dev := range m.voiceDevices {
		if dev.ToNonAD() == ev.From.ToNonAD() {
			targets[dev.Device] = dev
		}
	}
	if _, invited := targets[ev.From.Device]; !invited {
		e.mu.Unlock()
		return
	}
	delete(targets, ev.From.Device)
	m.voiceDevices = nil
	m.voiceAnswered = true
	m.from = ev.From
	creator := m.creator
	e.mu.Unlock()

	e.onAccept(ev)
	if len(targets) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	reason := "accepted_elsewhere"
	for _, target := range targets {
		if ctx.Err() != nil || e.lookup(ev.CallID) != m {
			break
		}
		node := signaling.BuildTerminate(&signaling.TerminateParams{
			CallID: ev.CallID, To: target, CallCreator: creator, Reason: &reason,
		})
		node.Attrs["id"] = e.nextCallNodeID()
		_ = e.transmitCallNode(ctx, node)
	}
}

func eligibleVoice(ev *events.CallOffer) bool {
	if ev == nil || ev.Data == nil || ev.Data.Tag != "offer" || ev.CallID == "" || !ev.GroupJID.IsEmpty() ||
		!voiceUser(ev.From) || !voiceUser(ev.CallCreator) || ev.From.ToNonAD() != ev.CallCreator.ToNonAD() ||
		ev.Timestamp.After(time.Now().Add(10*time.Second)) || time.Since(ev.Timestamp) >= time.Minute ||
		signaling.OfferHasVideo(ev.Data) {
		return false
	}
	attrs := ev.Data.AttrGetter()
	if media := attrs.OptionalString("media"); media != "" && media != "audio" {
		return false
	}
	if attrs.OptionalBool("is_call_ended") || attrs.OptionalString("terminate_reason") != "" || !attrs.OK() {
		return false
	}
	_, group, err := signaling.ParseGroupInviteSnapshot(ev.Data)
	return !group && err == nil
}

// This version's live encoder only sends MLow in 60 ms frames, even when
// its settings parser recognises Opus. Never offer an unusable Answer.
func (c *Client) SupportsVoiceOffer(ev *events.CallOffer) bool {
	if !eligibleVoice(ev) && voiceGroupSnapshot(ev) == nil {
		return false
	}
	var m engineCall
	c.eng.applyVoipSettingsCodec(&m, ev.Data, ev.CallID)
	return !m.voiceIncompatible
}

func (c *Call) VoiceIncompatible() bool {
	c.eng.mu.Lock()
	defer c.eng.mu.Unlock()
	m := c.eng.calls[c.id]
	return m != nil && m.call == c && m.voiceIncompatible
}

// PrepareVoice is the delayed path for EGK's explicit Answer action. Its
// caller owns a single-use invitation and rechecks expiry after preparation.
func (c *Client) PrepareVoice(ev *events.CallOffer) *Call {
	if !c.SupportsVoiceOffer(ev) || c.eng.lookup(ev.CallID) != nil {
		return nil
	}
	if !ev.GroupJID.IsEmpty() {
		snapshot := voiceGroupSnapshot(ev)
		if snapshot == nil {
			return nil
		}
		return c.prepareVoiceGroup(snapshot, 0)
	} else {
		c.eng.onOffer(ev)
	}
	if m := c.eng.lookup(ev.CallID); m != nil {
		return m.call
	}
	return nil
}

// ForgetVoice releases local resources without sending a network action.
func (c *Client) ForgetVoice(id string) {
	c.eng.finishCall(id, "forgotten")
}

// A manual hangup and a transport timeout may happen together. End locally
// first so an unavailable signalling connection cannot keep the call alive.
func (e *engine) stopVoice(call *Call, outcome string) error {
	e.mu.Lock()
	m := e.calls[call.id]
	if m == nil || m.call != call || m.voiceClosing {
		e.mu.Unlock()
		return errVoice
	}
	m.voiceClosing = true
	to, creator := m.from, m.creator
	e.mu.Unlock()
	e.finishCall(call.id, outcome)
	node := signaling.BuildTerminate(&signaling.TerminateParams{CallID: call.id, To: to, CallCreator: creator})
	node.Attrs["id"] = e.nextCallNodeID()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return e.transmitCallNode(ctx, node)
}

// Recv can block indefinitely. This goroutine owns closing the channel,
// including on cancellation while the receiver is blocked. Count every
// relay reply, even a keepalive when both microphones are muted.
func (e *engine) watchVoiceRelay(ctx context.Context, call *Call, packets *atomic.Uint64, release func() error) func() {
	ctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer release()
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		var count uint64
		last := time.Now()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
			}
			e.mu.Lock()
			m := e.calls[call.id]
			active := m != nil && m.call == call && m.voiceAnswered && !m.voiceClosing
			e.mu.Unlock()
			if n := packets.Load(); !active || n != count {
				last, count = time.Now(), n
			} else if time.Since(last) >= 30*time.Second {
				if ctx.Err() == nil {
					_ = e.stopVoice(call, "media_ended")
				}
				return
			}
		}
	}()
	return func() {
		cancel()
		<-done
	}
}

// Answer directly after user confirmation, matching the later upstream
// one-to-one flow. A peer mute notification is never permission to answer.
func (e *engine) answer(call *Call) error {
	e.mu.Lock()
	m := e.calls[call.id]
	if m == nil || m.call != call || m.direction != CallDirectionIncoming ||
		m.voiceRoomRevision != 0 && (m.groupUpdate == nil || m.groupUpdate.TransactionID != m.voiceRoomRevision) ||
		m.localVideo || m.remoteVideo || m.voiceIncompatible || m.voiceClosing || m.voiceAnswering || m.voiceAnswered {
		e.mu.Unlock()
		return errVoice
	}
	m.voiceAnswering = true
	to, creator, group := m.from, m.creator, m.group
	e.mu.Unlock()
	var accept waBinary.Node
	var err error
	if group {
		accept, err = signaling.BuildActiveGroupAccept(call.id, creator, e.nextCallNodeID())
	} else {
		accept = signaling.BuildAccept(&signaling.AcceptParams{
			CallID: call.id, To: to, CallCreator: creator, AudioRates: []string{"16000"},
			Metadata: waBinary.Attrs{"peer_abtest_bucket_id_list": "125208,94276"},
		})
		accept.Attrs["id"] = e.nextCallNodeID()
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err != nil || e.transmitCallNode(ctx, accept) != nil {
		e.finishCall(call.id, "failed")
		return errVoice
	}
	e.mu.Lock()
	if e.calls[call.id] != m {
		e.mu.Unlock()
		return errVoice
	}
	m.voiceAnswered = true
	e.mu.Unlock()
	call.setPhase(CallPhaseConnecting)
	e.maybeStartMedia(call.id)
	return nil
}
