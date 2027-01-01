package main

import (
	"strings"
	"time"
	"unicode"

	"go.mau.fi/whatsmeow/types"
)

const maxVoiceMembers = 256

type voiceMember struct {
	jid, pn types.JID
	name    string
}

type voiceRosterSource interface {
	// nil means unavailable. An empty slice is an authoritative empty roster.
	groupMembers() []voiceMember
}

type voiceRoster struct {
	source  voiceRosterSource
	account string
	group   types.JID
	thread  *conversation
	next    time.Time
	pending <-chan []voiceMember
}

// The voice session lock serialises poll and audio. Never wait here for
// Meowcaller's roster, a database lookup or a busy address book. A late
// answer belongs only to this attempt and cannot reach the next call.
func (r *voiceRoster) refresh(s *session, now time.Time, result response) {
	if now.Before(r.next) {
		return
	}
	if r.pending == nil {
		ready := make(chan []voiceMember, 1)
		r.pending = ready
		go func() { ready <- r.snapshot(s) }()
		return
	}
	select {
	case rows := <-r.pending:
		r.pending = nil
		r.next = now.Add(time.Second)
		if !s.mu.TryLock() {
			return
		}
		defer s.mu.Unlock()
		if !r.current(s) {
			// The UI retains the previous names when the field is omitted.
			result["participants"] = []string{}
			return
		}
		if rows == nil {
			return
		}
		names := make([]string, 0, len(rows))
		for _, row := range rows {
			// A lock or account change may have happened since the snapshot.
			if row.visible(s) {
				names = append(names, row.name)
			}
		}
		result["participants"] = names
	default:
	}
}

// s.mu is held. Scope the data to the exact accepted group conversation.
func (r *voiceRoster) current(s *session) bool {
	t := r.thread
	return !s.stopping.Load() && s.phase == "ready" && s.account == r.account &&
		t != nil && t.Group && t.chat == r.group && s.book.chats[t.ID] == t &&
		!s.book.locked[r.group] && !t.archived && !t.ReadOnly && !t.privateHistory &&
		s.client != nil && s.client.Store != nil && user(s.client.Store.GetJID()) && user(s.client.Store.GetLID())
}

func (m voiceMember) visible(s *session) bool {
	for _, id := range []types.JID{m.jid, m.pn} {
		if id.IsEmpty() {
			continue
		}
		alt := s.book.aliases[id]
		if s.self(id) || s.book.locked[id] || !alt.IsEmpty() && (s.self(alt) || s.book.locked[alt] ||
			(alt != m.jid && alt != m.pn)) {
			return false
		}
	}
	return true
}

func (r *voiceRoster) snapshot(s *session) []voiceMember {
	rows := r.source.groupMembers()
	if rows == nil || len(rows) > maxVoiceMembers {
		return nil
	}
	for _, m := range rows {
		if !user(m.jid) || historyAddress(m.jid.String()) != m.jid ||
			(!m.pn.IsEmpty() && (m.pn.Server != types.DefaultUserServer || historyAddress(m.pn.String()) != m.pn ||
				m.jid.Server == types.DefaultUserServer && m.jid != m.pn)) {
			return nil
		}
	}
	seen := make(map[types.JID]bool, len(rows))
	out := make([]voiceMember, 0, len(rows))
	if !s.mu.TryLock() {
		return nil
	}
	if !r.current(s) {
		s.mu.Unlock()
		return nil
	}
	for _, m := range rows {
		if m.pn.IsEmpty() || m.pn == m.jid {
			m.pn = s.book.aliases[m.jid]
		}
		if seen[m.jid] || seen[m.pn] || !m.visible(s) {
			continue
		}
		seen[m.jid] = true
		if !m.pn.IsEmpty() {
			seen[m.pn] = true
		}
		m.name = s.book.name(m.jid)
		if m.name == "" && !m.pn.IsEmpty() {
			m.name = s.book.name(m.pn)
		}
		out = append(out, m)
	}
	s.mu.Unlock()
	for i := range out {
		name := cleanName(out[i].name)
		if strings.IndexFunc(name, unicode.IsNumber) >= 0 {
			name = ""
		}
		out[i].name = name
	}
	return out
}
