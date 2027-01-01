//go:build amd64 || arm64

package main

import (
	"bytes"
	"encoding/binary"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"unsafe"
)

func TestNTGNativeLibraryRequired(t *testing.T) {
	if validNTGPin("") || validNTGPin(strings.Repeat("a", 63)) || validNTGPin(strings.Repeat("F", 64)) ||
		validNTGPin(strings.Repeat("x", 64)) || !validNTGPin(strings.Repeat("b1", 32)) {
		t.Fatal("invalid DLL pin validation")
	}
	if ntgPCMSupported != validNTGPin(ntgDLLHash) {
		t.Fatal("media advertised without a pinned DLL")
	}
	if !ntgPCMSupported {
		hello := (&server{lib: new(fakeLibrary)}).hello()
		if hello["live_av"] != nil || hello["live_pcm"] != nil || hello["live_group_audio"] != nil ||
			hello["video_capture"] != nil || hello["video_display"] != nil {
			t.Fatal("messaging-only build advertised multimedia")
		}
	}
	var image [90]byte
	copy(image[:], "MZ")
	image[60] = 64
	copy(image[64:], "PE\x00\x00")
	image[87] = 0x20
	binary.LittleEndian.PutUint16(image[88:], 0x20b)
	for _, machine := range []uint16{0, 0x14c, 0xa641, 0x8664, 0xaa64} {
		binary.LittleEndian.PutUint16(image[68:], machine)
		if nativeNTGDLL(bytes.NewReader(image[:])) != (machine == ntgMachine) {
			t.Fatalf("wrong DLL architecture check for %x", machine)
		}
	}
	binary.LittleEndian.PutUint16(image[68:], ntgMachine)
	for _, offset := range []int{0, 60, 64, 87, 88} {
		image[offset] ^= 0xff
		if nativeNTGDLL(bytes.NewReader(image[:])) {
			t.Fatalf("bad DLL header at %d", offset)
		}
		image[offset] ^= 0xff
	}
	if nativeNTGDLL(bytes.NewReader(image[:89])) {
		t.Fatal("truncated DLL header")
	}
}

// Simulate the synchronous C API. Use only the same system memory-copy routine
// as the TDLib bridge to access pinned out parameters. Never load NTgCalls.
func ntgStore[T any](address uintptr, value *T) {
	copyMemory.Call(address, uintptr(unsafe.Pointer(value)), unsafe.Sizeof(*value))
	runtime.KeepAlive(value)
}

func ntgRead[T any](address uintptr) (value T) {
	copyMemory.Call(uintptr(unsafe.Pointer(&value)), address, unsafe.Sizeof(value))
	return
}

type ntgMock struct {
	t          *testing.T
	fail       string
	versions   []*byte
	log        []string
	captures   int
	outgoing   bool
	samples    []byte
	frameTimes []uintptr
}

func ntgFixture(t *testing.T) (*ntgMock, *ntgDriver, mediaConfig) {
	m := &ntgMock{t: t, versions: []*byte{&[]byte("13.0.0\x00")[0]}}
	c := mediaConfig{
		Peer: 52, Key: make([]byte, 256), Versions: []string{"invalid", "13.0.0"}, AllowP2P: true,
		Servers: []mediaServer{
			{IPv4: "192.0.2.1", Port: 443, STUN: true},
			{IPv4: "192.0.2.2", Port: 443, TURN: true, STUN: true, Username: "test", Password: "example"},
		},
	}
	return m, &ntgDriver{call: m.call}, c
}

