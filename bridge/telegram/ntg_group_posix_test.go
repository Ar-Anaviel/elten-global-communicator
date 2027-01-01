//go:build (darwin && arm64) || (linux && (amd64 || arm64))

package main

import (
	"testing"
	"unsafe"

	"github.com/ebitengine/purego"
)

func TestVoiceChatStreamNativeCallback(t *testing.T) {
	const peer int64 = -(1 << 42) + 52
	var events []mediaEvent
	e := newNTGEvents(905, peer, func(ev mediaEvent) { events = append(events, ev) })
	defer e.detach()
	var callback func(uintptr, int64, ntgSegmentRequest, uintptr) uintptr
	purego.RegisterFunc(&callback, ntgBroadcastCallback())
	part := ntgSegmentRequest{Segment: 1<<42 + 1000, Limit: broadcastBytes, Timestamp: 1 << 42}
	if unsafe.Sizeof(part) != 40 || unsafe.Offsetof(part.Channel) != 28 || unsafe.Offsetof(part.Quality) != 32 {
		t.Fatal("unexpected native request layout")
	}
	callback(e.handle, peer, part, e.token+1)
	callback(e.handle, peer, part, e.token)
	if len(events) != 1 || events[0].State != "broadcast_part" ||
		*events[0].Part != (broadcastPart{segment: part.Segment, timestamp: part.Timestamp}) {
		t.Fatal("incorrect native callback or listener token")
	}
	part.QualityUpdate = 1
	callback(e.handle, peer, part, e.token)
	if len(events) != 2 || events[1].State != "failed" {
		t.Fatal("video quality update reached the audio stream")
	}
}
