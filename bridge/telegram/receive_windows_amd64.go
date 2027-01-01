package main

import (
	"encoding/json"
	"math"
	"syscall"
	"time"
)

func (d *native) Receive(timeout time.Duration) json.RawMessage {
	ptr, _, _ := syscall.SyscallN(d.receive, uintptr(math.Float64bits(timeout.Seconds())))
	return copyResponse(ptr)
}
