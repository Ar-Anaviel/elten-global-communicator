//go:build amd64 || arm64

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestLinuxPrivateTempAndInvalidPaths(t *testing.T) {
	root := t.TempDir()
	temp := filepath.Join(root, "Pliki tymczasowe żółć")
	if err := os.Mkdir(temp, 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TMPDIR", temp)
	work, err := newWorkspace()
	if err != nil {
		t.Fatal(err)
	}
	if filepath.Dir(work.path) != temp || work.info.Mode().Perm() != 0700 {
		t.Error("not a private workspace in TMPDIR")
	}
	if err := work.remove(); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "linked")
	if err := os.Symlink(temp, link); err != nil {
		t.Fatal(err)
	}
	shared := filepath.Join(root, "shared")
	if err := os.Mkdir(shared, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(shared, 0777); err != nil {
		t.Fatal(err)
	}
	for _, invalid := range []string{"relative", filepath.Join(root, "missing"), link, shared} {
		t.Setenv("TMPDIR", invalid)
		if _, err := tempDirectory(); err != errDirectory {
			t.Errorf("invalid TMPDIR accepted: %s", invalid)
		}
	}
}

func TestLinuxSystemTemp(t *testing.T) {
	t.Setenv("TMPDIR", "")
	if temp, err := tempDirectory(); err != nil || temp != "/tmp" {
		t.Fatal("expected system temp directory with root ownership and sticky bit")
	}
}
