//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"runtime"
	"unsafe"
)

var ntgSymbols = []string{
	"get_protocol", "protocol_free", "instance_create", "instance_destroy",
	"create_call", "string_free", "connect",
	"on_request_broadcast_part_callback", "send_broadcast_part",
	"create_p2p_call", "skip_exchange", "connect_p2p", "set_stream_sources",
	"mute", "unmute", "stop",
	"on_connection_change_callback", "on_signaling_data_callback",
	"on_frames_callback", "send_signaling_data",
	"on_stream_end_callback", "send_external_frame",
}

type ntgProtocol struct {
	min, max       int32
	udp, reflector bool
	versions       **byte
	count          uintptr
}

type ntgServer struct {
	id              uint64
	ipv4, ipv6      *byte
	port            uint16
	user, password  *byte
	turn, stun, tcp bool
	tag             *byte
	tagLen          uintptr
}

type ntgAudio struct {
	source, rate uint32
	channels     uint8
	input        *byte
	keepOpen     bool
}

// NTgCalls 3.0.7 passes four pointers by value. The last two slots must
// remain null for both playback and capture.
type ntgMedia struct {
	mic, speaker *ntgAudio
	reserved     [2]uintptr
}

type ntgFrame struct {
	ssrc          int64
	data          *byte
	size          uintptr
	timestamp     int64
	rotation      uint32
	width, height uint16
}

const (
	ntgExternal = 6
	ntgCapture  = 0
	ntgPlayback = 1
)

type ntgCall func(string, ...uintptr) uintptr

// Native methods synchronously copy their inputs. Pin nested buffers for the
// duration of each call, then erase our scratch copies of signalling data.
type ntgArgs struct {
	pins runtime.Pinner
	buf  [][]byte
}

func ntgPin[T any](a *ntgArgs, p *T) uintptr {
	a.pins.Pin(p)
	return uintptr(unsafe.Pointer(p))
}

func (a *ntgArgs) text(s string) *byte {
	data := make([]byte, len(s)+1)
	copy(data, s)
	a.buf = append(a.buf, data)
	a.pins.Pin(&data[0])
	return &data[0]
}

func (a *ntgArgs) release() {
	for _, b := range a.buf {
		clear(b)
	}
	a.pins.Unpin()
}

func ntgOK(result uintptr) bool {
	return int32(result) == 0
}

func ntgString(p *byte, limit int) string {
	if p != nil {
		for i := 0; i <= limit; i++ {
			if *(*byte)(unsafe.Add(unsafe.Pointer(p), i)) == 0 {
				return string(unsafe.Slice(p, i))
			}
		}
	}
	return ""
}
