// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"github.com/thesyncim/gopus"
	"maps"
	"slices"
	"strings"
	"time"
)

type rpGroupSource struct {
	index int
	codec *rpAudio
	pcm   []byte
}
type rpGroupAudio struct {
	speakers        map[string]*rpGroupSource
	streams, tracks map[string]string
}

func (a *rpGroupAudio) close() {
	for _, source := range a.speakers {
		source.codec.close()
		clear(source.pcm)
	}
	*a = rpGroupAudio{}
}

// Called on the signalling thread. Revalidate every device before publishing
// the single outgoing encoder. Neither an SFU answer nor a track enables it.
func (m *rpMedia) enableGroupAudio(ctx context.Context) error {
	g := m.group
	if g.change != nil && (!g.change.prepared || g.change.sending) {
		return nil
	}
	if len(g.sessions) == 0 || len(g.sessions) > rpMaxAudio-1 {
		return nil
	}
	m.mu.Lock()
	already := m.mix != nil || !m.ended.IsZero()
	m.mu.Unlock()
	if already {
		return nil
	}
	if g.called != nil {
		if _, ready := g.dialState(); !ready || len(g.sessions) != len(g.active) {
			return nil
		}
	}
	// A roster or a key can precede its endpoint. Wait for every announced
	// speaker before enabling audio or resuming after a key change.
	for user := range g.active {
		if g.sessions[user] == nil {
			return nil
		}
	}
	for _, k := range g.sessions {
		if k.remote == "" || len(k.rx) != rpAudioKeySize {
			return nil
		}
		if !k.trusted(ctx, k.peer, k.other, k.pinned) {
			return ErrEncryption
		}
	}
	if m.core != nil && !g.authorised(m.core.groupMembers(m.keys.owner, g.chat)) {
		return ErrGroupChanged
	}
	mix := &rpGroupAudio{speakers: make(map[string]*rpGroupSource), streams: make(map[string]string), tracks: maps.Clone(g.tracks)}
	var sender *rpAudio
	var names []string
	var slots []int
	if g.slots == nil {
		g.slots = make(map[string]int)
	}
	active := make(map[string]bool, len(g.sessions))
	for _, user := range slices.Sorted(maps.Keys(g.sessions)) {
		k := g.sessions[user]
		stream := strings.TrimPrefix(k.remote, user+":")
		if stream == "" || mix.streams[stream] != "" || bytes.Equal(k.rx, m.keys.tx) {
			mix.close()
			return ErrEncryption
		}
		var codec *rpAudio
		var err error
		if sender == nil {
			codec, err = newRPAudio(m.keys.tx, k.rx)
			sender = codec
		} else {
			// All recipients share one sender chain. Additional streams only decode.
			codec = &rpAudio{}
			if err = codec.rx.init(k.rx, 1); err == nil {
				codec.decoder, err = gopus.NewDecoder(gopus.DefaultDecoderConfig(rpAudioRate, 1))
			}
		}
		if err != nil {
			mix.close()
			if codec != nil {
				codec.close()
			}
			return ErrEncryption
		}
		slot, known := g.slots[user]
		if !known {
			slot = len(g.slots)
			if slot >= rpMaxAudio-1 {
				codec.close()
				mix.close()
				return ErrGroupChanged
			}
			g.slots[user] = slot
		}
		slots = append(slots, slot)
		active[user] = true
		codec.rx.id = max(k.rxID, 1)
		mix.speakers[user] = &rpGroupSource{codec: codec, index: slot}
		mix.streams[stream] = user
		names = append(names, g.members[user])
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.ended.IsZero() {
		mix.close()
		return nil
	}
	sender.tx.id = max(m.keys.txID, 1)
	g.change.clear()
	g.frozen, g.active, g.called, g.change = true, active, nil, nil
	m.mix, m.codec, m.groupNames, m.groupSlots = mix, sender, names, slots
	m.rosterSent = time.Time{}
	m.refreshLocked()
	return nil
}

func (m *rpMedia) bindGroupTracks(tracks map[string]string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.mix != nil && !maps.Equal(m.mix.tracks, tracks) {
		m.mix.tracks = maps.Clone(tracks)
	}
}

func (m *rpMedia) acceptGroupPacket(id, stream string, payload []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.state != "connected" || !m.up || m.mix == nil {
		return nil
	}
	user := m.mix.tracks[id]
	if sender := m.mix.streams[stream]; sender != "" {
		if user != "" && user != sender {
			return ErrEncryption
		}
		user = sender
	}
	source := m.mix.speakers[user]
	if source == nil {
		return nil
	} // A track can precede its authoritative binding.
	pcm, err := source.codec.decode(payload)
	if errors.Is(err, errRPAudioReplay) {
		return nil
	}
	if err != nil {
		return err
	}
	defer clear(pcm)
	const limit = 6 * 1920
	if len(source.pcm)+len(pcm) > limit {
		old := source.pcm
		source.pcm = bytes.Clone(old[len(old)+len(pcm)-limit:])
		clear(old)
	}
	source.pcm = append(source.pcm, pcm...)
	return nil
}

// Pull 20 ms per available speaker. A quiet or late source cannot block
// the other participants. Saturate only after summing all the samples.
func (a *rpGroupAudio) next(muted ...int) []byte {
	var mixed [rpAudioSamples]int32
	defer clear(mixed[:])
	ready := false
	for _, source := range a.speakers {
		if len(source.pcm) < 1920 {
			continue
		}
		// Still consume muted frames. Unmuting must never replay private speech.
		if !slices.Contains(muted, source.index) {
			ready = true
			for i := range mixed {
				mixed[i] += int32(int16(binary.LittleEndian.Uint16(source.pcm[2*i:])))
			}
		}
		n := copy(source.pcm, source.pcm[1920:])
		clear(source.pcm[n:])
		source.pcm = source.pcm[:n]
	}
	if !ready {
		return nil
	}
	out := make([]byte, 1920)
	for i, sample := range mixed {
		binary.LittleEndian.PutUint16(out[2*i:], uint16(max(-32768, min(32767, sample))))
	}
	return out
}

// Periodically repeat the snapshot. A microphone toggle can cancel an audio reply.
func (v *VoiceSession) GroupNames(ticket string) ([]string, []int) {
	v.mu.Lock()
	defer v.mu.Unlock()
	j := v.current
	if j == nil || j.ticket != ticket || j.media == nil {
		return nil, nil
	}
	m := j.media
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.state != "connected" || len(m.groupNames) == 0 || time.Since(m.rosterSent) < time.Second {
		return nil, nil
	}
	m.rosterSent = time.Now()
	return m.groupNames, m.groupSlots
}
