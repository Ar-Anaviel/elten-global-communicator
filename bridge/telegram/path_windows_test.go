package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/windows"
)

func TestWindowsWorkspaceShortPath(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "Telegram temporary files żółć", "Temp")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	long, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	ptr, err := windows.UTF16PtrFromString(long)
	if err != nil {
		t.Fatal(err)
	}
	size, err := windows.GetShortPathName(ptr, nil, 0)
	if err != nil || size == 0 {
		t.Fatalf("short path size: %v", err)
	}
	buf := make([]uint16, size)
	n, err := windows.GetShortPathName(ptr, &buf[0], size)
	if err != nil || n == 0 || n >= size {
		t.Fatalf("short path: %v", err)
	}
	short := windows.UTF16ToString(buf[:n])
	if strings.EqualFold(short, long) {
		t.Skip("no 8.3 alias on this volume")
	}
	t.Setenv("TMP", short)
	t.Setenv("TEMP", short)
	s := server{lib: new(fakeLibrary)}
	if s.handle(request{Op: "check_workspace"})["ok"] != true {
		t.Fatal("workspace probe failed")
	}
	start := s.handle(request{Op: "start"})
	if start["client_id"] != int32(42) {
		t.Fatal("client did not start")
	}
	work := start["directory"].(string)
	if !strings.EqualFold(filepath.Dir(work), long) {
		t.Error("short TMP must expand to the original directory without falling back to LocalAppData")
	}
	if s.close()["ok"] != true {
		t.Fatal("close failed")
	}
	if _, err := os.Stat(work); !os.IsNotExist(err) {
		t.Fatal("workspace was not removed")
	}
}

func TestWindowsWorkspaceRejectsLinkedParent(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "actual")
	if err := os.MkdirAll(filepath.Join(target, "Temp"), 0700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "linked")
	if err := os.Symlink(target, link); err != nil {
		if os.IsPermission(err) || errors.Is(err, windows.ERROR_PRIVILEGE_NOT_HELD) {
			t.Skip("creating symlinks requires Windows Developer Mode or symlink privileges")
		}
		t.Fatal(err)
	}
	t.Setenv("TMP", filepath.Join(link, "Temp"))
	t.Setenv("TEMP", filepath.Join(link, "Temp"))
	if _, err := tempDirectory(); err != errDirectory {
		t.Fatal("linked ancestor was accepted")
	}
}

func TestWindowsWorkspace(t *testing.T) {
	root := t.TempDir()
	temp := filepath.Join(root, "Pliki tymczasowe żółć")
	if err := os.Mkdir(temp, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(root, "not-a-directory")
	if err := os.WriteFile(file, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	profile, err := windows.KnownFolderPath(windows.FOLDERID_LocalAppData, 0)
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct{ name, tmp, parent string }{
		{"normal", temp, temp},
		{"missing", filepath.Join(root, "missing"), profile},
		{"file", file, profile},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Setenv("TMP", test.tmp)
			t.Setenv("TEMP", test.tmp)
			t.Setenv("LOCALAPPDATA", file)
			work, err := newWorkspace()
			if err != nil {
				t.Fatal(err)
			}
			if filepath.Dir(work.path) != test.parent {
				t.Error("unexpected workspace location")
			}
			if err = work.remove(); err != nil {
				t.Fatal(err)
			}
			if _, err := os.Stat(work.path); !os.IsNotExist(err) {
				t.Fatal("workspace was not removed")
			}
			if err = checkWorkspace(); err != nil {
				t.Fatal(err)
			}
		})
	}
	if data, err := os.ReadFile(file); err != nil || string(data) != "keep" {
		t.Fatal("invalid temp path modified")
	}
	if _, err := os.Stat(filepath.Join(root, "missing")); !os.IsNotExist(err) {
		t.Fatal("invalid temp directory was created")
	}
}
