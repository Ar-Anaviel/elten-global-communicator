//go:build amd64 || arm64

package main

import (
	"sync"
	"syscall"
)

var (
	ntgBroadcastCallback = sync.OnceValue(func() uintptr {
		// Microsoft x64 and ARM64 pass a 40-byte structure indirectly.
		return syscall.NewCallback(func(handle, peer uintptr, request *ntgSegmentRequest, token uintptr) uintptr {
			if request == nil {
				return 0
			}
			return ntgPart(handle, peer, *request, token)
		})
	})
	ntgCallbacks = sync.OnceValue(func() [4]uintptr {
		return [4]uintptr{
			syscall.NewCallback(ntgConnection),
			syscall.NewCallback(ntgSignaling),
			syscall.NewCallback(ntgFrames),
			syscall.NewCallback(ntgStreamEnd),
		}
	})
)
