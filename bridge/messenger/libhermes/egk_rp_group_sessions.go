// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"maps"
	"slices"
	"strings"
)

// Every participant has a separate, authenticated Signal session. The
// outgoing stream has a single sender and one lifetime. Do not copy its
// codec, counters or session state. New peers only receive the next key.
func (g *rpGroup) session(root *rpKeys, user string) (*rpKeys, error) {
	if k := g.sessions[user]; k != nil {
		return k, nil
	}
	if g.frozen && (g.change == nil || !g.change.prepared || !g.active[user]) {
		return nil, ErrGroupChanged
	}
	if _, ok := g.members[user]; !ok || len(g.sessions) >= rpMaxAudio-1 {
		return nil, ErrEncryption
	}
	if g.called != nil {
		switch g.called[user] {
		case 0, 6, 7, 8, 9:
		default:
			return nil, ErrGroupChanged
		}
	}
	k := &rpKeys{owner: root.owner, peer: user, local: root.local, device: root.device, identity: root.identity,
		signed: root.signed, one: root.one, sig: root.sig, tx: bytes.Clone(root.tx), txID: root.txID, ser: root.ser, trusted: root.trusted}
	g.sessions[user] = k
	return k, nil
}

func (g *rpGroup) observe(ctx context.Context, root *rpKeys, state []byte) (wrapped [][]byte, err error) {
	var v rpFields
	if readRP(state, &v) != nil {
		return nil, ErrEncryption
	}
	defer wipeRP(v)
	endpoints, ok := v[5].(rpMap)
	if !ok && v[5] == nil && len(g.sessions) == 0 {
		return nil, nil
	}
	if !ok || len(endpoints) > rpMaxAudio {
		return nil, ErrEncryption
	}
	seen := map[string]bool{}
	g.destinations = nil
	for _, endpoint := range slices.Sorted(maps.Keys(endpoints)) {
		if endpoint == root.local {
			continue
		}
		user, _, ok := strings.Cut(endpoint, ":")
		if !ok || seen[user] {
			return wrapped, ErrEncryption
		}
		seen[user] = true
		k, err := g.session(root, user)
		if err != nil {
			return wrapped, err
		}
		payloads, err := k.observeEndpoints(ctx, rpMap{endpoint: endpoints[endpoint]}, true)
		if err != nil {
			return wrapped, err
		}
		for _, payload := range payloads {
			g.destinations = append(g.destinations, user)
			wrapped = append(wrapped, payload)
		}
	}
	for id, k := range g.sessions {
		if !seen[id] && k.remote != "" {
			return wrapped, ErrGroupChanged
		}
	}
	return wrapped, nil
}

func (g *rpGroup) receive(ctx context.Context, root *rpKeys, payload []byte) error {
	var frame rpFields
	if len(payload) > 32768 || readRP(payload, &frame) != nil {
		return ErrEncryption
	}
	defer wipeRP(frame)
	user, _, ok := strings.Cut(frame.text(1), ":")
	if !ok {
		return ErrEncryption
	}
	k, err := g.session(root, user)
	if err != nil {
		return err
	}
	return k.receive(ctx, payload)
}

func (g *rpGroup) roster(owner string, s *rpSignal) error {
	rows, _ := s.body[2].(rpMap)
	for user, raw := range rows {
		person, ok := raw.(rpFields)
		if !ok {
			return errRPFrame
		}
		if user == owner {
			continue
		}
		status := person.number(1)
		if _, member := g.members[user]; !member || status < 0 || status > 18 {
			return errRPFrame
		}
		if g.called != nil {
			if previous := g.called[user]; previous == 9 && status != 9 {
				return ErrGroupChanged
			}
			g.called[user] = status
		}
		switch status {
		case 9:
			g.active[user] = true
		case 6, 7, 8:
		case 1, 2, 3, 4, 5, 10, 11, 12, 15, 16, 17, 18:
			if g.frozen {
				delete(g.active, user)
				continue
			}
			fallthrough
		default:
			if g.active[user] || g.sessions[user] != nil {
				return ErrGroupChanged
			}
		}
	}
	return nil
}

// Subscribe only to the audio track IDs identified by this room. A track
// cannot switch owners. Stream IDs alone never authenticate a sender.
func (g *rpGroup) subscriptions(d *rpDialog, tracks rpMap) ([]byte, error) {
	if len(tracks) == 0 {
		return nil, nil
	}
	for id, v := range tracks {
		info, _ := v.(rpFields)
		user := info.text(4)
		if user == d.owner || info.number(5) != 0 || info[1] != true {
			continue
		}
		if _, ok := g.members[user]; !ok || id == "" || len(id) > 128 {
			return nil, ErrAccount
		}
		if before := g.tracks[id]; before != "" && before != user {
			return nil, ErrAccount
		}
		if len(g.tracks) >= rpMaxAudio-1 && g.tracks[id] == "" {
			return nil, ErrGroupChanged
		}
		g.tracks[id] = user
	}
	if len(g.tracks) == 0 || maps.Equal(g.tracks, g.subscribed) {
		return nil, nil
	}
	requests := make([]rpFields, 0, len(g.tracks))
	for _, id := range slices.Sorted(maps.Keys(g.tracks)) {
		requests = append(requests, rpFields{1: "", 2: rpFields{1: int32(1)}, 3: int32(1), 4: id})
	}
	g.subscribed = maps.Clone(g.tracks)
	return d.request(8, rpFields{14: rpFields{1: requests}})
}
