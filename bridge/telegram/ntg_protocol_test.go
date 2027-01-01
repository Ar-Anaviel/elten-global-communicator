//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"os"
	"testing"
	"unsafe"
)

// Opt-in check of the shipped library's exports and static protocol description.
// No engine instance, device enumeration, media source or TDLib client.
func TestNTGProtocolOffline(t *testing.T) {
	dir := os.Getenv("EGC_TEST_NTG_PROTOCOL_DIR")
	if dir == "" {
		t.Skip("no local NTgCalls folder requested")
	}
	engine, err := newMediaEngine(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	p, err := engine.Protocol()
	if err != nil || p.MinLayer != 92 || p.MaxLayer != 92 || p.UDP || !p.Reflector || len(p.Versions) == 0 {
		t.Fatal("incompatible static protocol description", err)
	}
	t.Logf("offline protocol %d..%d, versions %v", p.MinLayer, p.MaxLayer, p.Versions)
}

func TestNTGPlatformABI(t *testing.T) {
	// 64-bit layout of the generated NTgCalls 3.0.7 header.
	if unsafe.Sizeof(ntgProtocol{}) != 32 || unsafe.Offsetof(ntgProtocol{}.versions) != 16 ||
		unsafe.Sizeof(ntgServer{}) != 72 || unsafe.Offsetof(ntgServer{}.port) != 24 ||
		unsafe.Offsetof(ntgServer{}.user) != 32 || unsafe.Offsetof(ntgServer{}.turn) != 48 ||
		unsafe.Offsetof(ntgServer{}.tag) != 56 || unsafe.Sizeof(ntgAudio{}) != 32 ||
		unsafe.Offsetof(ntgAudio{}.input) != 16 || unsafe.Sizeof(ntgMedia{}) != 32 ||
		unsafe.Offsetof(ntgMedia{}.reserved) != 16 || unsafe.Sizeof(ntgFrame{}) != 40 || unsafe.Offsetof(ntgFrame{}.rotation) != 32 ||
		unsafe.Offsetof(ntgFrame{}.width) != 36 {
		t.Fatal("ntgcalls.h layout changed")
	}
}
