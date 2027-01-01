//go:build (darwin && arm64) || (linux && (amd64 || arm64))

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
	"time"
	"unsafe"
)

func TestPOSIXTDJSONBoundary(t *testing.T) {
	msg := []byte(`{"@type":"mock"}`)
	wire := append(bytes.Clone(msg), 0)
	check := func(p *byte) {
		if !bytes.Equal(unsafe.Slice(p, len(wire)), wire) {
			t.Fatal("missing terminator or modified JSON")
		}
	}
	lib := native{
		create: func() int32 { return 73 },
		send: func(id int32, query *byte) {
			if id != 73 {
				t.Fatal("client changed")
			}
			check(query)
		},
		execute: func(query *byte) *byte {
			check(query)
			return &wire[0]
		},
		receive: func(seconds float64) *byte {
			if seconds != 0.25 {
				t.Fatal("invalid timeout")
			}
			return nil
		},
		strnlen: func(p *byte, bound uintptr) uintptr {
			if bound != (12<<20)+1 {
				t.Fatal("unbounded read")
			}
			return uintptr(len(msg))
		},
	}
	lib.Send(lib.Create(), msg)
	result := lib.Execute(string(msg))
	clear(wire)
	if !bytes.Equal(result, msg) || lib.Receive(250*time.Millisecond) != nil {
		t.Fatal("missing copy or wrong empty response")
	}
	lib.strnlen = func(_ *byte, bound uintptr) uintptr { return bound }
	if data := lib.copyResponse(&wire[0]); data == nil || len(data) != 0 {
		t.Fatal("oversized response accepted")
	}
}

func TestPOSIXWorkspaceAndLibraryIdentity(t *testing.T) {
	work, err := newWorkspace()
	if err != nil {
		t.Fatal(err)
	}
	defer work.remove()
	if work.info.Mode().Perm() != 0700 {
		t.Fatal("workspace is not private")
	}
	path := filepath.Join(work.path, "fixture")
	if os.WriteFile(path, []byte("fixture"), 0600) != nil || !trustedLibraryPath(path, false) {
		t.Fatal("owned file rejected")
	}
	if os.Chmod(path, 0666) != nil || trustedLibraryPath(path, false) {
		t.Fatal("writable file accepted")
	}
	link := filepath.Join(work.path, tdJSONName)
	if os.Chmod(path, 0600) != nil || os.Symlink(path, link) != nil {
		t.Fatal("cannot create symlink fixture")
	}
	defer os.Remove(link)
	if trustedLibraryPath(link, false) {
		t.Fatal("symlink accepted")
	}
}
