//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"sync"
	"sync/atomic"
	"unsafe"
)

const ntgMaxSignal = 64 << 10

// NewCallback entries live for the process lifetime. Allocate them once and
// route by a per-call cookie, never by a pointer into the Go heap. A late
// callback must not reach a new call with the same peer or recycled handle.
var ntgNextToken atomic.Uintptr
var ntgListeners sync.Map

type ntgEvents struct {
	buffer        []byte
	mu            sync.Mutex
	handle, token uintptr
	peer          int64
	emit          func(mediaEvent)
	closed        bool
}

func newNTGEvents(handle uintptr, peer int64, emit func(mediaEvent)) *ntgEvents {
	e := &ntgEvents{handle: handle, token: ntgNextToken.Add(1), peer: peer, emit: emit}
	ntgListeners.Store(e.token, e)
	return e
}

func (e *ntgEvents) register(call ntgCall) bool {
	cb := ntgCallbacks()
	return ntgOK(call("on_connection_change_callback", e.handle, cb[0], e.token)) &&
		ntgOK(call("on_signaling_data_callback", e.handle, cb[1], e.token)) &&
		ntgOK(call("on_stream_end_callback", e.handle, cb[3], e.token)) &&
		ntgOK(call("on_frames_callback", e.handle, cb[2], e.token))
}

// We never use file sources. An unexpected EOF on a live capture means
// the device is no longer available. Let the server tear down the call.
func ntgStreamEnd(handle, peer, kind, device, token uintptr) uintptr {
	if e := ntgListener(handle, peer, token); e != nil {
		e.mu.Lock()
		defer e.mu.Unlock()
		if !e.closed && uint32(kind) == 0 && uint32(device) == 0 {
			e.emit(mediaEvent{State: "failed"})
		}
	}
	return 0
}

func (e *ntgEvents) detach() {
	ntgListeners.Delete(e.token)
	e.mu.Lock()
	e.closed = true
	clear(e.buffer)
	e.buffer = nil
	e.mu.Unlock()
}

func ntgListener(handle, peer, token uintptr) *ntgEvents {
	v, ok := ntgListeners.Load(token)
	if !ok {
		return nil
	}
	e := v.(*ntgEvents)
	if e.handle != handle || e.peer != int64(peer) {
		return nil
	}
	return e
}

// ntg_connection_info contains two 32-bit enums. Microsoft x64 passes the
// eight-byte value in one integer register. Ignore presentation events.
func ntgConnection(handle, peer, info, token uintptr) uintptr {
	if e := ntgListener(handle, peer, token); e != nil && info>>32 == 0 {
		e.mu.Lock()
		defer e.mu.Unlock()
		states := [...]string{"connecting", "connected", "failed", "failed", "ended"}
		if !e.closed && info < uintptr(len(states)) {
			e.emit(mediaEvent{State: states[info]})
		}
	}
	return 0
}

func ntgSignaling(handle, peer uintptr, data *byte, n, token uintptr) uintptr {
	if e := ntgListener(handle, peer, token); e != nil {
		e.mu.Lock()
		defer e.mu.Unlock()
		if !e.closed {
			if data == nil || n == 0 || n > ntgMaxSignal {
				e.emit(mediaEvent{State: "failed"})
			} else {
				// The native buffer expires as soon as the callback returns.
				e.emit(mediaEvent{Signal: append([]byte(nil), unsafe.Slice(data, n)...)})
			}
		}
	}
	return 0
}

func ntgFrames(handle, peer, mode, device uintptr, frames *ntgFrame, n, token uintptr) uintptr {
	e := ntgListener(handle, peer, token)
	if e != nil && uint32(mode) == ntgPlayback && uint32(device) == 0 && frames != nil &&
		(n == 1 || e.peer < 0 && n > 1 && n <= 256) {
		e.receivePCM(unsafe.Slice(frames, n))
	}
	return 0
}
