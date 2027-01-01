package main

import (
	"bytes"
	"os"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func waitingPairingDevice(t *testing.T, v *vault) *session {
	t.Helper()
	s := testLinkedDevice(t)
	s.mu.Lock()
	s.phase = "waiting"
	s.account = ""
	s.mu.Unlock()
	s.vault = v
	return s
}

func TestPairSuccessSavesBeforeFirstConnection(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("a", 64)
	v := testVault(t, root, profile)
	s := waitingPairingDevice(t, v)
	srv := &server{active: s, localAppData: root}
	jid := s.client.Store.GetJID()
	key := *s.client.Store.NoiseKey.Priv
	s.event(&events.PairSuccess{ID: jid})
	sealed, err := os.ReadFile(v.path)
	if err != nil || len(sealed) == 0 || bytes.Contains(sealed, key[:]) {
		t.Fatal("pairing did not immediately seal the device", err)
	}
	if s.status() != "waiting" || s.client.IsConnected() {
		t.Fatal("pairing alone marked the client connected")
	}
	if got := srv.execute(request{Op: "status"}); got["ok"] != true || got["saved"] != true || got["state"] != "waiting" {
		t.Fatal(got)
	}
	s.event(&events.PairSuccess{ID: jid})
	if again, err := os.ReadFile(v.path); err != nil || !bytes.Equal(again, sealed) {
		t.Fatal("duplicate pairing changed the saved device", err)
	}
	s.event(&events.Disconnected{})
	if got := srv.execute(request{Op: "status"}); got["state"] != "offline" || got["saved"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "close"}); got["ok"] != true || srv.active != nil {
		t.Fatal(got)
	}
	reopened := testVault(t, root, profile)
	data, err := reopened.read()
	if err != nil {
		t.Fatal(err)
	}
	defer clear(data)
	restored, err := openSession(data)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		restored.client.Store.ID = nil
		restored.close()
	}()
	if restored.client.IsConnected() || restored.client.Store.GetJID() != jid || *restored.client.Store.NoiseKey.Priv != key {
		t.Fatal("offline restore did not recover the paired device")
	}
}

func TestPairingRequiresMatchingDeviceConfirmation(t *testing.T) {
	for _, name := range []string{"waiting", "empty", "another device", "another account"} {
		t.Run(name, func(t *testing.T) {
			v := testVault(t, t.TempDir(), strings.Repeat("b", 64))
			s := waitingPairingDevice(t, v)
			id := s.client.Store.GetJID()
			switch name {
			case "empty":
				id = types.EmptyJID
			case "another device":
				id.Device++
			case "another account":
				id.User = "9002"
			}
			if name != "waiting" {
				s.event(&events.PairSuccess{ID: id})
			}
			srv := &server{active: s}
			if got := srv.execute(request{Op: "status"}); got["saved"] == true {
				t.Fatal("unconfirmed pairing reported as saved")
			}
			if saved, err := v.exists(); err != nil || saved {
				t.Fatal("unconfirmed pairing persisted", err)
			}
			s.client.Store.ID = nil
			if !s.close() {
				t.Fatal("failed to close a pending pairing")
			}
			if saved, err := v.exists(); err != nil || saved {
				t.Fatal("close persisted an unconfirmed pairing", err)
			}
		})
	}
}

func TestPairSuccessCannotReplaceExistingDevice(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("c", 64)
	original := testVault(t, root, profile)
	other := testLinkedDevice(t)
	if err := original.save(other.db, false); err != nil {
		t.Fatal(err)
	}
	sealed, err := os.ReadFile(original.path)
	if err != nil {
		t.Fatal(err)
	}
	original.close()
	v := testVault(t, root, profile)
	s := waitingPairingDevice(t, v)
	s.event(&events.PairSuccess{ID: s.client.Store.GetJID()})
	srv := &server{active: s}
	if got := srv.execute(request{Op: "status"}); got["saved"] == true {
		t.Fatal("existing file was mistaken for a newly saved session")
	}
	s.client.Store.ID = nil
	s.close()
	if current, err := os.ReadFile(v.path); err != nil || !bytes.Equal(current, sealed) {
		t.Fatal("pairing replaced a previous device", err)
	}
}

func TestPairingRecoveryWindow(t *testing.T) {
	s := waitingPairingDevice(t, testVault(t, t.TempDir(), strings.Repeat("d", 64)))
	srv := &server{active: s}
	if got := srv.execute(request{Op: "reconnect"}); got["error"] != "busy" {
		t.Fatal("attempted reconnect without confirmation", got)
	}
	s.event(&events.Disconnected{})
	s.event(&events.PairSuccess{ID: s.client.Store.GetJID()})
	if !s.saved() || s.status() != "offline" {
		t.Fatal("lost late pairing confirmation")
	}
	if got := srv.execute(request{Op: "reconnect", Phone: "12025550143"}); got["error"] != "format" {
		t.Fatal("unexpected reconnect payload accepted")
	}
	if got := srv.execute(request{Op: "status"}); got["retry"] != false {
		t.Fatal("no grace period for library reconnect")
	}
	s.retryAt = time.Now().Add(-time.Second)
	if got := srv.execute(request{Op: "status"}); got["retry"] != true {
		t.Fatal("missing reconnect after grace period")
	}
	s.retries = 2
	if got := srv.execute(request{Op: "reconnect"}); got["error"] != "busy" {
		t.Fatal("retry limit not enforced")
	}
	s.retries = 0
	s.event(&events.Connected{})
	if got := srv.execute(request{Op: "status"}); got["retry"] != false || got["state"] != "ready" {
		t.Fatal("reconnect offered after login")
	}
	if got := srv.execute(request{Op: "snapshot", Limit: 40}); got["ok"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "remember", Profile: s.vault.profile}); got["ok"] != true {
		t.Fatal(got)
	}
	if s.stopSaves == nil {
		t.Fatal("periodic saves not enabled")
	}
	if !s.close() {
		t.Fatal("close failed")
	}
}

func TestPairingIgnoresRevokedDevice(t *testing.T) {
	s := waitingPairingDevice(t, testVault(t, t.TempDir(), strings.Repeat("e", 64)))
	s.event(&events.LoggedOut{})
	s.event(&events.PairSuccess{ID: s.client.Store.GetJID()})
	if s.saved() || s.status() != "expired" {
		t.Fatal("late event revived revoked pairing")
	}
}
