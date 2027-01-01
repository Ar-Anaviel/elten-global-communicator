//go:build (darwin && arm64) || (linux && (amd64 || arm64))

package main

import (
	"os"
	"runtime"
	"sync"

	"github.com/ebitengine/purego"
)

const ntgPCMSupported = true

var ntgCallbacks = sync.OnceValue(func() [4]uintptr {
	// All audio callbacks use word-sized arguments on these platforms,
	// including the two 32-bit enums in ntg_connection_info.
	return [4]uintptr{
		purego.NewCallback(ntgConnection), purego.NewCallback(ntgSignaling),
		purego.NewCallback(ntgFrames), purego.NewCallback(ntgStreamEnd),
	}
})

var ntgBroadcastCallback = sync.OnceValue(func() uintptr {
	return purego.NewCallback(ntgPart)
})

func ntgPlatformLibrary() (string, string) {
	name, expected := "libntgcalls.so", "8e56eb9c49af9d73202ceb954db4cf642f8a0ae5cca70f016237c2b227edcf56"
	if runtime.GOOS == "darwin" {
		name, expected = "libntgcalls.dylib", "50e57e657fd97bf2f58fe3ef42b28db8e3192a15d82f641af7c1712f6f386391"
	} else if runtime.GOARCH == "arm64" {
		expected = "418e5ae805a6a2fd8775c6b36d44f99bc8b4484af57d7b169a82218e2fabb86c"
	}
	return name, expected
}

func nativeNTGLoader() ntgLoader {
	return ntgLoader{
		open:   openNTGNative,
		symbol: purego.Dlsym,
		close:  func(h uintptr) { _ = purego.Dlclose(h) },
		call: func(addr uintptr, args ...uintptr) uintptr {
			result, _, _ := purego.SyscallN(addr, args...)
			return result
		},
	}
}

func openNTGNative(path, expected string) (uintptr, error) {
	file, err := os.Open(path)
	if err != nil {
		return 0, errLibrary
	}
	defer file.Close()
	if !matchesNTGPin(file, expected) {
		return 0, errLibrary
	}
	original, err := file.Stat()
	current, statErr := os.Lstat(path)
	if err != nil || statErr != nil || !os.SameFile(original, current) {
		return 0, errLibrary
	}
	handle, err := purego.Dlopen(path, purego.RTLD_NOW|purego.RTLD_LOCAL)
	if err != nil || handle == 0 {
		return 0, errLibrary
	}
	return handle, nil
}
