// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"errors"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/pion/ice/v4"
	"github.com/pion/logging"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

// No hardware or audio file is involved in this layer. Each SFU session
// has one outgoing Opus track and one receiver per verified participant.
type rpMedia struct {
	group       *rpGroup
	mix         *rpGroupAudio
	groupNames  []string
	groupSlots  []int
	rosterSent  time.Time
	core        *Core
	keys        *rpKeys
	negotiation rpNegotiation
	pc          *webrtc.PeerConnection
	local       *webrtc.TrackLocalStaticSample
	stop        chan struct{}
	muteEvents  chan bool
	muted       bool
	once        sync.Once

	mu                             sync.Mutex
	codec                          *rpAudio
	pcm                            []byte
	receiving                      bool
	up                             bool
	state                          string
	stage                          rpStage
	connected, ended, disconnected time.Time
	failure                        error
}

// This ordinal is the last confirmed step, independent of the call outcome.
// No peer identifiers, server responses or transport errors are exported.
type rpStage uint8

const (
	rpInvitation rpStage = iota + 1
	rpOffer
	rpJoin
	rpJoinSent
	rpJoined
	rpConnected
)

func (s rpStage) label() string {
	switch s {
	case rpInvitation:
		return "invitation"
	case rpOffer:
		return "offer"
	case rpJoin:
		return "join"
	case rpJoinSent:
		return "join_sent"
	case rpJoined:
		return "joined"
	case rpConnected:
		return "connected"
	}
	return ""
}

func newRPMedia(c *Core, incoming bool) *rpMedia {
	state, stage := "dialling", rpOffer
	if incoming {
		state, stage = "connecting", rpInvitation
	}
	return &rpMedia{core: c, state: state, stage: stage, stop: make(chan struct{}), muteEvents: make(chan bool, 1)}
}

func (m *rpMedia) advance(stage rpStage) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.ended.IsZero() && stage > m.stage {
		m.stage = stage
	}
}

func (m *rpMedia) done() <-chan struct{} { return m.stop }

func (m *rpMedia) changes() <-chan bool { return m.muteEvents }

func (m *rpMedia) finish(state string, err error) {
	m.once.Do(func() {
		m.mu.Lock()
		m.state, m.failure, m.ended = state, err, time.Now()
		clear(m.pcm)
		m.pcm = nil
		if m.mix != nil {
			m.mix.close()
			m.mix = nil
		}
		m.groupNames, m.groupSlots = nil, nil
		m.mu.Unlock()
		close(m.stop)
	})
}

// Called only by the owner of the signalling loop, including on failure.
func (m *rpMedia) close() {
	m.finish("ended", nil)
	if m.pc != nil {
		_ = m.pc.Close()
	}
	m.negotiation.close()
	if m.keys != nil {
		m.keys.erase()
	}
	m.mu.Lock()
	if m.codec != nil {
		m.codec.close()
		m.codec = nil
	}
	m.mu.Unlock()
}

func (m *rpMedia) status() (string, int, string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	duration := -1
	if !m.connected.IsZero() && m.state == "ended" {
		duration = min(86400, max(0, int(m.ended.Sub(m.connected).Seconds())))
	}
	return m.state, duration, m.stage.label(), m.failure
}

func (m *rpMedia) refreshLocked() {
	if m.ended.IsZero() && m.up && m.codec != nil && m.connected.IsZero() {
		m.stage = rpConnected
		m.state = "connected"
		m.connected = time.Now()
	}
}

func (m *rpMedia) transport(state webrtc.PeerConnectionState) {
	if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
		m.finish("failed", nil)
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.up = state == webrtc.PeerConnectionStateConnected
	if m.up {
		m.disconnected = time.Time{}
	} else if !m.connected.IsZero() && m.disconnected.IsZero() {
		m.disconnected = time.Now()
		clear(m.pcm)
		m.pcm = nil
		if m.mix != nil {
			for _, source := range m.mix.speakers {
				clear(source.pcm)
				source.pcm = nil
			}
		}
	}
	m.refreshLocked()
}

