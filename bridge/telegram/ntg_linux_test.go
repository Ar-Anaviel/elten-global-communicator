//go:build amd64 || arm64

package main

import (
	"testing"
	"time"
	"unsafe"

	"github.com/ebitengine/purego"
)

func TestLinuxTelegramRequiresExternalAudio(t *testing.T) {
	lib := new(fakeLibrary)
	s := server{lib: lib}
	s.media.dir = t.TempDir()
	if s.hello()["live_av"] != nil || s.hello()["live_pcm"] != "pcm48" {
		t.Fatal("unexpected Linux media capabilities")
	}
	s.media.pending = map[int32]peerOffer{42: {peer: 73, at: time.Now()}}
	for _, action := range []string{"dial", "accept"} {
		q := mediaCommand{Action: action, Ticket: "offline", Peer: 73, Microphone: true, PCM: true}
		if action == "accept" {
			q.ID = 42
		}
		if s.beginMedia(q)["error"] != "unsupported" || s.media.current != nil || len(lib.queries) != 0 {
			t.Fatalf("%s reached Telegram without a verified media engine", action)
		}
	}
}

// Exercise the audio stream description passed by value in NTgCalls 3.0.7 with
// synthetic callbacks. No NTgCalls code, real pointers or devices are used.
func TestLinuxNTGStructRoundTrip(t *testing.T) {
	type media struct{ Mic, Speaker, Camera, Screen uintptr }
	if unsafe.Sizeof(media{}) != 32 {
		t.Fatal("unexpected media layout")
	}
	const peer int64 = 1<<42 + 7
	wantMedia := media{Mic: 11}
	var send func(uintptr, int64, uint32, media) int32
	purego.RegisterFunc(&send, purego.NewCallback(func(handle uintptr, id int64, mode uint32, m media) int32 {
		if handle != 8 || id != peer || mode != 1 || m != wantMedia {
			return -1
		}
		return 0
	}))
	if send(8, peer, 1, wantMedia) != 0 {
		t.Fatal("media description lost on the C ABI boundary")
	}
}
