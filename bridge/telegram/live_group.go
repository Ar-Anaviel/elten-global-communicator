package main

import (
	"encoding/json"
	"strconv"
	"time"
)

// Only chat-bound voice rooms use this transport. Encrypted conferences
// use joinGroupCall and a different media key lifecycle.
type groupEngine interface {
	PrepareGroup(int64, func(mediaEvent)) (string, error)
	ConnectGroup(string) error
}

type groupSession struct {
	channel                        bool
	creation                       *roomCreation
	stream                         *broadcastSession
	pending                        string
	source                         int32
	self                           int64
	canSpeak, promoting, rejoining bool
	generation                     uint64
	handUser                       int64
	handRaised, handTarget         bool
	handPreview                    bool
	handAt                         time.Time
	handSequence                   uint64
	unmuteUser                     int64
	unmuteAt                       time.Time
	joinSent, blocked, notifyMute  bool
}

func (g *groupSession) tag(ticket string) string {
	if g.generation != 0 {
		ticket += ":" + strconv.FormatUint(g.generation, 10)
	}
	return "egk-group:" + g.pending + ":" + ticket
}

func (g *groupSession) canRequestSpeaker() bool {
	return g.stream != nil && g.canSpeak && g.self > 0 && g.pending == "" && !g.promoting && !g.rejoining
}

func (g *groupSession) listenOnly() bool {
	return g.stream != nil || g.blocked || g.notifyMute
}

func (g *groupSession) handTag(ticket string) string {
	return "egk-group:hand:" + ticket + ":" + strconv.FormatUint(g.handSequence, 10)
}

func (s *server) raiseHand(c *liveCall, raised bool) response {
	g := c.group
	if !g.handAt.IsZero() && time.Since(g.handAt) < 8*time.Second {
		return failure("busy")
	}
	if g.handRaised != raised {
		g.handSequence++
		g.handAt = time.Now()
		g.handTarget, g.handPreview = raised, false
		s.sendLive(response{"@type": "toggleGroupCallParticipantIsHandRaised", "group_call_id": c.id,
			"participant_id": response{"@type": "messageSenderUser", "user_id": g.handUser},
			"is_hand_raised": raised, "@extra": g.handTag(c.ticket)})
	}
	return c.status()
}

func (g *groupSession) cancelUnmute() {
	if g.pending == "toggleGroupCallParticipantIsMuted" {
		// A delayed acknowledgement must not unlock a later moderator grant.
		g.generation++
		g.pending = ""
		g.unmuteUser, g.unmuteAt = 0, time.Time{}
	}
}

func (g *groupSession) setBlocked(blocked bool) {
	g.blocked = blocked
	if blocked {
		g.cancelUnmute()
	}
	// A mute and permission change may arrive in the same TDLib drain.
	// The local capture must still stop and require deliberate reactivation.
	g.notifyMute = g.notifyMute || blocked
}

// The Ruby audio graph only sends PCM after a deliberate local unmute.
// Wait for Telegram to acknowledge it before forwarding any microphone data.
func (s *server) groupCanSend(c *liveCall) bool {
	g := c.group
	if !g.unmuteAt.IsZero() && time.Since(g.unmuteAt) > 8*time.Second {
		g.setBlocked(true)
	}
	if g.listenOnly() || g.pending != "" {
		return false
	}
	if g.unmuteUser == 0 {
		return true
	}
	g.unmuteAt = time.Now()
	s.requestGroup(c, response{"@type": "toggleGroupCallParticipantIsMuted", "group_call_id": c.id,
		"participant_id": response{"@type": "messageSenderUser", "user_id": g.unmuteUser}, "is_muted": false})
	return false
}

type tdVideoChat struct {
	Type         string `json:"@type"`
	ID           *int32 `json:"group_call_id"`
	Participants *bool  `json:"has_participants"`
	Default      *struct {
		Type string `json:"@type"`
		User int64  `json:"user_id"`
	} `json:"default_participant_id"`
}

func (v tdVideoChat) matches(id int32) bool {
	return v.Type == "videoChat" && v.ID != nil && *v.ID == id &&
		(v.Default == nil || v.Default.Type == "messageSenderUser")
}

type tdRoomChat struct {
	ID    int64           `json:"id"`
	Video tdVideoChat     `json:"video_chat"`
	Block json.RawMessage `json:"block_list"`
	Type  struct {
		Type    string `json:"@type"`
		Channel *bool  `json:"is_channel"`
		Basic   int64  `json:"basic_group_id"`
		Super   int64  `json:"supergroup_id"`
	} `json:"type"`
}

