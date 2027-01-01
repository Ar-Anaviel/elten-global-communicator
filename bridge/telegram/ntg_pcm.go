//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"encoding/binary"
	"runtime"
	"time"
	"unsafe"
)

// NTgCalls expects 10 ms s16le at the requested rate. Elten exchanges
// 20 ms frames. One callback contains all speakers for the same 10 ms.
func (e *ntgEvents) receivePCM(frames []ntgFrame) {
	mixed := len(frames) > 1
	var samples [pcmBytes / 4]int32
	var data []byte
	for _, frame := range frames {
		if frame.data == nil || frame.size != pcmBytes/2 {
			continue
		}
		data = unsafe.Slice(frame.data, frame.size)
		if mixed {
			for i := range samples {
				samples[i] += int32(int16(binary.LittleEndian.Uint16(data[2*i:])))
			}
		}
	}
	if data == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return
	}
	if e.buffer == nil {
		e.buffer = make([]byte, 0, pcmBytes*3)
	}
	if len(e.buffer) == cap(e.buffer) {
		copy(e.buffer, e.buffer[pcmBytes/2:])
		e.buffer = e.buffer[:len(e.buffer)-pcmBytes/2]
	}
	if !mixed {
		e.buffer = append(e.buffer, data...)
		return
	}
	for _, sample := range samples {
		e.buffer = binary.LittleEndian.AppendUint16(e.buffer, uint16(max(-32768, min(32767, sample))))
	}
	clear(samples[:])
}

var ntgClock = time.Now()

func (d *ntgDriver) Audio(pcm []byte) ([]byte, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.created || d.closed || pcm != nil && len(pcm) != pcmBytes {
		return nil, errNTG
	}
	if d.broadcast {
		return d.events.takeAudio(), nil
	}
	// No microphone buffer means local mute. A silent track keeps the
	// conference alive without opening a device.
	if pcm == nil {
		pcm = make([]byte, pcmBytes)
	}
	var args ntgArgs
	defer args.release()
	buf := ntgPin(&args, &pcm[0])
	timestamp := uintptr(time.Since(ntgClock).Milliseconds() + 10)
	for i := 0; i < 2; i++ {
		addr := buf + uintptr(i*pcmBytes/2)
		ts := timestamp + uintptr(i*10)
		var result uintptr
		// ntg_frame_data is a pair of integer words. Windows x64 passes a
		// pointer, AAPCS64 uses two registers and System V spills both words.
		switch {
		case runtime.GOARCH == "arm64":
			result = d.call("send_external_frame", d.handle, uintptr(d.peer), 0, addr, pcmBytes/2, ts, 0)
		case runtime.GOOS == "windows":
			var tmp [32]byte
			base := ntgPin(&args, &tmp[0])
			offset := -base & 15
			*(*uintptr)(unsafe.Pointer(&tmp[offset])) = ts
			result = d.call("send_external_frame", d.handle, uintptr(d.peer), 0, addr, pcmBytes/2, base+offset)
		default:
			result = d.call("send_external_frame", d.handle, uintptr(d.peer), 0, addr, pcmBytes/2, 0, ts, 0)
		}
		if !ntgOK(result) {
			return nil, errNTG
		}
	}
	return d.events.takeAudio(), nil
}

func (e *ntgEvents) takeAudio() []byte {
	e.mu.Lock()
	defer e.mu.Unlock()
	if len(e.buffer) < pcmBytes {
		return nil
	}
	frame := append([]byte(nil), e.buffer[:pcmBytes]...)
	n := copy(e.buffer, e.buffer[pcmBytes:])
	clear(e.buffer[n:])
	e.buffer = e.buffer[:n]
	return frame
}
