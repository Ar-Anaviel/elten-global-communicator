package main

import (
	"encoding/json"
	"errors"
	"net"
	"strings"
	"sync"
	"time"
)

type mediaProtocol struct {
	MinLayer, MaxLayer int
	UDP, Reflector     bool
	Versions           []string
}

type mediaConfig struct {
	Peer               int64
	Outgoing, AllowP2P bool
	Key                []byte
	Servers            []mediaServer
	Versions           []string
	Custom             string
}

type mediaServer struct {
	ID                 int64
	IPv4, IPv6         string
	Port               int
	PeerTag            []byte
	Username, Password string
	TCP, TURN, STUN    bool
}

type mediaEvent struct {
	State  string
	Signal []byte
	Part   *broadcastPart
}

type mediaEngine interface {
	Protocol() (mediaProtocol, error)
	Start(mediaConfig, func(mediaEvent)) error
	Signal([]byte) error
	Mute(bool) error
	Close()
}

const mediaLease = time.Minute
const pcmBytes = 48000 * 2 / 50

type liveCalls struct {
	dir       string
	open      func(string) (mediaEngine, error)
	current   *liveCall
	pending   map[int32]peerOffer
	cancelled map[string]struct{}
}

type peerOffer struct {
	peer  int64
	video bool
	at    time.Time
}

type liveCall struct {
	group                                *groupSession
	engine                               mediaEngine
	ticket, state                        string
	peer                                 int64
	id                                   int32
	videoOffer, outgoing, started, muted bool
	accepted                             bool
	began, connected, lastControl        time.Time
	signals                              [][]byte
	early                                *tdCall
	mu                                   sync.Mutex
	closed, overflow                     bool
	queue                                []mediaEvent
}

type mediaCommand struct {
	PCM        bool   `json:"pcm"`
	Audio      []byte `json:"audio"`
	Action     string `json:"action"`
	Ticket     string `json:"ticket"`
	Peer       int64  `json:"peer"`
	Channel    bool   `json:"channel"`
	ID         int32  `json:"id"`
	Video      bool   `json:"video"`
	Microphone bool   `json:"microphone"`
	Enabled    *bool  `json:"enabled"`
}

func (c *liveCall) status() response {
	result := response{"ok": true, "ticket": c.ticket, "state": c.state, "muted": c.muted,
		"media_started": c.started && !c.closed}
	if c.group != nil {
		result["listen_only"] = c.group.listenOnly()
		c.group.notifyMute = false
		if creation := c.group.creation; creation != nil {
			if creation.created {
				result["room_created"], result["group_call_id"] = true, c.id
			} else if c.closed && creation.issued && !creation.rejected {
				result["room_unconfirmed"] = true
			}
		}
		if c.group.handUser != 0 && c.state == "connected" {
			result["hand_raised"] = c.group.handRaised
		}
		if c.group.canRequestSpeaker() && c.state == "connected" {
			result["can_request_speaker"] = true
		}
	}
	return result
}

func (s *server) sendLive(query response) {
	data, err := json.Marshal(query)
	if err == nil {
		s.lib.Send(s.client, data)
		clear(data)
	}
}

func (s *server) handleMedia(raw json.RawMessage) response {
	var q mediaCommand
	defer func() { clear(q.Audio) }()
	if json.Unmarshal(raw, &q) != nil || len(q.Ticket) != 32 || strings.Trim(q.Ticket, "0123456789abcdef") != "" {
		return failure("format")
	}
	s.flushMedia()
	c := s.media.current
	if q.Action == "dial" || q.Action == "accept" || q.Action == "join" || q.Action == "create_room" {
		if c != nil && (!c.closed || c.ticket == q.Ticket) {
			return failure("busy")
		}
		return s.beginMedia(q)
	}
	if c == nil || c.ticket != q.Ticket {
		return failure("unavailable")
	}
	c.lastControl = time.Now()
	switch q.Action {
	case "request_speaker":
		if c.closed || c.group == nil || c.state != "connected" || !c.group.canRequestSpeaker() {
			return failure("unsupported")
		}
		c.group.promoting = true
		c.group.generation++
		c.connecting()
		s.requestGroup(c, response{"@type": "getChat", "chat_id": c.peer})
		return c.status()
	case "raise_hand":
		if q.Enabled == nil {
			return failure("format")
		}
		if c.closed || c.group == nil || c.state != "connected" || c.group.handUser == 0 {
			return failure("unsupported")
		}
		return s.raiseHand(c, *q.Enabled)
	case "audio":
		if q.Audio != nil && len(q.Audio) != pcmBytes {
			return failure("format")
		}
		if c.closed || c.state != "connected" {
			return c.status()
		}
		driver, ok := c.engine.(interface{ Audio([]byte) ([]byte, error) })
		if !ok {
			return failure("unsupported")
		}
		input := q.Audio
		if c.group != nil && input != nil && !s.groupCanSend(c) {
			input = nil
		}
		frame, err := driver.Audio(input)
		if err != nil {
			s.releaseMedia("failed", true)
			return c.status()
		}
		reply := c.status()
		if len(frame) != 0 {
			reply["audio"] = frame
		}
		return reply
	case "poll":
	case "end":
		s.releaseMedia("ended", true)
	case "mute":
		// During reconnect a user may mute the microphone but not unmute it.
		if c.closed || !c.started || (c.state != "connected" && (q.Enabled == nil || !*q.Enabled)) {
			return failure("unavailable")
		}
		if q.Enabled == nil {
			return failure("format")
		}
		if c.engine.Mute(*q.Enabled) != nil {
			s.releaseMedia("failed", true)
			return failure("service")
		}
		c.muted = *q.Enabled
	default:
		return failure("unsupported")
	}
	return c.status()
}