func (m *rpMedia) receive(track *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
	defer func() {
		if recover() != nil {
			m.finish("failed", ErrEncryption)
		}
	}()
	if track.Kind() != webrtc.RTPCodecTypeAudio || !strings.EqualFold(track.Codec().MimeType, webrtc.MimeTypeOpus) {
		m.finish("failed", ErrEncryption)
		return
	}
	m.mu.Lock()
	if m.group == nil && m.receiving {
		m.mu.Unlock()
		m.finish("failed", ErrEncryption)
		return
	}
	if m.group == nil {
		m.receiving = true
	}
	m.mu.Unlock()
	defer func() { m.mu.Lock(); m.receiving = false; m.mu.Unlock() }()
	for {
		pkt, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		if len(pkt.Payload) == 0 {
			continue
		}
		if m.group != nil {
			err = m.acceptGroupPacket(track.ID(), track.StreamID(), pkt.Payload)
		} else {
			err = m.acceptPacket(pkt.Payload)
		}
		if err != nil {
			m.finish("failed", ErrEncryption)
			return
		}
	}
}

func (m *rpMedia) acceptPacket(payload []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.state != "connected" || !m.up || m.codec == nil {
		return nil
	}
	pcm, err := m.codec.decode(payload)
	if errors.Is(err, errRPAudioReplay) {
		return nil
	}
	if err != nil {
		return err
	}
	defer clear(pcm)
	// At most 120 ms of audio may survive a scheduling hiccup.
	const capBytes = 6 * 1920
	if len(m.pcm)+len(pcm) > capBytes {
		old := m.pcm
		m.pcm = bytes.Clone(old[len(old)+len(pcm)-capBytes:])
		clear(old)
	}
	m.pcm = append(m.pcm, pcm...)
	return nil
}

func (m *rpMedia) exchange(pcm []byte, muted ...int) ([]byte, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.state != "connected" || !m.up || m.codec == nil {
		return nil, nil
	}
	// Muted input produces no outbound packet. No microphone data is queued.
	for _, index := range muted {
		if m.mix == nil || index < 0 || index >= rpMaxAudio-1 {
			return nil, ErrAccount
		}
	}
	if muted := len(pcm) == 0; m.muted != muted {
		m.muted = muted
		select {
		case <-m.muteEvents:
		default:
		}
		m.muteEvents <- muted
	}
	if len(pcm) > 0 {
		frame, err := m.codec.encode(pcm)
		if err != nil {
			return nil, err
		}
		defer clear(frame)
		if err = m.local.WriteSample(media.Sample{Data: frame, Duration: 20 * time.Millisecond}); err != nil {
			return nil, err
		}
	}
	if m.mix != nil {
		return m.mix.next(muted...), nil
	}
	if len(m.pcm) < 1920 {
		return nil, nil
	}
	frame := bytes.Clone(m.pcm[:1920])
	rest := copy(m.pcm, m.pcm[1920:])
	clear(m.pcm[rest:])
	m.pcm = m.pcm[:rest]
	return frame, nil
}

func newRPPeer(servers []webrtc.ICEServer, stream string, settings webrtc.SettingEngine) (*webrtc.PeerConnection, *webrtc.TrackLocalStaticSample, error) {
	var engine webrtc.MediaEngine
	opus := webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2, SDPFmtpLine: "minptime=10;useinbandfec=1"}
	if err := engine.RegisterCodec(webrtc.RTPCodecParameters{RTPCodecCapability: opus, PayloadType: 111}, webrtc.RTPCodecTypeAudio); err != nil {
		return nil, nil, err
	}
	if err := engine.RegisterHeaderExtension(webrtc.RTPHeaderExtensionCapability{URI: "urn:ietf:params:rtp-hdrext:sdes:mid"}, webrtc.RTPCodecTypeAudio); err != nil {
		return nil, nil, err
	}
	settings.LoggerFactory = &logging.DefaultLoggerFactory{DefaultLogLevel: logging.LogLevelDisabled, Writer: io.Discard}
	settings.SetRemoteIPFilter(rpPublicIP)
	settings.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	settings.SetICETimeouts(6*time.Second, 15*time.Second, 2*time.Second)
	api := webrtc.NewAPI(webrtc.WithMediaEngine(&engine), webrtc.WithSettingEngine(settings))
	pc, err := api.NewPeerConnection(webrtc.Configuration{ICEServers: servers, BundlePolicy: webrtc.BundlePolicyMaxBundle})
	if err != nil {
		return nil, nil, err
	}
	track, err := webrtc.NewTrackLocalStaticSample(opus, uuid.NewString(), stream)
	if err != nil {
		pc.Close()
		return nil, nil, err
	}
	sender, err := pc.AddTrack(track)
	if err != nil {
		pc.Close()
		return nil, nil, err
	}
	go func() {
		for {
			if _, _, err := sender.ReadRTCP(); err != nil {
				return
			}
		}
	}()
	return pc, track, nil
}