func (chat tdRoomChat) matches(c *liveCall) bool {
	channel := chat.Type.Channel != nil && *chat.Type.Channel
	return chat.ID == c.peer && chat.Video.matches(c.id) && channel == c.group.channel &&
		(chat.Type.Type == "chatTypeSupergroup" || !channel && chat.Type.Type == "chatTypeBasicGroup")
}

type tdGroupCall struct {
	Type       string `json:"@type"`
	ID         int32  `json:"id"`
	Active     bool   `json:"is_active"`
	Chat       bool   `json:"is_video_chat"`
	LiveStory  bool   `json:"is_live_story"`
	RTMP       bool   `json:"is_rtmp_stream"`
	Joined     bool   `json:"is_joined"`
	NeedRejoin bool   `json:"need_rejoin"`
	Scheduled  int32  `json:"scheduled_start_date"`
	MuteNew    bool   `json:"mute_new_participants"`
	Manage     bool   `json:"can_be_managed"`
}

func (g tdGroupCall) ordinary() bool {
	return g.Type == "groupCall" && g.Active && g.Chat && !g.LiveStory && !g.RTMP &&
		!g.NeedRejoin && g.Scheduled == 0
}

func (s *server) beginGroup(q mediaCommand, driver mediaEngine) response {
	if _, ok := driver.(groupEngine); !ok {
		driver.Close()
		return failure("unsupported")
	}
	now := time.Now()
	group := &groupSession{channel: q.Channel, blocked: q.Channel}
	if q.Action == "create_room" {
		group.creation = &roomCreation{}
	}
	c := &liveCall{engine: driver, ticket: q.Ticket, id: q.ID, peer: q.Peer, group: group,
		state: "connecting", began: now, lastControl: now}
	s.media.current = c
	s.requestGroup(c, response{"@type": "getChat", "chat_id": c.peer})
	return c.status()
}

func (s *server) requestGroup(c *liveCall, query response) {
	c.group.pending = query["@type"].(string)
	query["@extra"] = c.group.tag(c.ticket)
	s.sendLive(query)
}

// Switch from segmented playback to a fresh RTC negotiation only after an
// explicit request and a second check of the room and speaker permissions.
// A new event queue prevents late stream callbacks from activating capture.
func (s *server) replaceListener(c *liveCall) *liveCall {
	open := s.media.open
	if open == nil {
		open = newMediaEngine
	}
	driver, err := open(s.media.dir)
	if err != nil {
		return nil
	}
	if _, ok := driver.(groupEngine); !ok {
		driver.Close()
		return nil
	}
	g := c.group
	s.releaseMedia("ended", false)
	next := &liveCall{engine: driver, ticket: c.ticket, peer: c.peer, id: c.id, state: "connecting",
		began: time.Now(), lastControl: c.lastControl,
		group: &groupSession{channel: g.channel, creation: g.creation, source: g.source, self: g.self, generation: g.generation,
			rejoining: true, joinSent: true, blocked: true, handSequence: g.handSequence}}
	s.media.current = next
	return next
}

func (s *server) advanceGroup(c *liveCall, event json.RawMessage, kind string) {
	g := c.group
	if g.creation != nil && !g.creation.created {
		s.advanceCreation(c, event, kind)
		return
	}
	switch g.pending {
	case "getChat":
		var chat tdRoomChat
		if kind != "chat" || json.Unmarshal(event, &chat) != nil || !chat.matches(c) ||
			g.creation != nil && !g.creation.sameTarget(chat) {
			s.releaseMedia("failed", g.promoting)
			return
		}
		s.requestGroup(c, response{"@type": "getGroupCall", "group_call_id": c.id})
	case "getGroupCall":
		var info tdGroupCall
		if json.Unmarshal(event, &info) != nil || info.ID != c.id || !info.ordinary() || info.Joined != g.promoting {
			s.releaseMedia("failed", g.promoting)
			return
		}
		if g.promoting {
			var next *liveCall
			if g.canSpeak && !g.blocked {
				next = s.replaceListener(c)
			}
			if next == nil {
				g.pending, g.promoting, c.state = "", false, "connected"
				return
			}
			c, g = next, next.group
		}
		payload, err := c.engine.(groupEngine).PrepareGroup(c.peer, c.emit)
		var offer struct {
			Source int32 `json:"ssrc"`
		}
		if err != nil || len(payload) > 64<<10 || json.Unmarshal([]byte(payload), &offer) != nil ||
			offer.Source == 0 || offer.Source == g.source {
			s.releaseMedia("failed", g.rejoining)
			return
		}
		g.source = offer.Source
		// Channels always join as a listener, including their administrators.
		g.setBlocked(g.rejoining || g.channel || info.MuteNew && !info.Manage)
		g.joinSent = true
		s.requestGroup(c, response{"@type": "joinVideoChat", "group_call_id": c.id, "participant_id": nil,
			"invite_hash": "", "join_parameters": response{"@type": "groupCallJoinParameters",
				"audio_source_id": g.source, "payload": payload, "is_muted": g.blocked, "is_my_video_enabled": false}})
	case "joinVideoChat":
		g.pending = ""
		var answer struct {
			Text string `json:"text"`
		}
		if kind != "text" || json.Unmarshal(event, &answer) != nil ||
			c.engine.(groupEngine).ConnectGroup(answer.Text) != nil {
			s.releaseMedia("failed", g.rejoining || kind != "error")
			return
		}
		if isBroadcast(answer.Text) {
			g.stream = &broadcastSession{lastData: time.Now(), generation: g.generation, pending: make(map[string]broadcastPart)}
		}
		c.started = true
	case "toggleGroupCallParticipantIsMuted":
		g.pending = ""
		g.unmuteAt = time.Time{}
		if kind != "ok" {
			g.setBlocked(true)
		}
		g.unmuteUser = 0
	}
}