func (s *server) beginMedia(q mediaCommand) response {
	if !q.PCM || q.Video || !q.Microphone || q.Peer == 0 || q.Peer <= -(1<<53) || q.Peer >= 1<<53 {
		return failure("denied")
	}
	if _, cancelled := s.media.cancelled[q.Ticket]; cancelled || len(s.media.cancelled) >= 16 {
		return failure("busy")
	}
	create := q.Action == "create_room"
	group := q.Action == "join" || create
	outgoing := q.Action == "dial"
	var videoOffer bool
	if group {
		if q.Peer >= 0 || create && q.ID != 0 || !create && q.ID <= 0 {
			return failure("denied")
		}
	} else if q.Peer < 0 || q.Channel {
		return failure("denied")
	} else if outgoing {
		if q.ID != 0 {
			return failure("format")
		}
	} else {
		offer, ok := s.media.pending[q.ID]
		if !ok || offer.peer != q.Peer || time.Since(offer.at) >= time.Minute {
			return failure("unavailable")
		}
		// TDLib keeps the original invitation type for discardCall. This
		// metadata never enables a video source in the audio engine.
		videoOffer = offer.video
	}
	open := s.media.open
	if open == nil {
		if !ntgPCMSupported {
			return failure("unsupported")
		}
		open = newMediaEngine
	}
	driver, err := open(s.media.dir)
	if err != nil {
		return failure("unsupported")
	}
	if group {
		return s.beginGroup(q, driver)
	}
	protocol, err := driver.Protocol()
	if err != nil || len(protocol.Versions) == 0 || !protocol.Reflector || protocol.MinLayer <= 0 || protocol.MaxLayer < protocol.MinLayer {
		driver.Close()
		return failure("unsupported")
	}
	c := &liveCall{engine: driver, ticket: q.Ticket, id: q.ID, peer: q.Peer, outgoing: outgoing, videoOffer: videoOffer,
		state: "connecting", began: time.Now()}
	c.lastControl = c.began
	s.media.current = c
	query := response{"@extra": "egk-live:" + q.Ticket, "protocol": response{"@type": "callProtocol",
		"udp_p2p": false, "udp_reflector": true, "min_layer": protocol.MinLayer, "max_layer": protocol.MaxLayer,
		"library_versions": protocol.Versions}}
	if outgoing {
		query["@type"], query["user_id"], query["is_video"] = "createCall", q.Peer, false
		c.state = "dialling"
	} else {
		delete(s.media.pending, q.ID)
		query["@type"], query["call_id"] = "acceptCall", q.ID
	}
	s.sendLive(query)
	return c.status()
}

func (c *liveCall) emit(event mediaEvent) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed || len(c.queue) >= 64 || len(event.Signal) > 64<<10 {
		clear(event.Signal)
		c.overflow = true
		return
	}
	c.queue = append(c.queue, event)
}

func (c *liveCall) connecting() {
	if c.state != "connecting" {
		c.began = time.Now()
		c.state = "connecting"
	}
}

func (s *server) flushMedia() {
	c := s.media.current
	if c == nil || c.closed {
		return
	}
	c.mu.Lock()
	events, overflow := c.queue, c.overflow
	c.queue = nil
	c.mu.Unlock()
	if overflow || time.Since(c.lastControl) > mediaLease || (c.state != "connected" && time.Since(c.began) > time.Minute) ||
		c.group != nil && c.group.stream != nil && c.group.stream.stalled() {
		s.releaseMedia("failed", true)
	}
	for _, event := range events {
		if !c.closed {
			switch event.State {
			case "connected":
				if c.group != nil && (!c.started || c.group.stream != nil && !c.group.stream.playing) {
					break
				}
				if c.connected.IsZero() {
					c.connected = time.Now()
				}
				c.state = "connected"
			case "connecting":
				c.connecting()
			case "failed", "ended":
				s.releaseMedia(event.State, true)
			case "broadcast_part":
				s.requestBroadcast(c, event.Part)
			case "":
				if c.group == nil && len(event.Signal) > 0 {
					s.sendLive(response{"@type": "sendCallSignalingData", "call_id": c.id,
						"data": event.Signal, "@extra": "egk-signal:" + c.ticket})
				}
			}
		}
		clear(event.Signal)
	}
}

