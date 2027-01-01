// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"testing"
)

func TestLocalGroupMuteConsumesEverySourceWithoutReplaying(t *testing.T) {
	first := bytes.Repeat([]byte{7, 0}, 960)
	second := bytes.Repeat([]byte{2, 0}, 960)
	a := &rpGroupAudio{speakers: map[string]*rpGroupSource{
		"one": {index: 0, pcm: bytes.Clone(first)},
		"two": {index: 1, pcm: bytes.Clone(second)},
	}}
	if !bytes.Equal(a.next(0), second) || a.next() != nil {
		t.Fatal("wrong speaker muted or retained audio")
	}
	a.speakers["one"].pcm = bytes.Clone(first)
	if a.next(0, 1) != nil || a.next() != nil {
		t.Fatal("muted samples queued")
	}
	a.speakers["one"].pcm = bytes.Clone(first)
	if !bytes.Equal(a.next(1), first) {
		t.Fatal("mute leaks across frames")
	}
}