func (s *server) groupUpdate(c *liveCall, event json.RawMessage, kind string) {
	g := c.group
	switch kind {
	case "updateChatVideoChat":
		var update struct {
			Chat  int64       `json:"chat_id"`
			Video tdVideoChat `json:"video_chat"`
		}
		if json.Unmarshal(event, &update) == nil && update.Chat == c.peer {
			if r := g.creation; r != nil && !r.created {
				if !r.observe(update.Video) {
					s.releaseMedia("failed", false)
				}
			} else if !update.Video.matches(c.id) {
				s.releaseMedia("ended", true)
			}
		}
	case "updateGroupCall":
		var update struct {
			Call tdGroupCall `json:"group_call"`
		}
		if json.Unmarshal(event, &update) != nil || update.Call.ID != c.id {
			return
		}
		switch info := update.Call; {
		case info.NeedRejoin:
			s.releaseMedia("failed", true)
		case !info.ordinary() || c.started && !info.Joined:
			s.releaseMedia("ended", info.Joined)
		}
	case "updateGroupCallParticipant":
		var update struct {
			ID          int32 `json:"group_call_id"`
			Participant struct {
				Self      bool    `json:"is_current_user"`
				Source    int32   `json:"audio_source_id"`
				Muted     *bool   `json:"is_muted_for_all_users"`
				Order     *string `json:"order"`
				CanUnmute bool    `json:"can_unmute_self"`
				Hand      bool    `json:"is_hand_raised"`
				Sender    struct {
					Type string `json:"@type"`
					User int64  `json:"user_id"`
				} `json:"participant_id"`
			} `json:"participant"`
		}
		if !g.joinSent || json.Unmarshal(event, &update) != nil || update.ID != c.id || !update.Participant.Self {
			return
		}
		p := update.Participant
		if p.Source != g.source {
			return
		}
		if p.Order != nil && *p.Order == "" {
			// TDLib uses an empty order to remove the participant.
			g.handUser, g.handAt, g.unmuteUser, g.canSpeak = 0, time.Time{}, 0, false
			g.setBlocked(true)
			return
		}
		identified := p.Sender.Type == "messageSenderUser" && p.Sender.User > 0 && p.Sender.User < 1<<53
		if identified && g.self == 0 {
			g.self = p.Sender.User
		}
		if g.self != 0 && (!identified || g.self != p.Sender.User) {
			s.releaseMedia("failed", true)
			return
		}
		g.canSpeak = identified && p.Muted != nil && (!*p.Muted || p.CanUnmute)
		if identified && p.Muted != nil && *p.Muted && !p.CanUnmute {
			// A new moderator grant may permit a fresh RTC negotiation.
			if g.stream != nil {
				g.rejoining = false
			}
			// TDLib previews a local edit before the server replies. A
			// correction can precede even a successful request completion.
			switch {
			case g.handUser != p.Sender.User || g.handAt.IsZero():
				g.handUser, g.handRaised = p.Sender.User, p.Hand
				g.handAt = time.Time{}
			case p.Hand == g.handTarget:
				g.handPreview = true
			case g.handPreview:
				g.handAt = time.Time{}
			}
		} else {
			g.handUser, g.handAt = 0, time.Time{}
		}
		if p.Muted != nil && *p.Muted && p.CanUnmute && identified {
			if g.unmuteUser == 0 {
				// TDLib restored the mute after an optimistic unmute, or
				// the moderator has just granted permission to speak.
				g.cancelUnmute()
				g.notifyMute = true
			}
			g.unmuteUser = p.Sender.User
			g.setBlocked(false)
		} else {
			g.unmuteUser = 0
			g.setBlocked(p.Muted == nil || *p.Muted || g.channel && !identified)
		}
	}
}
