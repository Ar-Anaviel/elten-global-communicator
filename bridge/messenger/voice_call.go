package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"regexp"
	"strconv"

	"egc.local/messenger/libhermes"
)

const voiceFrameBytes = 1920 // 20 ms of signed 16-bit mono at 48 kHz

var validVoiceTicket = regexp.MustCompile(`^[a-f0-9]{32}$`)

type voicePCM []byte

// A missing field is mute. An empty, null, oversized or malformed field must
// never mean mute, nor leave an incomplete frame queued for the next turn.
func (pcm *voicePCM) UnmarshalJSON(raw []byte) error {
	if len(raw) != base64.StdEncoding.EncodedLen(voiceFrameBytes)+2 || raw[0] != '"' || raw[len(raw)-1] != '"' {
		return errors.New("invalid PCM size")
	}
	buf := make([]byte, voiceFrameBytes)
	n, err := base64.StdEncoding.Strict().Decode(buf, raw[1:len(raw)-1])
	if err != nil || n != len(buf) {
		clear(buf)
		return errors.New("invalid PCM encoding")
	}
	*pcm = buf
	return nil
}

type voiceCommand struct {
	Account, Ticket, Action, Chat, ID string
	Audio                             voicePCM
	Muted                             []*int
}

func (q *voiceCommand) startsCall() bool {
	switch q.Action {
	case "dial", "dial_group", "accept":
		return true
	}
	return false
}

func voiceID(s string) bool {
	id, err := strconv.ParseInt(s, 10, 64)
	return err == nil && id > 0 && strconv.FormatInt(id, 10) == s
}

// parse has already rejected repeated keys. Enforce the exact key set even
// for null or empty optional fields so an invalid accept cannot become a dial.
func parseVoiceCall(line []byte, seen map[string]bool) *voiceCommand {
	if len(line) > 4096 || !seen["account"] || !seen["action"] || !seen["ticket"] {
		return nil
	}
	var q voiceCommand
	if json.Unmarshal(line, &q) == nil && voiceID(q.Account) && validVoiceTicket.MatchString(q.Ticket) {
		switch q.Action {
		case "dial", "dial_group", "accept", "decline":
			if seen["chat"] && voiceID(q.Chat) && q.Chat != q.Account {
				privateDial := q.Action == "dial"
				if privateDial && len(seen) == 5 {
					return &q
				}
				if !privateDial && len(seen) == 6 && seen["id"] && validToken.MatchString(q.ID) {
					return &q
				}
			}
		case "poll", "end":
			if len(seen) == 4 {
				return &q
			}
		case "audio":
			fields := 4
			if seen["audio"] && len(q.Audio) == voiceFrameBytes {
				fields++
			}
			if seen["muted"] && len(q.Muted) > 0 && len(q.Muted) <= 7 {
				var used [7]bool
				for _, n := range q.Muted {
					if n == nil || *n < 0 || *n >= len(used) || used[*n] {
						clear(q.Audio)
						return nil
					}
					used[*n] = true
				}
				fields++
			}
			if len(seen) == fields {
				return &q
			}
		}
	}
	clear(q.Audio)
	return nil
}

// The voice session owns the login binding, call ticket and lease. Do not
// block PCM or hangup on the inbox's periodic database checkpoint or on a
// WaitToSend round trip, and never retry a dial, acceptance or old frame.
func (p *personalInbox) HandleVoice(q *voiceCommand) response {
	if !libhermes.VoiceSupported() {
		return failure("unsupported")
	}
	if p.engine == nil {
		return failure("offline")
	}
	var muted []int
	for _, index := range q.Muted {
		muted = append(muted, *index)
	}
	result := q.stagedReply(p.voice.Request(p.engine, q.Account, q.Ticket, q.Action, q.Chat, q.ID, q.Audio, muted...))
	if result["state"] == "connected" {
		if names, slots := p.voice.GroupNames(q.Ticket); names != nil {
			result["participants"] = names
			result["participant_slots"] = slots
			result["individual_mute"] = true
		}
	}
	return result
}

func (q *voiceCommand) stagedReply(state string, duration int, audio []byte, stage string, err error) response {
	result := q.reply(state, duration, audio, err)
	if result["ok"] == true && q.Action != "decline" {
		switch stage {
		case "invitation", "offer", "join", "join_sent", "joined", "connected":
			result["stage"] = stage
		}
	}
	return result
}

func (q *voiceCommand) reply(state string, duration int, audio []byte, err error) response {
	if err != nil {
		clear(audio)
		switch {
		case errors.Is(err, libhermes.ErrGroupUnavailable):
			return response{"ok": true, "ticket": q.Ticket, "state": "failed", "reason": "group_unavailable"}
		case errors.Is(err, libhermes.ErrGroupChanged):
			return response{"ok": true, "ticket": q.Ticket, "state": "failed", "reason": "group_changed"}
		case errors.Is(err, libhermes.ErrEncryption):
			return failure("encryption")
		case errors.Is(err, libhermes.ErrAccount):
			return failure("unavailable")
		case errors.Is(err, libhermes.ErrPending):
			return failure("busy")
		default:
			return failure("service")
		}
	}
	switch state {
	case "dialling", "ringing", "connecting", "connected", "ended", "missed", "declined", "failed":
	default:
		clear(audio)
		return failure("service")
	}
	if (q.Action == "decline" && state != "declined") || (q.Action == "end" && state != "ended") {
		clear(audio)
		return failure("service")
	}
	result := response{"ok": true, "ticket": q.Ticket, "state": state}
	if len(audio) > 0 {
		if q.Action != "audio" || state != "connected" || len(audio) != voiceFrameBytes {
			clear(audio)
			return failure("service")
		}
		result["audio"] = audio
	}
	if state == "ended" && duration > 0 && duration <= 86400 {
		result["duration"] = duration
	}
	return result
}