func (m *ntgMock) call(name string, args ...uintptr) uintptr {
	m.log = append(m.log, name)
	if name == m.fail {
		return ^uintptr(0)
	}
	switch name {
	case "get_protocol":
		ntgStore(args[0], &ntgProtocol{min: 92, max: 92, udp: true, reflector: true, versions: &m.versions[0], count: 1})
	case "instance_create":
		return 905
	case "skip_exchange":
		if args[3] != 256 {
			m.t.Fatal("wrong API length")
		}
		m.outgoing = args[4] != 0
	case "connect_p2p":
		server := ntgRead[ntgServer](args[2])
		if args[3] != 1 || args[5] != 1 || args[6] != 0 || !server.turn || server.stun ||
			ntgString(server.ipv4, 32) != "192.0.2.2" || ntgString(ntgRead[*byte](args[4]), 32) != "13.0.0" {
			m.t.Fatal("unsafe or unsupported transport")
		}
	case "set_stream_sources":
		desc := ntgRead[ntgMedia](args[3])
		if args[3]%16 != 0 || desc.reserved != [2]uintptr{} {
			m.t.Fatal("invalid source layout")
		}
		if desc.mic == nil || desc.mic.source != ntgExternal || desc.mic.rate != 48000 || desc.mic.channels != 1 ||
			desc.speaker != nil || ntgString(desc.mic.input, 256) != "" {
			m.t.Fatal("external audio opened a device")
		}
		if args[2] == ntgCapture {
			m.captures++
		} else if args[2] != ntgPlayback {
			m.t.Fatal("invalid stream direction")
		}
	case "send_external_frame":
		if args[2] != 0 || args[4] != 960 {
			m.t.Fatal("invalid PCM layout")
		}
		var metadata [2]uintptr
		if runtime.GOARCH == "arm64" {
			if len(args) != 7 {
				m.t.Fatal("ARM64 frame metadata must use two registers")
			}
			copy(metadata[:], args[5:])
		} else {
			if len(args) != 6 || args[5] == 0 || args[5]%16 != 0 {
				m.t.Fatal("x64 frame metadata must be an aligned temporary")
			}
			metadata = ntgRead[[2]uintptr](args[5])
		}
		if metadata[0] == 0 || metadata[1] != 0 {
			m.t.Fatal("invalid capture timestamp or unexpected video metadata")
		}
		m.frameTimes = append(m.frameTimes, metadata[0])
		m.samples = append(m.samples, ntgRead[byte](args[3]))
	case "mute", "unmute":
		changed := true
		ntgStore(args[2], &changed)
	case "get_media_devices", "media_devices_free", "on_remote_source_change_callback":
		m.t.Fatal("unexpected media device or video access")
	}
	return 0
}

func TestNTGExternalAudio(t *testing.T) {
	m, d, c := ntgFixture(t)
	defer d.Close()
	if err := d.Start(c, func(mediaEvent) {}); err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(m.log, "on_frames_callback") {
		t.Fatal("external audio must receive PCM frames")
	}
	recording := make([]byte, pcmBytes)
	recording[0], recording[960] = 4, 8
	token := d.events.token
	frame := ntgFrame{data: &recording[0], size: 960}
	ntgFrames(d.handle, 99, ntgPlayback, 0, &frame, 1, token)
	ntgFrames(d.handle, 52, ntgCapture, 0, &frame, 1, token)
	ntgFrames(d.handle, 52, ntgPlayback, 0, &frame, 1, token)
	frame.data = &recording[960]
	ntgFrames(d.handle, 52, ntgPlayback, 0, &frame, 1, token)
	if pcm, err := d.Audio(recording); err != nil || !slices.Equal(pcm, recording) {
		t.Fatal("incorrect remote samples", err)
	}
	if pcm, err := d.Audio(nil); err != nil || pcm != nil || !slices.Equal(m.samples, []byte{4, 8, 0, 0}) {
		t.Fatal("expected only silence on mute", err)
	}
	if len(m.frameTimes) != 4 || m.frameTimes[1]-m.frameTimes[0] != 10 || m.frameTimes[3]-m.frameTimes[2] != 10 {
		t.Fatal("each 20 ms batch must contain two consecutive 10 ms timestamps")
	}
	d.Close()
	if _, err := d.Audio(recording); err == nil || ntgListener(905, 52, token) != nil {
		t.Fatal("audio outlived call")
	}
}

func TestNTGProtocolAndAudioOnly(t *testing.T) {
	m, d, c := ntgFixture(t)
	defer d.Close()
	p, err := d.Protocol()
	if err != nil || p.UDP || !p.Reflector || !slices.Equal(p.Versions, []string{"13.0.0"}) ||
		!slices.Equal(m.log, []string{"get_protocol", "protocol_free"}) {
		t.Fatal("protocol should be passive and relay-only")
	}
	c.Outgoing = true
	if err = d.Start(c, func(mediaEvent) {}); err != nil {
		t.Fatal(err)
	}
	if !m.outgoing || m.captures != 1 {
		t.Fatal("unexpected capture or wrong direction")
	}
	if d.Signal([]byte{1}) != nil || d.Signal(nil) == nil || d.Mute(true) != nil || d.Mute(false) != nil {
		t.Fatal("audio controls")
	}
	d.Close()
	n := len(m.log)
	d.Close()
	if d.Signal([]byte{1}) == nil || d.Start(c, func(mediaEvent) {}) == nil || len(m.log) != n ||
		!slices.Equal(m.log[n-2:], []string{"stop", "instance_destroy"}) {
		t.Fatal("call remained active")
	}
}

