package main

import (
	"encoding/json"
	"math"
	"syscall"
	"time"
)

func receiveAdapterAddr() uintptr

func (d *native) Receive(timeout time.Duration) json.RawMessage {
	ptr, _, _ := syscall.SyscallN(receiveAdapterAddr(), d.receive, uintptr(math.Float64bits(timeout.Seconds())))
	return copyResponse(ptr)
}
