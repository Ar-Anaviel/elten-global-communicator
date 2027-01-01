//go:build amd64 || arm64

package main

import (
	"crypto/sha256"
	"encoding/binary"
	"io"
	"os"
	"syscall"

	"golang.org/x/sys/windows"
)

// NTgCalls 3.0.7. Never advertise media for an unpinned build.
var ntgPCMSupported = validNTGPin(ntgDLLHash)

func validNTGPin(pin string) bool {
	if len(pin) != 2*sha256.Size {
		return false
	}
	for _, c := range pin {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// Check the PE signature, native machine, DLL flag and PE32+ magic using
// the same locked handle as the digest. ARM64EC and x64 are not ARM64.
func nativeNTGDLL(file io.ReaderAt) bool {
	var dos [64]byte
	if _, err := file.ReadAt(dos[:], 0); err != nil || string(dos[:2]) != "MZ" {
		return false
	}
	offset := int64(binary.LittleEndian.Uint32(dos[60:]))
	var header [26]byte
	if _, err := file.ReadAt(header[:], offset); err != nil || offset < int64(len(dos)) {
		return false
	}
	return string(header[:4]) == "PE\x00\x00" && binary.LittleEndian.Uint16(header[4:]) == ntgMachine &&
		binary.LittleEndian.Uint16(header[22:])&0x2000 != 0 && binary.LittleEndian.Uint16(header[24:]) == 0x20b
}

func ntgPlatformLibrary() (string, string) { return "ntgcalls.dll", ntgDLLHash }

func trustedLibraryPath(path string, directory bool) bool { return ordinaryPath(path, directory) }

func nativeNTGLoader() ntgLoader {
	return ntgLoader{
		open: openNTGNative,
		symbol: func(h uintptr, name string) (uintptr, error) {
			return windows.GetProcAddress(windows.Handle(h), name)
		},
		close: func(h uintptr) { _ = windows.FreeLibrary(windows.Handle(h)) },
		call: func(addr uintptr, args ...uintptr) uintptr {
			result, _, _ := syscall.SyscallN(addr, args...)
			return result
		},
	}
}

func openNTGNative(path, expected string) (uintptr, error) {
	// Deny writes and replacements between validation and LoadLibraryEx.
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, errLibrary
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ,
		nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return 0, errLibrary
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	if !nativeNTGDLL(f) || !matchesNTGPin(f, expected) {
		return 0, errLibrary
	}
	dll, err := windows.LoadLibraryEx(path, 0, windows.LOAD_LIBRARY_SEARCH_SYSTEM32)
	if err != nil {
		return 0, errLibrary
	}
	return uintptr(dll), nil
}
