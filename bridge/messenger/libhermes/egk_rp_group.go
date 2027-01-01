// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"encoding/json"
	"errors"
	"maps"
	"strings"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

var ErrGroupChanged = errors.New("call participants changed")
var ErrGroupUnavailable = errors.New("cannot verify the entire call group")

type rpGroup struct {
	chat    string
	members map[string]string
	thread  string
	called  map[string]int64
	// Signalling loop only. Media callbacks use rpGroupAudio under rpMedia.mu.
	sessions     map[string]*rpKeys
	destinations []string
	tracks       map[string]string
	subscribed   map[string]string
	active       map[string]bool
	frozen       bool
	stateVersion int64
	retired      map[string]bool
	slots        map[string]int
	change       *rpGroupChange
}

func newRPGroup(chat string, members map[string]string) *rpGroup {
	return &rpGroup{chat: chat, members: members, sessions: make(map[string]*rpKeys), active: make(map[string]bool), tracks: make(map[string]string)}
}

func (c *Core) groupMembers(owner, chat string) map[string]string {
	if c.Ended() || c.Owner() != owner || !callNumericID(owner) || !callNumericID(chat) || chat == owner {
		return nil
	}
	t := c.store.GetThread(chat)
	if t == nil || !t.Visible() || t.IsRequest() || t.Type != table.ENCRYPTED_OVER_WA_GROUP {
		return nil
	}
	people := map[string]string{}
	self := false
	for _, p := range c.store.Participants(chat) {
		if p.UserID == owner {
			self = true
			continue
		}
		if !callNumericID(p.UserID) || p.UserID == chat {
			return nil
		}
		name := personLabel(p.Name)
		if strings.ContainsAny(name, "@\r\n") || len(name) > 320 || strings.Trim(name, "0123456789-+ ()/.") == "" {
			name = ""
		}
		people[p.UserID] = name
	}
	if !self || len(people) == 0 {
		return nil
	}
	return people
}

func (c *Core) voiceTarget(owner, chat, invite, action string) bool {
	if action == "dial_group" {
		return len(invite) == 64 && c.outgoingGroup(owner, c.store.GetThread(chat)).dialID(owner) == invite
	}
	if action == "accept" && invite != "" && c.groupMembers(owner, chat) != nil {
		return true
	}
	return (action == "dial" || action == "accept" || action == "decline") && c.privateVoicePeer(owner, chat) == nil
}

// RingRequest fields follow fbapi-unofficial src/rtc/proto.js, revision
// a95fe05b201a4f33cc7a7a35efb34381fb76b947. Never infer a group from size.
func (s rpSignal) groupThread(owner string) string {
	if s.op != 8 || s.head.number(1) != 4 || s.head.text(17) != owner || s.head.text(2) == "" ||
		s.head.text(3) == "" || len(s.head.binary(5)) == 0 || s.body.number(4) != 0 || s.body.number(15) != 1 ||
		s.body.fields(16).number(1) != 2 || s.body.fields(16)[2] != false || s.body.text(25) != "" {
		return ""
	}
	thread := s.body.fields(24)
	id := thread.text(1)
	if thread.text(2) != "" {
		return ""
	}
	messages, _ := s.body[8].([]any)
	for _, item := range messages {
		message, _ := item.(rpFields)
		payload := message.fields(3).fields(1)
		if payload.text(1) != "joining_context" {
			continue
		}
		var info struct {
			Group json.Number     `json:"group_thread_id"`
			Peer  json.RawMessage `json:"peer_id"`
		}
		raw := payload.binary(2)
		if len(raw) > 8192 || json.Unmarshal(raw, &info) != nil || (len(info.Peer) > 0 && string(info.Peer) != "null") ||
			info.Group == "" || (id != "" && id != info.Group.String()) {
			return ""
		}
		id = info.Group.String()
	}
	if !callNumericID(id) || id == owner {
		return ""
	}
	return id
}

// A ring can use the web thread key while the encrypted event refers to
// the chat ID. Only accept an unambiguous mapping from this login's store.
func (c *Core) groupChat(owner string, ring *rpSignal) string {
	if ring == nil {
		return ""
	}
	id := ring.groupThread(owner)
	if id == "" {
		return ""
	}
	alias := c.store.Get(kvThreadMap + id)
	if alias == "" {
		alias = c.store.Get(kvWebMap + id)
	}
	if alias == "" || alias == id {
		return id
	}
	if !callNumericID(alias) || c.store.GetThread(id) != nil || c.callThreadPath(alias) != "/messages/e2ee/t/"+id+"/" {
		return ""
	}
	return alias
}

func (c *Core) ringGroup(owner, chat string, s *rpSignal) *rpGroup {
	if s == nil || chat == "" || c.groupChat(owner, s) != chat {
		return nil
	}
	members := c.groupMembers(owner, chat)
	if _, ok := members[s.body.text(1)]; !ok {
		return nil
	}
	users, ok := s.body[2].([]any)
	if !ok || len(users) > len(members)+1 {
		return nil
	}
	for _, v := range users {
		b, ok := v.([]byte)
		if !ok {
			return nil
		}
		if _, known := members[string(b)]; !known && string(b) != owner {
			return nil
		}
	}
	return newRPGroup(chat, members)
}

func (g *rpGroup) sameMembers(current map[string]string) bool {
	return maps.EqualFunc(g.members, current, func(string, string) bool { return true })
}

func (g *rpGroup) close() {
	g.change.clear()
	for _, k := range g.sessions {
		k.erase()
	}
	*g = rpGroup{}
}