func TestNTGRejectMissingRelayAndIncompatibleCalls(t *testing.T) {
	for _, modify := range []func(*mediaConfig){
		func(c *mediaConfig) { c.Servers = c.Servers[:1] },
		func(c *mediaConfig) { c.Servers[1].Password = "" },
		func(c *mediaConfig) { c.Servers[1].IPv4 = "127.0.0.1" },
		func(c *mediaConfig) { c.Servers[1].IPv4 = "10.0.0.2" },
		func(c *mediaConfig) { c.Versions = []string{"unknown"} },
		func(c *mediaConfig) { c.Key = c.Key[:8] },
		func(c *mediaConfig) { c.Custom = "invalid" },
	} {
		m, d, c := ntgFixture(t)
		modify(&c)
		if d.Start(c, func(mediaEvent) {}) == nil || slices.Contains(m.log, "instance_create") {
			t.Fatal("unsafe startup")
		}
		d.Close()
	}
	var args ntgArgs
	defer args.release()
	relays := args.relays([]mediaServer{{IPv6: "2001:db8::1", Port: 443, PeerTag: make([]byte, 16), TCP: true}})
	if len(relays) != 1 || relays[0].tagLen != 16 || !relays[0].tcp {
		t.Fatal("missing Telegram reflector")
	}
}

func TestNTGFailureReleasesCapture(t *testing.T) {
	for _, step := range []string{"on_connection_change_callback", "create_p2p_call", "skip_exchange", "set_stream_sources", "connect_p2p"} {
		m, d, c := ntgFixture(t)
		m.fail = step
		if d.Start(c, func(mediaEvent) {}) == nil || m.log[len(m.log)-1] != "instance_destroy" ||
			d.handle != 0 || d.events != nil || d.created {
			t.Fatalf("capture survived %s", step)
		}
		d.Close()
	}
}

func TestNTGCallbackIsolationAndSignalOwnership(t *testing.T) {
	var events []mediaEvent
	e := newNTGEvents(905, 52, func(value mediaEvent) { events = append(events, value) })
	defer e.detach()
	ntgConnection(905, 52, 1, e.token)
	data := []byte{1, 2, 3}
	ntgSignaling(905, 52, &data[0], 3, e.token)
	clear(data)
	ntgConnection(904, 52, 2, e.token)
	ntgConnection(905, 51, 2, e.token)
	ntgConnection(905, 52, 1<<32, e.token)
	if len(events) != 2 || events[0].State != "connected" || !slices.Equal(events[1].Signal, []byte{1, 2, 3}) {
		t.Fatal("cross-call or unowned event")
	}
	e.detach()
	ntgConnection(905, 52, 2, e.token)
	if len(events) != 2 {
		t.Fatal("late callback")
	}
}

func TestNTGCallbackABIWithMockPeer(t *testing.T) {
	// Exercise the real Go Windows callback thunks with a synthetic caller.
	// Neither the NTgCalls DLL nor a real output window is involved.
	var events []mediaEvent
	e := newNTGEvents(905, 52, func(v mediaEvent) { events = append(events, v) })
	defer e.detach()
	cb := ntgCallbacks()
	var args ntgArgs
	defer args.release()
	data := make([]byte, 6)
	data[0] = 9
	addr := ntgPin(&args, &data[0])
	samples := make([]byte, pcmBytes/2)
	samples[0] = 4
	ntgPin(&args, &samples[0])
	frame := ntgPin(&args, &ntgFrame{size: uintptr(len(samples)), data: &samples[0]})
	syscall.SyscallN(cb[0], e.handle, 52, 1, e.token)
	syscall.SyscallN(cb[1], e.handle, 52, addr, 6, e.token)
	syscall.SyscallN(cb[2], e.handle, 52, ntgPlayback, 2, frame, 1, e.token)
	syscall.SyscallN(cb[3], e.handle, 52, 1, 2, e.token)
	if len(e.buffer) != 0 || len(events) != 2 {
		t.Fatal("camera callbacks should never reach the audio path")
	}
	syscall.SyscallN(cb[2], e.handle, 52, ntgPlayback, 0, frame, 1, e.token)
	syscall.SyscallN(cb[3], e.handle, 52, 0, 0, e.token)
	if len(events) != 3 || events[0].State != "connected" || !slices.Equal(events[1].Signal, data) ||
		events[2].State != "failed" || !slices.Equal(e.buffer, samples) {
		t.Fatal("native callback ABI mismatch")
	}
}