func rpOfferDescription(sdp string) string {
	// The SFU never needs the user's LAN addresses. Keep public candidates
	// and TURN relay routes, stripping the corresponding local base address.
	lines := strings.Split(sdp, "\r\n")
	out := lines[:0]
	for _, line := range lines {
		if strings.HasPrefix(line, "a=candidate:") {
			if strings.Contains(line, " typ host") {
				continue
			}
			parts := strings.Fields(line)
			clean := parts[:0]
			for i := 0; i < len(parts); i++ {
				if parts[i] == "raddr" || parts[i] == "rport" {
					i++
					continue
				}
				clean = append(clean, parts[i])
			}
			line = strings.Join(clean, " ")
		}
		out = append(out, line)
	}
	return strings.Join(out, "\r\n")
}

func (m *rpMedia) offer(ctx context.Context, owner, peer string, ring *rpSignal, group *rpGroup) (rpAudioOffer, error) {
	m.group = group
	if !m.core.voiceReady() {
		return rpAudioOffer{}, ErrEncryption
	}
	e := m.core.e2eeClient()
	if e == nil || e.Store == nil || e.Store.ID == nil || e.Store.ID.User != owner {
		return rpAudioOffer{}, ErrAccount
	}
	keys, err := newRPKeys(owner, peer, int32(e.Store.ID.Device), e.Store.GetIdentityKeyPair(), m.core.knownVoiceDevice)
	if err != nil {
		return rpAudioOffer{}, err
	}
	m.keys = keys
	servers := rpServers(ring)
	if len(servers) == 1 {
		servers = append(servers, m.core.discoverRPServers(ctx)...)
	}
	if ctx.Err() != nil {
		return rpAudioOffer{}, ctx.Err()
	}
	pc, track, err := newRPPeer(servers, strings.TrimPrefix(keys.local, owner+":"), webrtc.SettingEngine{})
	if err != nil {
		return rpAudioOffer{}, err
	}
	m.pc, m.local = pc, track
	pc.OnConnectionStateChange(m.transport)
	pc.OnTrack(m.receive)
	offer, err := pc.CreateOffer(nil)
	if err != nil {
		return rpAudioOffer{}, err
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	if err = pc.SetLocalDescription(offer); err != nil {
		return rpAudioOffer{}, err
	}
	select {
	case <-gathered:
	case <-time.After(1800 * time.Millisecond):
	case <-ctx.Done():
		return rpAudioOffer{}, ctx.Err()
	case <-m.stop:
		return rpAudioOffer{}, ErrPending
	}
	sd := pc.LocalDescription()
	if sd == nil || m.core.e2eeClient() != e {
		return rpAudioOffer{}, ErrAccount
	}
	if group != nil && group.thread != "" {
		if err = group.verify(ctx, owner, e.GetGroupInfo); err != nil {
			return rpAudioOffer{}, err
		}
		if m.core.e2eeClient() != e || !m.core.Online() {
			return rpAudioOffer{}, ErrGroupUnavailable
		}
	}
	signed, err := keys.signedSDP(rpOfferDescription(sd.SDP))
	if err != nil {
		return rpAudioOffer{}, err
	}
	pub, err := keys.publicState()
	if err != nil {
		clear(signed)
		return rpAudioOffer{}, err
	}
	return rpAudioOffer{track: track.ID(), sdp: signed, publicState: pub}, nil
}

func (m *rpMedia) participant(s *rpSignal) {
	if s.op == 10 {
		switch s.body.number(1) {
		case 4, 6:
			m.finish("declined", nil)
		case 3, 7, 12, 14, 18, 20, 21:
			m.finish("failed", nil)
		default:
			m.finish("ended", nil)
		}
		return
	}
	rows, _ := s.body[2].(rpMap)
	peer, _ := rows[m.keys.peer].(rpFields)
	n := peer.number(1)
	switch n {
	case 1:
		m.finish("ended", nil)
	case 2:
		m.finish("missed", nil)
	case 3, 11:
		m.finish("declined", nil)
	case 4, 5, 10, 12, 15, 16, 17, 18:
		m.finish("failed", nil)
	case 7, 8, 9:
		m.mu.Lock()
		if m.ended.IsZero() && m.connected.IsZero() {
			if n == 7 {
				m.state = "ringing"
			} else {
				m.state = "connecting"
			}
		}
		m.mu.Unlock()
	}
}

func (m *rpMedia) staleDescription(s *rpSignal) bool {
	return s.op == 3 && m.negotiation.versioned && s.body.number(2) >= 0 && s.body.number(2) <= m.negotiation.version
}

func (m *rpMedia) observeState(ctx context.Context, version int64, data []byte) ([][]byte, error) {
	if m.group == nil {
		return m.keys.observe(ctx, data)
	}
	if version > 0 {
		if version <= m.group.stateVersion {
			return nil, nil
		}
		m.group.stateVersion = version
	}
	return m.groupState(ctx, data)
}

func (m *rpMedia) update(ctx context.Context, s *rpSignal) ([][]byte, error) {
	var wrapped [][]byte
	var err error
	receive := m.keys.receive
	if m.group != nil {
		if m.group.expired(time.Now()) {
			return nil, ErrGroupChanged
		}
		receive = m.groupKey
		if s.op == 11 {
			if m.group.frozen {
				return m.liveRoster(ctx, s)
			}
			return nil, m.groupRoster(ctx, s)
		}
	}
	switch s.op {
	case 6:
		return nil, m.negotiation.apply(m.pc, s)
	case 2, 3:
		if m.staleDescription(s) {
			return nil, nil
		}
		if err = m.negotiation.apply(m.pc, s); err != nil {
			return nil, err
		}
		idx := int16(8)
		if s.op == 3 {
			idx = 10
		}
		store, _ := s.body[idx].(rpMap)
		if state, ok := store["E2eeState"].(rpFields); ok {
			wrapped, err = m.observeState(ctx, state.number(1), state.binary(2))
		} else if store["E2eeState"] != nil {
			return nil, ErrEncryption
		}
	case 16, 30, 32:
		if s.op == 16 {
			store, _ := s.body[7].(rpMap)
			if state, ok := store["E2eeState"].(rpFields); ok {
				wrapped, err = m.observeState(ctx, state.number(1), state.binary(2))
			}
		} else if topic, version, state := rpNotice(s); topic == "E2eeState" {
			wrapped, err = m.observeState(ctx, version, state)
		}
	case 11:
		m.participant(s)
	case 17:
		data := s.body.fields(1).fields(3).fields(1)
		if data.text(1) == "E2eeKey" {
			err = receive(ctx, data.binary(2))
		}
	}
	if err != nil {
		return wrapped, err
	}
	if m.group != nil {
		return wrapped, m.enableGroupAudio(ctx)
	}
	if len(m.keys.rx) == 32 {
		m.mu.Lock()
		defer m.mu.Unlock()
		if m.codec == nil && m.ended.IsZero() {
			m.codec, err = newRPAudio(m.keys.tx, m.keys.rx)
			if err != nil {
				return wrapped, err
			}
			m.refreshLocked()
		}
	}
	return wrapped, nil
}
