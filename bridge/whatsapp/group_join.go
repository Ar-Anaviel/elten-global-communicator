package main

import (
	"context"
	"time"

	"github.com/purpshell/meowcaller/signaling"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
)

type voiceRoomEngine interface {
	prepareRoom(*signaling.GroupCallUpdate) voiceLink
}

// Only an opaque selection handle leaves the bridge. Neither a link nor
// an old incoming-call ID can be used to select a running group call.
type voiceRoom struct {
	token, account, name string
	device               types.JID
	revision             uint64
	stamp                time.Time
	update               *signaling.GroupCallUpdate
	ended                bool
}

// Keep only enough metadata to reject a replay. The full roster may
// still be in use by a join in progress, so never mutate it in place.
func (r *voiceRoom) revoke(ended bool) {
	r.token = ""
	r.ended = r.ended || ended
	u := *r.update
	u.Participants = nil
	r.update = &u
}

func roomIdentity(node *waBinary.Node, u *signaling.GroupCallUpdate) bool {
	identity := waBinary.Attrs{"call-id": u.CallID, "call-creator": u.CallCreator,
		"group-jid": u.GroupJID, "media": "audio", "joinable": "1"}
	for key, expected := range identity {
		if value, ok := node.Attrs[key]; ok && value != expected {
			return false
		}
	}
	attrs := node.AttrGetter()
	return !attrs.OptionalBool("is_call_ended") && attrs.OptionalString("terminate_reason") == "" && attrs.OK()
}

