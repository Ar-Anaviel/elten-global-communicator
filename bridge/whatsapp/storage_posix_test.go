//go:build darwin || linux

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"egc.local/sessionvault/vaulttest"
)

func TestPOSIXVaultFilesystem(t *testing.T) {
	// macOS often puts TMPDIR under the /var symlink. Resolve that test
	// fixture first. Production storage rejects symlinks in the base path.
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	profile := strings.Repeat("a", 64)
	store := vaulttest.New(t, "EltenGlobalCommunicator.WhatsApp.v1", profile)
	opened := func() *vault {
		v, reason := openVault(root, profile)
		if reason != "" {
			t.Fatal(reason)
		}
		v.lock.run = store.Run
		t.Cleanup(v.close)
		return v
	}
	v := opened()
	if _, reason := openVault(root, profile); reason != "busy" {
		t.Fatal("simultaneous access to profile")
	}
	plain := []byte("offline synthetic payload")
	data, err := v.crypt(plain, true)
	if err != nil || v.commit(data, false) != nil || v.commit([]byte("unexpected"), false) == nil {
		t.Fatal("initial write or no-replace guard")
	}
	got, err := os.ReadFile(v.path)
	if err != nil || !bytes.Equal(got, data) {
		t.Fatal("initial data lost")
	}
	key := v.lock.key
	v.close()
	if len(key) != 32 || !bytes.Equal(key, make([]byte, len(key))) {
		t.Fatal("key retained after closing")
	}
	v = opened()
	store.Locked = true
	if _, err := v.crypt(got, false); err == nil || v.forget() == nil || !store.HasKey() {
		t.Fatal("locked store accepted")
	}
	store.Locked = false
	restored, err := v.crypt(got, false)
	if err != nil || !bytes.Equal(restored, plain) {
		t.Fatal("restore")
	}
	if err = os.Chmod(v.path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err = v.openSealed(); err == nil || v.commit(data, true) == nil {
		t.Fatal("permissive file accepted")
	}
	if err = os.Chmod(v.path, 0600); err != nil {
		t.Fatal(err)
	}
	if err = os.Symlink(v.path, v.historyPath()); err != nil {
		t.Fatal(err)
	}
	if v.forget() == nil || !store.HasKey() {
		t.Fatal("followed symlink or deleted key prematurely")
	}
	if err = os.Remove(v.historyPath()); err != nil {
		t.Fatal(err)
	}
	if v.commit(data, true) != nil || v.forget() != nil || store.HasKey() {
		t.Fatal("update or forget")
	}
	if _, err = os.Stat(v.path); !os.IsNotExist(err) {
		t.Fatal("orphaned session")
	}
}
