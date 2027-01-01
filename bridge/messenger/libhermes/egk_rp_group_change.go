// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"maps"
	"slices"
	"strings"
	"time"
)

// A roster delta, the full endpoint state and the individually addressed
// Signal messages can arrive in any order. Keep at most one round in flight.
type rpGroupChange struct {
	deadline  time.Time
	state     []byte
	endpoints map[string]bool
	pending   map[string][]byte
	previous  map[string][32]byte
	prepared  bool
	sending   bool
}

func (r *rpGroupChange) clear() {
	if r == nil {
		return
	}
	clear(r.state)
	for _, p := range r.pending {
		clear(p)
	}
	clear(r.previous)
	*r = rpGroupChange{}
}

func (g *rpGroup) expired(now time.Time) bool {
	return g.change != nil && !now.Before(g.change.deadline)
}

// Keep the original admission list. An unrelated chat edit cannot add a
// speaker, and a removed chat member must never receive a new sender key.
func (g *rpGroup) authorised(current map[string]string) bool {
	if !g.frozen {
		return g.sameMembers(current)
	}
	if len(current) == 0 {
		return false
	}
	for user := range g.active {
		if _, ok := current[user]; !ok {
			return false
		}
		if _, ok := g.members[user]; !ok {
			return false
		}
	}
	return true
}

func (g *rpGroup) matchesSessions(users map[string]bool) bool {
	if len(users) != len(g.sessions) {
		return false
	}
	for user := range g.sessions {
		if !users[user] {
			return false
		}
	}
	return true
}

