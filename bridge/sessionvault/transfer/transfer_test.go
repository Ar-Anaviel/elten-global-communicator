package transfer

import (
	"os"
	"path/filepath"
	"testing"
)

func TestTransfer(t *testing.T) {
	for _, key := range []string{"TMPDIR", "TMP", "TEMP"} {
		t.Setenv(key, t.TempDir())
	}
	const id = "0123456789abcdef0123456789abcdef"
	if !Valid(id) || Valid("") || Valid(id[:31]+"/") || Valid(id+"0") {
		t.Fatal("identifier handling")
	}
	if _, err := Create(id); err == nil {
		t.Fatal("accepted missing transfer")
	}
	dir := filepath.Join(os.TempDir(), "egk-transfer-"+id)
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	f, err := Create(id)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = f.WriteString("example"); err != nil {
		t.Fatal(err)
	}
	f.Close()
	if _, err = Create(id); err == nil {
		t.Fatal("overwrote a file")
	}
	f, err = Open(id)
	if err != nil {
		t.Fatal(err)
	}
	f.Close()
	if err = os.Remove(filepath.Join(dir, "payload")); err != nil {
		t.Fatal(err)
	}
	if os.Symlink("../other", filepath.Join(dir, "payload")) == nil {
		if _, err = Open(id); err == nil {
			t.Fatal("accepted symlink")
		}
	}
}