func (s *session) observeVoiceRoom(node *waBinary.Node, now time.Time) {
	if _, ok := s.voice.engine.(voiceRoomEngine); !ok {
		return
	}
	env, err := signaling.ParseCallControlEnvelope(node)
	if err != nil || env.Action.Tag != "group_update" || !validID(env.CallID) || !validID(node.AttrGetter().OptionalString("id")) ||
		env.From != types.NewJID(env.CallID, "call") || !env.Participant.IsEmpty() || !user(env.CallCreator) ||
		env.Timestamp.After(now.Add(10*time.Second)) || now.Sub(env.Timestamp) >= ringLifetime {
		return
	}
	info, ok := env.Action.GetOptionalChildByTag("group_info")
	if !ok || len(info.GetChildren()) > maxVoiceMembers {
		return
	}
	// Relay allocation, capabilities and keys are negotiated by the engine
	// after the explicit join. Keep only the room roster until then.
	roster := env.Action
	roster.Content = []waBinary.Node{info}
	u, err := signaling.ParseGroupUpdate(&roster)
	if err != nil || u.TransactionID == 0 || u.GroupJID.Server != types.GroupServer {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.outgoingVoiceGroup(s.account, u.GroupJID.String())
	if t == nil || !env.Recipient.IsEmpty() && (!s.self(env.Recipient) ||
		env.Recipient.Device != 0 && env.Recipient.Device != s.client.Store.GetLID().Device) {
		return
	}
	if old := t.joinRoom; old != nil {
		if env.Timestamp.Before(old.stamp) || old.update.CallID == u.CallID &&
			(old.ended || old.update.CallCreator != u.CallCreator || old.update.TransactionID >= u.TransactionID) {
			return
		}
		if old.update.CallID == u.CallID {
			old.revoke(false)
			old.stamp, old.update.TransactionID = env.Timestamp, u.TransactionID
		}
	}
	if !u.Joinable || u.Media != "audio" || u.RekeyRequested || !roomIdentity(&env.Action, u) || !roomIdentity(&info, u) {
		return
	}
	count := 0
	for _, child := range env.Action.GetChildren() {
		switch child.Tag {
		case "group_info":
			count++
		case "video", "link", "call_link", "error", "waiting_room":
			return
		}
	}
	if count != 1 || !s.voiceRoomRoster(u, nil) {
		return
	}
	for i := range u.Participants {
		for j := range u.Participants[i].Devices {
			u.Participants[i].Devices[j].Capability = nil
		}
	}
	t.joinRoom = &voiceRoom{token: newCallToken(), account: s.account, name: cleanName(t.Title),
		device: s.client.Store.GetLID(), revision: t.groupRevision, stamp: env.Timestamp, update: u}
}

// The room must explicitly include our account in an invitation state.
// Check every listed participant against fresh group membership at join.
func (s *session) voiceRoomRoster(u *signaling.GroupCallUpdate, group *types.GroupInfo) bool {
	if len(u.Participants) < 2 || len(u.Participants) > maxVoiceMembers || u.ConnectedLimit < 2 {
		return false
	}
	members := make(map[types.JID]types.JID)
	if group != nil {
		if !completeGroup(u.GroupJID, group) || group.IsAnnounce {
			return false
		}
		for _, member := range group.Participants {
			lid, phone, ok := groupIdentity(member)
			if !ok {
				return false
			}
			if lid.IsEmpty() {
				continue
			}
			if _, duplicate := members[lid]; duplicate {
				return false
			}
			members[lid] = phone
		}
	}
	var invited, creator bool
	var connected uint32
	seen := make(map[types.JID]bool)
	for _, p := range u.Participants {
		lid, phone := p.JID, p.PN
		if lid.Server != types.HiddenUserServer || historyAddress(lid.String()) != lid || seen[lid] ||
			s.book.locked[lid] || s.book.locked[s.book.aliases[lid]] {
			return false
		}
		if group != nil {
			known, ok := members[lid]
			if !ok || !phone.IsEmpty() && !known.IsEmpty() && phone != known {
				return false
			}
			if phone.IsEmpty() {
				phone = known
			}
		}
		seen[lid] = true
		if !phone.IsEmpty() {
			if phone.Server != types.DefaultUserServer || historyAddress(phone.String()) != phone || seen[phone] ||
				s.self(phone) != s.self(lid) || s.book.locked[phone] ||
				!s.book.aliases[lid].IsEmpty() && s.book.aliases[lid] != phone ||
				!s.book.aliases[phone].IsEmpty() && s.book.aliases[phone] != lid {
				return false
			}
			seen[phone] = true
		}
		for _, d := range p.Devices {
			if d.JID.ToNonAD() != lid {
				return false
			}
		}
		if lid == s.client.Store.GetLID().ToNonAD() {
			invited = p.State == "invited" || p.State == "ringing"
		} else if p.State == "connected" {
			connected++
			creator = creator || lid == u.CallCreator.ToNonAD()
		}
	}
	return invited && creator && connected < u.ConnectedLimit
}

func (s *session) endVoiceRoom(meta types.BasicCallMeta) {
	if meta.From != types.NewJID(meta.CallID, "call") {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, t := range s.book.chats {
		r := t.joinRoom
		if r != nil && r.update.CallID == meta.CallID && r.update.CallCreator == meta.CallCreator &&
			(meta.GroupJID.IsEmpty() || meta.GroupJID == t.chat) && !meta.Timestamp.Before(r.stamp) {
			r.revoke(true)
			r.stamp = meta.Timestamp
		}
	}
}

// Called with s.mu held, including when advertising the action to the UI.
func (s *session) currentVoiceRoom(account, chat string) *voiceRoom {
	t := s.outgoingVoiceGroup(account, chat)
	if t == nil || t.joinRoom == nil {
		return nil
	}
	r := t.joinRoom
	if time.Since(r.stamp) >= ringLifetime {
		t.joinRoom = nil
		return nil
	}
	if r.token == "" || account != r.account || t.groupRevision != r.revision ||
		t.chat != r.update.GroupJID || cleanName(t.Title) != r.name || s.client.Store.GetLID() != r.device ||
		!s.voiceRoomRoster(r.update, nil) {
		return nil
	}
	return r
}

func (s *session) joinVoiceGroup(q request, attempt *voiceAttempt) voiceLink {
	s.mu.Lock()
	engine, ok := s.voice.engine.(voiceRoomEngine)
	room := s.currentVoiceRoom(q.Account, q.Chat)
	if !ok || room == nil || room.token != q.ID {
		s.mu.Unlock()
		return nil
	}
	t, update := s.book.chats[q.Chat], room.update
	group := update.GroupJID
	s.mu.Unlock()

	ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
	defer cancel()
	info, err := s.groupInfo(ctx, group)
	if err != nil || info == nil || cleanName(info.Name) != room.name {
		return nil
	}
	current := func(consume bool) bool {
		s.voice.mu.Lock()
		active := s.voice.active == attempt
		s.voice.mu.Unlock()
		s.mu.Lock()
		defer s.mu.Unlock()
		if !active || ctx.Err() != nil || s.currentVoiceRoom(q.Account, q.Chat) != room ||
			room.token != q.ID || !s.voiceRoomRoster(update, info) {
			return false
		}
		if consume {
			room.revoke(false)
		}
		return true
	}
	if !current(false) {
		return nil
	}
	link := engine.prepareRoom(update)
	if link == nil {
		return nil
	}
	if !current(true) || !link.answer() {
		link.stop(false)
		return nil
	}
	if source, ok := link.(voiceRosterSource); ok {
		attempt.roster = &voiceRoster{source: source, account: q.Account, group: group, thread: t}
	}
	return link
}
