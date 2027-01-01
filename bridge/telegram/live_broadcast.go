package main

import (
	"bytes"
	"encoding/json"
	"strconv"
	"time"
)

// An ordinary voice chat can put listeners on Telegram's segmented audio
// transport. It is not RTMP. NTgCalls schedules the live, one-second audio
// segments, and TDLib fetches them inside the existing authenticated session.
func isBroadcast(payload string) bool {
	if len(payload) == 0 || len(payload) > 256<<10 {
		return false
	}
	var fields map[string]json.RawMessage
	return json.Unmarshal([]byte(payload), &fields) == nil && string(fields["stream"]) == "true" &&
		fields["transport"] == nil && fields["rtmp"] == nil
}

const broadcastBytes = 128 << 10

type broadcastPart struct {
	segment, timestamp int64
}

type broadcastReceiver interface {
	BroadcastAudio(broadcastPart, []byte) error
}

type broadcastSession struct {
	playing    bool
	lastData   time.Time
	generation uint64
	sequence   uint64
	pending    map[string]broadcastPart
}

func (b *broadcastSession) stalled() bool {
	// A native connection event alone is not proof of working playback.
	return time.Since(b.lastData) > 12*time.Second
}

func (s *server) requestBroadcast(c *liveCall, part *broadcastPart) {
	if c.group == nil || c.group.stream == nil || part == nil {
		return
	}
	b := c.group.stream
	// The native two-second buffer normally has three requests in flight.
	// Never let an invalid callback request arbitrary history or video.
	now := time.Now().UnixMilli()
	if len(b.pending) >= 6 || part.timestamp < now-30000 || part.timestamp > now+5000 ||
		part.timestamp%1000 != 0 || part.segment <= 0 {
		s.releaseMedia("failed", true)
		return
	}
	b.sequence++
	// The same ticket survives a deliberate listener-to-speaker change.
	// A second stream answer must not consume delayed parts of the old one.
	tag := "egk-group:stream:" + c.ticket + ":" + strconv.FormatUint(b.generation, 10) +
		":" + strconv.FormatUint(b.sequence, 10)
	b.pending[tag] = *part
	s.sendLive(response{"@type": "getGroupCallStreamSegment", "group_call_id": c.id,
		"channel_id": 0, "time_offset": part.timestamp, "scale": 0, "video_quality": nil, "@extra": tag})
}

func (s *server) consumeBroadcast(c *liveCall, tag string, event json.RawMessage, kind string) {
	b := c.group.stream
	part, ok := b.pending[tag]
	if !ok {
		return
	}
	delete(b.pending, tag)
	var result struct {
		Data    []byte `json:"data"`
		Message string `json:"message"`
	}
	defer func() { clear(result.Data) }()
	if len(event) > 2*broadcastBytes || json.Unmarshal(event, &result) != nil {
		s.releaseMedia("failed", true)
		return
	}
	switch kind {
	case "data":
		if len(result.Data) > broadcastBytes || len(result.Data) > 0 &&
			(len(result.Data) < 27 || !bytes.HasPrefix(result.Data, []byte("OggS\x00"))) {
			s.releaseMedia("failed", true)
			return
		}
	case "error":
		// NTgCalls retries a not-yet-produced segment. Never retry a rate
		// limit, authorization failure, or a request for the wrong room.
		if result.Message != "TIME_TOO_BIG" || len(result.Data) != 0 {
			s.releaseMedia("failed", true)
			return
		}
	default:
		s.releaseMedia("failed", true)
		return
	}
	receiver, ok := c.engine.(broadcastReceiver)
	if !ok || receiver.BroadcastAudio(part, result.Data) != nil {
		s.releaseMedia("failed", true)
		return
	}
	if len(result.Data) > 0 {
		b.lastData = time.Now()
		if !b.playing {
			b.playing = true
			c.connected = b.lastData
			c.state = "connected"
		}
	}
}
