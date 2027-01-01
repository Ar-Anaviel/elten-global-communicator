//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"sync"
)

// Keep NTgCalls resident for the lifetime of the bridge.
var ntgLibrary struct {
	sync.Mutex
	path string
	call ntgCall
}

type ntgLoader struct {
	open   func(path, pin string) (uintptr, error)
	symbol func(handle uintptr, name string) (uintptr, error)
	close  func(handle uintptr)
	call   func(addr uintptr, args ...uintptr) uintptr
}

func matchesNTGPin(file *os.File, expected string) bool {
	digest := sha256.New()
	_, err := io.Copy(digest, file)
	return err == nil && hex.EncodeToString(digest.Sum(nil)) == expected
}

// The hello probe does not load NTgCalls.
func newMediaEngine(dir string) (mediaEngine, error) {
	name, pin := ntgPlatformLibrary()
	path := filepath.Join(dir, name)
	if !ntgPCMSupported || !trustedLibraryPath(dir, true) || !trustedLibraryPath(path, false) {
		return nil, errLibrary
	}
	ntgLibrary.Lock()
	defer ntgLibrary.Unlock()
	if ntgLibrary.call == nil {
		call, err := nativeNTGLoader().bind(path, pin)
		if err != nil {
			return nil, err
		}
		ntgLibrary.path, ntgLibrary.call = path, call
	}
	if ntgLibrary.path != path {
		return nil, errLibrary
	}
	return &ntgDriver{call: ntgLibrary.call}, nil
}

func (l ntgLoader) bind(path, pin string) (ntgCall, error) {
	handle, err := l.open(path, pin)
	if err != nil || handle == 0 {
		return nil, errLibrary
	}
	symbols := make(map[string]uintptr, len(ntgSymbols))
	for _, name := range ntgSymbols {
		addr, err := l.symbol(handle, "ntg_"+name)
		if err != nil || addr == 0 {
			l.close(handle)
			return nil, errLibrary
		}
		symbols[name] = addr
	}
	return func(name string, args ...uintptr) uintptr {
		address := symbols[name]
		if address == 0 {
			return ^uintptr(0)
		}
		return l.call(address, args...)
	}, nil
}