// Stop both directions under the same lock as exchange and receive.
// Discard all PCM and retire the old codecs even if negotiation times out.
// Only a successor can be used after rebuilding a codec with a new counter.
func (m *rpMedia) pauseGroup() error {
	g := m.group
	if g.change != nil {
		return nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.mix == nil || m.codec == nil || !m.ended.IsZero() {
		return ErrGroupChanged
	}
	r := &rpGroupChange{deadline: time.Now().Add(8 * time.Second), pending: make(map[string][]byte), previous: make(map[string][32]byte)}
	g.change = r
	copy(m.keys.tx, m.codec.tx.next[:])
	m.keys.txID = m.codec.tx.id + 1
	for user, src := range m.mix.speakers {
		k := g.sessions[user]
		r.previous[user] = sha256.Sum256(k.rx)
		copy(k.rx, src.codec.rx.next[:])
		k.rxID = src.codec.rx.id + 1
		clear(k.tx)
	}
	m.mix.close()
	m.mix, m.codec = nil, nil
	m.groupNames, m.groupSlots = nil, nil
	return nil
}

func (m *rpMedia) liveRoster(ctx context.Context, s *rpSignal) ([][]byte, error) {
	g := m.group
	if err := g.roster(m.keys.owner, s); err != nil {
		return nil, err
	}
	if g.matchesSessions(g.active) {
		return nil, nil
	}
	if len(g.active) == 0 {
		m.finish("ended", nil)
		return nil, nil
	}
	if len(g.active) >= rpMaxAudio || g.change != nil && g.change.prepared {
		return nil, ErrGroupChanged
	}
	if err := m.pauseGroup(); err != nil {
		return nil, err
	}
	wrapped, err := m.prepareGroup(ctx)
	if err != nil {
		return wrapped, err
	}
	return wrapped, m.enableGroupAudio(ctx)
}

func (m *rpMedia) groupState(ctx context.Context, data []byte) ([][]byte, error) {
	g := m.group
	if !g.frozen {
		return g.observe(ctx, m.keys, data)
	}
	var state rpFields
	if len(data) > 256*1024 || readRP(data, &state) != nil {
		return nil, ErrEncryption
	}
	defer wipeRP(state)
	items, ok := state[5].(rpMap)
	if !ok || len(items) > rpMaxAudio {
		return nil, ErrGroupChanged
	}
	endpoints := map[string]bool{}
	for endpoint := range items {
		if endpoint == m.keys.local {
			continue
		}
		user, _, ok := strings.Cut(endpoint, ":")
		if _, known := g.members[user]; !ok || !known || endpoints[user] || g.retired[endpoint] {
			return nil, ErrGroupChanged
		}
		if k := g.sessions[user]; k != nil && k.remote != endpoint {
			return nil, ErrGroupChanged
		}
		endpoints[user] = true
	}
	if g.matchesSessions(endpoints) {
		if r := g.change; r != nil && !r.prepared {
			clear(r.state)
			r.state, r.endpoints = nil, nil
		}
		return g.observe(ctx, m.keys, data)
	}
	if err := m.pauseGroup(); err != nil {
		return nil, err
	}
	r := g.change
	if r.prepared {
		return nil, ErrGroupChanged
	}
	clear(r.state)
	r.endpoints, r.state = endpoints, bytes.Clone(data)
	return m.prepareGroup(ctx)
}

func (m *rpMedia) groupKey(ctx context.Context, payload []byte) error {
	g := m.group
	if !g.frozen {
		return g.receive(ctx, m.keys, payload)
	}
	var frame rpFields
	if len(payload) > 32768 || readRP(payload, &frame) != nil {
		return ErrEncryption
	}
	defer wipeRP(frame)
	endpoint := frame.text(1)
	user, _, ok := strings.Cut(endpoint, ":")
	if _, known := g.members[user]; !ok || !known {
		return ErrEncryption
	}
	if g.retired[endpoint] {
		return nil
	}
	if k := g.sessions[user]; k != nil {
		if endpoint != k.remote {
			return ErrEncryption
		}
		if k.received == sha256.Sum256(payload) {
			return nil
		}
	}
	if err := m.pauseGroup(); err != nil {
		return err
	}
	r := g.change
	if !r.prepared {
		if old := r.pending[user]; old != nil {
			if !bytes.Equal(old, payload) {
				return ErrEncryption
			}
			return nil
		}
		if len(r.pending) >= rpMaxAudio-1 {
			return ErrGroupChanged
		}
		r.pending[user] = bytes.Clone(payload)
		return nil
	}
	if !g.active[user] {
		return ErrGroupChanged
	}
	k := g.sessions[user]
	if k == nil || k.rx != nil {
		return ErrEncryption
	}
	if err := k.receive(ctx, payload); err != nil {
		return err
	}
	if former, ok := r.previous[user]; ok && former == sha256.Sum256(k.rx) {
		return ErrEncryption
	}
	return nil
}

// Messenger E2EE overview, p. 24. A join advances every sender chain.
// On departure an independent random key replaces our entire sender chain.
// No previous key, shared room message or unverified device is used.
func (m *rpMedia) prepareGroup(ctx context.Context) (wrapped [][]byte, err error) {
	g := m.group
	r := g.change
	if r.prepared || !maps.Equal(g.active, r.endpoints) || g.matchesSessions(g.active) {
		return nil, nil
	}
	if m.core != nil && !g.authorised(m.core.groupMembers(m.keys.owner, g.chat)) {
		return nil, ErrGroupChanged
	}
	total := len(g.slots)
	for user := range g.active {
		if _, known := g.slots[user]; !known {
			total++
		}
	}
	if total >= rpMaxAudio || len(g.active) == 0 || len(g.active) >= rpMaxAudio {
		return nil, ErrGroupChanged
	}
	departed := false
	for user, k := range g.sessions {
		if g.active[user] {
			continue
		}
		departed = true
		// Never rebuild a fresh Signal session for an old endpoint.
		if g.retired == nil {
			g.retired = make(map[string]bool)
		}
		if len(g.retired) >= 256 {
			return nil, ErrGroupChanged
		}
		g.retired[k.remote] = true
		k.erase()
		delete(g.sessions, user)
		for track, owner := range g.tracks {
			if owner == user {
				delete(g.tracks, track)
			}
		}
	}
	if departed {
		rand.Read(m.keys.tx)
	}
	retained := slices.Sorted(maps.Keys(g.sessions))
	for _, user := range retained {
		k := g.sessions[user]
		copy(k.tx, m.keys.tx)
		k.txID = m.keys.txID
		if departed {
			clear(k.rx)
			k.rx = nil
		}
	}
	r.prepared = true
	wrapped, err = g.observe(ctx, m.keys, r.state)
	clear(r.state)
	r.state = nil
	if err != nil {
		return wrapped, err
	}
	if !g.matchesSessions(g.active) {
		return wrapped, ErrGroupChanged
	}
	if departed {
		for _, user := range retained {
			payload, e := g.sessions[user].wrapSenderKey(ctx)
			if e != nil {
				return wrapped, e
			}
			g.destinations = append(g.destinations, user)
			wrapped = append(wrapped, payload)
		}
	}
	for user, payload := range r.pending {
		if err = m.groupKey(ctx, payload); err != nil {
			return wrapped, err
		}
		clear(payload)
		delete(r.pending, user)
	}
	r.sending = len(wrapped) > 0
	return wrapped, nil
}

// The signalling loop confirms all individual sends before unpausing.
func (m *rpMedia) groupKeysSent(ctx context.Context) error {
	if r := m.group.change; r != nil && r.sending {
		if m.group.expired(time.Now()) {
			return ErrGroupChanged
		}
		r.sending = false
		return m.enableGroupAudio(ctx)
	}
	return nil
}
