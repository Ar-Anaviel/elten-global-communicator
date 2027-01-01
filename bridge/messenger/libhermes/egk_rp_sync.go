// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"maps"
	"slices"
)

// Outgoing calls can get an empty roster on JOIN. A later sync notification
// or a reply to our own media update contains the actual peer device.
func rpNotice(s *rpSignal) (string, int64, []byte) {
	body := s.body
	slot := int16(5)
	if s.op == 30 {
		slot = 1
	}
	entries, _ := body.fields(slot)[1].(rpMap)
	if len(entries) == 0 {
		return body.text(2), body.number(3), body.binary(4)
	}
	topic := "E2eeState"
	if _, ok := entries[topic]; !ok {
		topic = slices.Sorted(maps.Keys(entries))[0]
	}
	state, _ := entries[topic].(rpFields)
	return topic, state.number(1), state.binary(2)
}

type rpTrackState struct {
	track, pending, subscribed                   string
	muted, desired, refreshed, refreshing, retry bool
	version                                      int64
}

func rpLocalTracks(audio string, microphone bool) (rpMap, rpMap) {
	status := rpMap{audio: microphone}
	tracks := rpMap{audio: rpFields{1: microphone, 5: int32(0), 6: int32(0), 8: int32(0)}}
	return status, tracks
}

// A directed subscription can become available after the join response.
// Only use a labelled audio track belonging to our one authenticated peer.
func (d *rpDialog) remoteSubscription(s *rpSignal) ([]byte, error) {
	slot, ok := map[int16]int16{2: 6, 3: 7, 16: 3}[s.op]
	if !ok {
		return nil, nil
	}
	tracks, _ := s.body.fields(slot)[1].(rpMap)
	if d.group != nil {
		return d.group.subscriptions(d, tracks)
	}
	var track string
	for id, v := range tracks {
		info, _ := v.(rpFields)
		if info.text(4) != d.peer || info.number(5) != 0 || info[1] != true {
			continue
		}
		if id == "" || len(id) > 128 || track != "" {
			return nil, errRPFrame
		}
		track = id
	}
	if track == "" || track == d.media.subscribed {
		return nil, nil
	}
	d.media.subscribed = track
	return d.request(8, rpFields{14: rpFields{1: []rpFields{{1: "", 2: rpFields{1: int32(1)}, 3: int32(1), 4: track}}}})
}

// Version-conflict handling is bounded. An acknowledgement can never
// change the local microphone. Mute is enforced before sending this update.
func (d *rpDialog) pushTrack(ctx context.Context, f rpFeed, muted, refresh bool) error {
	m := &d.media
	if !d.joined || d.closed || m.track == "" || m.pending != "" {
		return errRPFrame
	}
	tx, err := rpID()
	if err != nil {
		return err
	}
	next := m.version
	if !refresh {
		next++
	}
	status, tracks := rpLocalTracks(m.track, !muted)
	update := rpFields{1: status, 2: rpFields{1: tracks}}
	b, err := d.message(9, tx, 0, rpFields{15: rpFields{1: m.version, 2: next, 3: []rpFields{update}}})
	if err = f.send(ctx, b, err); err != nil {
		return err
	}
	m.pending, m.muted, m.refreshing = tx, muted, refresh
	return nil
}
