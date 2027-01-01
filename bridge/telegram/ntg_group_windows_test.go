//go:build amd64 || arm64

package main

import (
	"encoding/binary"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"unsafe"
)

func TestVoiceChatStreamNativeCallback(t *testing.T) {
	m, d, _ := ntgFixture(t)
	defer d.Close()
	d.peer, d.handle, d.created = -52, 905, true
	var events []mediaEvent
	d.events = newNTGEvents(d.handle, d.peer, func(ev mediaEvent) { events = append(events, ev) })
	var cb uintptr
	var sent int
	d.call = func(name string, args ...uintptr) uintptr {
		switch name {
		case "on_request_broadcast_part_callback":
			cb = args[1]
		case "send_broadcast_part":
			if int64(args[1]) != d.peer || args[2] != 10000 || args[3] != 0 || args[5] != 0 ||
				sent == 0 && (args[4] != 3 || args[6] == 0 || args[7] != 5) ||
				sent == 1 && (args[4] != 0 || args[7] != 0) {
				t.Fatal("wrong native segment format")
			}
			sent++
		}
		return m.call(name, args...)
	}
	if d.ConnectGroup(`{"stream":true,"rtmp":true}`) == nil ||
		d.ConnectGroup(`{"stream":true}`) != nil || cb == 0 || !d.broadcast {
		t.Fatal("unexpected stream negotiation")
	}
	part := ntgSegmentRequest{Segment: 10000, Limit: broadcastBytes, Timestamp: 9000}
	if unsafe.Sizeof(part) != 40 || unsafe.Offsetof(part.Channel) != 28 || unsafe.Offsetof(part.Quality) != 32 {
		t.Fatal("unexpected native request layout")
	}
	var args ntgArgs
	defer args.release()
	token := d.events.token
	addr := ntgPin(&args, &part)
	syscall.SyscallN(cb, d.handle, uintptr(d.peer), addr, token)
	if len(events) != 1 || events[0].State != "broadcast_part" || *events[0].Part != (broadcastPart{segment: 10000, timestamp: 9000}) {
		t.Fatal("incorrect native callback")
	}
	if d.BroadcastAudio(*events[0].Part, []byte("OggS\x00")) != nil || d.BroadcastAudio(*events[0].Part, nil) != nil || sent != 2 {
		t.Fatal("incorrect native response")
	}
	part.Channel = 1
	syscall.SyscallN(cb, d.handle, uintptr(d.peer), addr, token)
	if len(events) != 2 || events[1].State != "failed" {
		t.Fatal("accepted a video request")
	}
	d.events.buffer = make([]byte, pcmBytes)
	if data, err := d.Audio(make([]byte, pcmBytes)); err != nil || len(data) != pcmBytes || slices.Contains(m.log, "send_external_frame") {
		t.Fatal("listen-only media sent local audio")
	}
	d.Close()
	syscall.SyscallN(cb, 905, uintptr(d.peer), addr, token)
	if len(events) != 2 {
		t.Fatal("late callback outlived stream")
	}
}

func roomTransport() string {
	return `{"transport":{"ufrag":"abc","pwd":"mock","fingerprints":[{"hash":"sha-256","fingerprint":"` +
		strings.Repeat("AB:", 31) + `AB"}],"candidates":[{"ip":"192.0.2.3","port":"443"}]}}`
}

func TestVoiceChatTransport(t *testing.T) {
	ok := roomTransport()
	if !groupTransport(ok) || !groupTransport(strings.Replace(ok, "192.0.2.3", "2001:db8::4", 1)) {
		t.Fatal("valid Telegram endpoints rejected")
	}
	for _, bad := range []string{"127.0.0.1", "::1", "10.0.0.1", "192.168.3.2", "test.example", "0.0.0.0", "fe80::2", "fc00::1", "::ffff:10.1.1.1"} {
		if groupTransport(strings.Replace(ok, "192.0.2.3", bad, 1)) {
			t.Fatalf("untrusted candidate %s", bad)
		}
	}
	for _, bad := range []string{"", `{}`, strings.Repeat("x", 257<<10), `{"stream":true,` + ok[1:], `{"rtmp":true,` + ok[1:],
		strings.Replace(ok, "AB:", "AB;", 1), strings.Replace(ok, "AB:", "AG:", 1),
		strings.Replace(ok, "sha-256", "sha-1", 1), strings.Replace(ok, "443", "65536", 1),
		strings.Replace(ok, "443", "0", 1), strings.Replace(ok, "mock", "", 1)} {
		if groupTransport(bad) {
			t.Fatal("unsupported or insecure group transport allowed")
		}
	}
}

func TestNTGGroupUsesPCMAndMixesSpeakers(t *testing.T) {
	m, d, _ := ntgFixture(t)
	defer d.Close()
	offer := []byte("{\"ssrc\":-31}\x00")
	var pinned runtime.Pinner
	pinned.Pin(&offer[0])
	defer pinned.Unpin()
	d.call = func(name string, args ...uintptr) uintptr {
		switch name {
		case "create_call":
			if int64(args[1]) != -50 {
				t.Fatal("wrong native group")
			}
			p := &offer[0]
			ntgStore(args[2], &p)
		case "connect":
			if int64(args[1]) != -50 || args[3] != 0 {
				t.Fatal("wrong transport")
			}
		}
		return m.call(name, args...)
	}
	payload, err := d.PrepareGroup(-50, func(mediaEvent) {})
	if err != nil || payload != `{"ssrc":-31}` || !slices.Contains(m.log, "string_free") || m.captures != 1 ||
		slices.Contains(m.log, "create_p2p_call") || slices.Contains(m.log, "get_media_devices") {
		t.Fatal("group called private or device API", err)
	}
	if d.ConnectGroup("{}") == nil || slices.Contains(m.log, "connect") || d.ConnectGroup(roomTransport()) != nil || !slices.Contains(m.log, "connect") {
		t.Fatal("negotiation did not validate the answer")
	}
	var data [2][pcmBytes / 2]byte
	frames := []ntgFrame{{data: &data[0][0], size: pcmBytes / 2}, {data: &data[1][0], size: pcmBytes / 2}}
	for i, values := range [][]int16{{30000, -30000, -700}, {10000, -11000, 350}} {
		for j, v := range values {
			binary.LittleEndian.PutUint16(data[i][2*j:], uint16(v))
		}
	}
	token := d.events.token
	ntgFrames(d.handle, uintptr(d.peer), ntgPlayback, 0, &frames[0], 257, token)
	ntgFrames(d.handle, uintptr(d.peer), ntgPlayback, 0, &frames[0], 2, token)
	if len(d.events.buffer) != pcmBytes/2 {
		t.Fatal("wrong interval for simultaneous speakers")
	}
	ntgFrames(d.handle, uintptr(d.peer), ntgPlayback, 0, &frames[0], 2, token)
	pcm, err := d.Audio(nil)
	if err != nil || len(pcm) != pcmBytes || !slices.Equal(pcm[:pcmBytes/2], pcm[pcmBytes/2:]) {
		t.Fatal("invalid group audio batch")
	}
	for i, want := range []int16{32767, -32768, -350} {
		if got := int16(binary.LittleEndian.Uint16(pcm[2*i:])); got != want {
			t.Fatalf("sample %d: %d != %d", i, got, want)
		}
	}
	d.Close()
	if !slices.Equal(m.log[len(m.log)-2:], []string{"stop", "instance_destroy"}) || ntgListener(905, uintptr(d.peer), token) != nil {
		t.Fatal("native group outlived session")
	}
	runtime.KeepAlive(offer)
}
