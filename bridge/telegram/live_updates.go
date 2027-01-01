package main

import (
	"encoding/json"
	"strings"
	"time"
)

func (s *server) consumeMedia(event json.RawMessage, kind string, extra json.RawMessage) response {
	consumed := response{"@client_id": s.client, "@type": "egkCallUpdate"}
	c := s.media.current
	var tag string
	if len(extra) > 0 && json.Unmarshal(extra, &tag) == nil {
		switch {
		case strings.HasPrefix(tag, "egk-group:"):
			if c != nil && c.group != nil && !c.closed {
				g := c.group
				switch {
				case tag == g.tag(c.ticket):
					s.advanceGroup(c, event, kind)
				case g.stream != nil && strings.HasPrefix(tag, "egk-group:stream:"):
					s.consumeBroadcast(c, tag, event, kind)
				case !g.handAt.IsZero() && tag == g.handTag(c.ticket):
					g.handAt = time.Time{}
					if kind == "ok" && g.handUser != 0 {
						g.handRaised = g.handTarget
					}
				}
			}
			return consumed
		case strings.HasPrefix(tag, "egk-live:"):
			var result struct {
				ID int32 `json:"id"`
			}
			ticket := strings.TrimPrefix(tag, "egk-live:")
			identified := kind == "callId" && json.Unmarshal(event, &result) == nil && result.ID > 0
			if _, cancelled := s.media.cancelled[ticket]; cancelled {
				delete(s.media.cancelled, ticket)
				if identified {
					s.hangup(&liveCall{id: result.ID})
				}
			} else if c != nil && c.group == nil && !c.closed && c.ticket == ticket {
				if (c.outgoing && identified && c.id == 0) || (!c.outgoing && kind == "ok") {
					if c.outgoing {
						c.id = result.ID
					}
					c.accepted = true
					if early := c.early; early != nil {
						c.early = nil
						if early.ID == c.id {
							s.advanceMedia(early)
						} else {
							c.clearSignals()
						}
						early.erase()
					}
				} else if !c.accepted {
					s.releaseMedia("failed", false)
				}
			}
			return consumed
		case strings.HasPrefix(tag, "egk-signal:"):
			if c != nil && c.group == nil && tag == "egk-signal:"+c.ticket && kind == "error" {
				s.releaseMedia("failed", true)
			}
			return consumed
		}
	}
	if kind == "updateBasicGroup" || kind == "updateSupergroup" {
		if c != nil && !c.closed && !c.started && c.group != nil && c.group.creation != nil &&
			c.group.creation.lostRights(event, kind, c.group.channel) {
			s.releaseMedia("failed", c.group.joinSent)
		}
		return nil
	}
	if kind == "updateGroupCall" || kind == "updateGroupCallParticipant" || kind == "updateChatVideoChat" {
		if c != nil && c.group != nil && !c.closed {
			s.groupUpdate(c, event, kind)
		}
		if kind == "updateChatVideoChat" {
			return nil
		}
		return consumed
	}
	if kind == "updateNewCallSignalingData" {
		var data struct {
			ID    int32  `json:"call_id"`
			Bytes []byte `json:"data"`
		}
		if json.Unmarshal(event, &data) == nil && c != nil && c.group == nil && !c.closed && data.ID > 0 &&
			(data.ID == c.id || (c.id == 0 && c.early != nil && c.early.ID == data.ID)) {
			if len(data.Bytes) == 0 || len(data.Bytes) > 64<<10 || len(c.signals) >= 64 {
				s.releaseMedia("failed", true)
			} else if !c.started {
				c.signals = append(c.signals, data.Bytes)
				return consumed
			} else if c.engine.Signal(data.Bytes) != nil {
				s.releaseMedia("failed", true)
			}
		}
		clear(data.Bytes)
		return consumed
	}
	if kind == "call" {
		// No caller of the general TDLib pipe needs raw call objects.
		return consumed
	}
	if kind != "updateCall" {
		return nil
	}
	var update struct {
		Call tdCall `json:"call"`
	}
	call := &update.Call
	if json.Unmarshal(event, &update) != nil || call.ID <= 0 || call.Peer <= 0 {
		call.erase()
		return consumed
	}
	if c != nil && !c.closed && c.peer == call.Peer && c.outgoing == call.Outgoing {
		if c.id == call.ID && !c.accepted && call.State.Type == "callStateReady" {
			if c.early != nil {
				c.early.erase()
			}
			c.early = call
			return consumed
		}
		if c.id == call.ID {
			s.advanceMedia(call)
			call.erase()
			return consumed
		}
		if c.outgoing && c.id == 0 {
			if c.early != nil && c.early.ID != call.ID {
				c.clearSignals()
			}
			if c.early != nil {
				c.early.erase()
			}
			c.early = call
			return consumed
		}
	}
	defer call.erase()
	if call.Outgoing {
		return consumed
	}
	if call.State.Type == "callStatePending" {
		if s.media.pending == nil {
			s.media.pending = make(map[int32]peerOffer)
		}
		for id, offer := range s.media.pending {
			if time.Since(offer.at) >= time.Minute {
				delete(s.media.pending, id)
			}
		}
		if _, ok := s.media.pending[call.ID]; !ok && len(s.media.pending) < 16 {
			s.media.pending[call.ID] = peerOffer{peer: call.Peer, video: call.Video, at: time.Now()}
		}
	} else {
		delete(s.media.pending, call.ID)
	}
	// Only the invitation and its outcome belong on the UI pipe.
	return response{"@client_id": s.client, "@type": "updateCall", "call": response{
		"@type": "call", "id": call.ID, "user_id": call.Peer, "is_outgoing": false, "is_video": call.Video,
		"state": response{"@type": call.State.Type, "reason": response{"@type": call.State.Reason.Type}}}}
}

func (s *server) advanceMedia(call *tdCall) {
	c := s.media.current
	switch call.State.Type {
	case "callStatePending":
		if c.outgoing && c.state == "dialling" && call.State.Received {
			c.state = "ringing"
		}
	case "callStateExchangingKeys":
		if !c.started {
			c.connecting()
		}
	case "callStateReady":
		if !c.started && (!c.accepted || call.Video != c.videoOffer || c.start(call) != nil) {
			s.releaseMedia("failed", true)
		}
	case "callStateDiscarded":
		state := "ended"
		switch call.State.Reason.Type {
		case "callDiscardReasonMissed":
			state = "missed"
		case "callDiscardReasonDeclined":
			state = "declined"
		case "callDiscardReasonDisconnected":
			state = "failed"
		}
		s.releaseMedia(state, false)
	case "callStateHangingUp":
		s.releaseMedia("ended", false)
	case "callStateError":
		s.releaseMedia("failed", false)
	}
}
