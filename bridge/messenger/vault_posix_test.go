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

func TestMessengerPOSIXVault(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	profile := strings.Repeat("a", 64)
	store := vaulttest.New(t, "EltenGlobalCommunicator.Messenger.v1", profile)
	open := func() *messengerVault {
		v, err := openVaultAt(base, profile, true)
		if err != nil {
			t.Fatal(err)
		}
		v.keychain = store.Run
		return v
	}
	v := open()
	if _, err = openVaultAt(base, profile, true); err != errVaultBusy {
		t.Fatal("second lock")
	}
	data := []byte("synthetic message")
	if err = v.save(data); err != nil {
		t.Fatal(err)
	}
	if err = v.save(data); err != nil {
		t.Fatal(err)
	}
	key := v.key
	v.close()
	if len(key) != 32 || !bytes.Equal(key, make([]byte, len(key))) {
		t.Fatal("key retained after closing")
	}
	v = open()
	defer v.close()
	store.Locked = true
	if _, err := v.load(); err == nil || v.destroyKey() == nil || !store.HasKey() {
		t.Fatal("locked store accepted")
	}
	store.Locked = false
	if got, err := v.load(); err != nil || !bytes.Equal(got, data) {
		t.Fatal("restore", err)
	}
	path := filepath.Join(base, "Messenger", profile, vaultName)
	if err = os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err = v.load(); err == nil {
		t.Fatal("world-readable record")
	}
	if err = v.save(data); err == nil {
		t.Fatal("replaced insecure file")
	}
	if err = os.Chmod(path, 0600); err != nil {
		t.Fatal(err)
	}
	if err = v.destroyKey(); err != nil || store.HasKey() {
		t.Fatal("key not removed")
	}
}