func (s *server) hangup(c *liveCall) {
	if c.group != nil {
		if c.group.joinSent {
			s.sendLive(response{"@type": "leaveGroupCall", "group_call_id": c.id, "@extra": "egk-group:leave:" + c.ticket})
		}
		return
	}
	seconds := 0
	if !c.connected.IsZero() {
		seconds = int(time.Since(c.connected).Seconds())
	}
	s.sendLive(response{"@type": "discardCall", "call_id": c.id, "is_video": c.videoOffer, "duration": seconds,
		"connection_id": "0", "invite_link": "", "is_disconnected": c.state == "failed"})
}

func (c *liveCall) clearSignals() {
	for _, data := range c.signals {
		clear(data)
	}
	c.signals = nil
}

func (s *server) releaseMedia(state string, discard bool) {
	c := s.media.current
	if c == nil || c.closed {
		return
	}
	c.mu.Lock()
	c.closed = true
	for _, event := range c.queue {
		clear(event.Signal)
	}
	c.queue = nil
	c.mu.Unlock()
	c.clearSignals()
	c.state = state
	if c.early != nil {
		c.early.erase()
		c.early = nil
	}
	c.muted = true
	if discard && c.id == 0 && c.outgoing {
		if s.media.cancelled == nil {
			s.media.cancelled = make(map[string]struct{})
		}
		s.media.cancelled[c.ticket] = struct{}{}
	}
	if discard && c.id > 0 && !s.closed {
		s.hangup(c)
	}
	c.engine.Close()
	c.engine = nil
}

type tdCall struct {
	ID       int32 `json:"id"`
	Peer     int64 `json:"user_id"`
	Outgoing bool  `json:"is_outgoing"`
	Video    bool  `json:"is_video"`
	State    struct {
		Type     string `json:"@type"`
		Received bool   `json:"is_received"`
		Reason   struct {
			Type string `json:"@type"`
		} `json:"reason"`
		Key      []byte `json:"encryption_key"`
		Custom   string `json:"custom_parameters"`
		Protocol struct {
			Versions []string `json:"library_versions"`
		} `json:"protocol"`
		Servers []struct {
			ID   int64  `json:"id,string"`
			IP   string `json:"ip_address"`
			IPv6 string `json:"ipv6_address"`
			Port int    `json:"port"`
			Kind struct {
				Type     string `json:"@type"`
				PeerTag  []byte `json:"peer_tag"`
				TCP      bool   `json:"is_tcp"`
				Username string `json:"username"`
				Password string `json:"password"`
				TURN     bool   `json:"supports_turn"`
				STUN     bool   `json:"supports_stun"`
			} `json:"type"`
		} `json:"servers"`
	} `json:"state"`
}

func (call *tdCall) erase() {
	clear(call.State.Key)
	for _, server := range call.State.Servers {
		clear(server.Kind.PeerTag)
	}
}

func (c *liveCall) start(call *tdCall) error {
	state := &call.State
	if len(state.Key) != 256 || len(state.Protocol.Versions) == 0 || len(state.Servers) > 128 {
		return errors.New("invalid call configuration")
	}
	cfg := mediaConfig{Peer: c.peer, Outgoing: c.outgoing,
		Key: state.Key, Versions: state.Protocol.Versions, Custom: state.Custom}
	for _, server := range state.Servers {
		t := server.Kind
		if server.Port <= 0 || server.Port > 65535 || (server.IP == "" && server.IPv6 == "") ||
			(server.IP != "" && net.ParseIP(server.IP).To4() == nil) || (server.IPv6 != "" && net.ParseIP(server.IPv6) == nil) {
			continue
		}
		if !(t.Type == "callServerTypeTelegramReflector" && len(t.PeerTag) == 16 || t.Type == "callServerTypeWebrtc" && t.TURN) {
			continue
		}
		cfg.Servers = append(cfg.Servers, mediaServer{ID: server.ID, IPv4: server.IP, IPv6: server.IPv6, Port: server.Port,
			PeerTag: t.PeerTag, TCP: t.TCP, Username: t.Username, Password: t.Password, TURN: t.TURN, STUN: t.STUN})
	}
	if len(cfg.Servers) == 0 {
		return errors.New("no relay")
	}
	if err := c.engine.Start(cfg, c.emit); err != nil {
		return err
	}
	c.started = true
	c.connecting()
	for _, data := range c.signals {
		err := c.engine.Signal(data)
		clear(data)
		if err != nil {
			return err
		}
	}
	c.signals = nil
	return nil
}
