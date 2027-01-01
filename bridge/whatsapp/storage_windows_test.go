package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func testVault(t *testing.T, root, profile string) *vault {
	t.Helper()
	v, reason := openVault(root, profile)
	if reason != "" {
		t.Fatalf("vault: %s", reason)
	}
	t.Cleanup(v.close)
	return v
}

func testLinkedDevice(t *testing.T) *session {
	t.Helper()
	s, err := newSession()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if !s.stopping.Load() {
			s.client.Store.ID = nil
			s.close()
		}
	})
	dev := s.client.Store
	dev.ID = &types.JID{User: "9001", Device: 42, Server: types.DefaultUserServer}
	dev.LID = types.NewJID("7001", types.HiddenUserServer)
	dev.Account = &waAdv.ADVSignedDeviceIdentity{
		Details:             []byte("only a synthetic test device"),
		AccountSignature:    make([]byte, 64),
		AccountSignatureKey: make([]byte, 32),
		DeviceSignature:     make([]byte, 64),
	}
	if err := dev.Save(context.Background()); err != nil {
		t.Fatal(err)
	}
	s.event(&events.Connected{})
	if s.status() != "ready" || s.client.IsConnected() {
		t.Fatal("synthetic device not offline and ready")
	}
	return s
}

func TestVaultExcludesContentAndRestoresOffline(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("a", 64)
	s := testLinkedDevice(t)
	s.vault = testVault(t, root, profile)
	srv := &server{active: s, localAppData: root}
	const marker = "never-record-chat-23e64c50"
	jid := s.client.Store.GetJID().String()
	for _, stmt := range []string{
		"INSERT INTO whatsmeow_contacts(our_jid,their_jid,full_name) VALUES(?, 'contact', ?)",
		"INSERT INTO whatsmeow_chat_settings(our_jid,chat_jid) VALUES(?,?)",
		"INSERT INTO whatsmeow_message_secrets(our_jid,chat_jid,sender_jid,message_id,key) VALUES(?,'chat','sender',?,zeroblob(32))",
		"INSERT INTO whatsmeow_event_buffer VALUES(?,zeroblob(32),?,1,1)",
		"INSERT INTO whatsmeow_retry_buffer VALUES(?,'chat','message','format',?,1)",
	} {
		if _, err := s.db.Exec(stmt, jid, marker); err != nil {
			t.Fatal(err)
		}
	}
	if got := srv.execute(request{Op: "remember"}); got["error"] != "busy" {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "snapshot", Limit: 40}); got["ok"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "remember", Profile: strings.Repeat("b", 64)}); got["error"] != "format" {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "remember", Profile: profile}); got["ok"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "saved", Profile: profile}); got["saved"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "forget", Profile: profile}); got["error"] != "busy" {
		t.Fatal(got)
	}
	var count int
	if err := s.db.QueryRow("SELECT count(*) FROM whatsmeow_contacts").Scan(&count); err != nil || count != 1 {
		t.Fatal("live database was modified", err)
	}
	if _, err := s.db.Exec("INSERT INTO whatsmeow_pre_keys VALUES(?,42,zeroblob(32),1)", jid); err != nil {
		t.Fatal(err)
	}
	if got := srv.execute(request{Op: "close"}); got["ok"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "saved", Profile: profile}); got["saved"] != true {
		t.Fatal(got)
	}
	v := testVault(t, root, profile)
	sealed, err := os.ReadFile(v.path)
	if err != nil || len(sealed) == 0 || bytes.Contains(sealed, []byte("SQLite format")) || bytes.Contains(sealed, []byte(marker)) || bytes.Contains(sealed, []byte(jid)) || bytes.Contains(sealed, s.client.Store.NoiseKey.Priv[:]) {
		t.Fatal("session not sealed", err)
	}
	data, err := v.read()
	if err != nil {
		t.Fatal(err)
	}
	defer clear(data)
	if bytes.Contains(data, []byte(marker)) {
		t.Fatal("chat data in the decrypted image")
	}
	restored, err := openSession(data)
	if err != nil {
		t.Fatal(err)
	}
	restored.vault = v
	restored.remembered = true
	defer restored.close()
	if restored.client.IsConnected() || restored.client.Store.GetJID().String() != jid || *restored.client.Store.NoiseKey.Priv != *s.client.Store.NoiseKey.Priv {
		t.Fatal("incorrect restored device")
	}
	if err := restored.db.QueryRow("SELECT count(*) FROM whatsmeow_pre_keys WHERE key_id=42").Scan(&count); err != nil || count != 1 {
		t.Fatal("close did not persist the last changes", err)
	}
	for _, table := range []string{"contacts", "chat_settings", "message_secrets", "event_buffer", "retry_buffer"} {
		if err := restored.db.QueryRow("SELECT count(*) FROM whatsmeow_" + table).Scan(&count); err != nil || count != 0 {
			t.Fatal(table, "persisted", err)
		}
	}
	var file string
	if err := restored.db.QueryRow("SELECT file FROM pragma_database_list WHERE name='main'").Scan(&file); err != nil || file != "" {
		t.Fatal("restored store not in RAM")
	}
}

func TestVaultRejectsInvalidProfilesAndCompetingWriters(t *testing.T) {
	root := t.TempDir()
	srv := &server{localAppData: root}
	profile := strings.Repeat("c", 64)
	for _, bad := range []string{"", "..", strings.Repeat("x", 64), strings.ToUpper(profile), profile + "\\", " " + profile, profile[1:]} {
		for _, op := range []string{"saved", "restore", "forget"} {
			if got := srv.execute(request{Op: op, Profile: bad}); got["error"] != "format" {
				t.Fatal(op, got)
			}
		}
	}
	if got := srv.execute(request{Op: "saved", Profile: profile}); got["saved"] != false {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "restore", Profile: profile}); got["error"] != "storage" {
		t.Fatal(got)
	}
	v := testVault(t, root, profile)
	for _, op := range []string{"saved", "restore", "forget"} {
		if got := srv.execute(request{Op: op, Profile: profile}); got["error"] != "busy" {
			t.Fatal(op, got)
		}
	}
	second := testVault(t, root, strings.Repeat("d", 64))
	if filepath.Dir(second.path) == filepath.Dir(v.path) {
		t.Fatal("profile collision")
	}
	v.close()
	if got := srv.execute(request{Op: "forget", Profile: profile}); got["ok"] != true {
		t.Fatal(got)
	}
}

func TestVaultFailureDoesNotReplaceDevice(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("e", 64)
	s := testLinkedDevice(t)
	v := testVault(t, root, profile)
	if err := v.save(s.db, false); err != nil {
		t.Fatal(err)
	}
	original, err := os.ReadFile(v.path)
	if err != nil {
		t.Fatal(err)
	}
	if err := v.save(s.db, false); err == nil {
		t.Fatal("first save replaced existing file")
	}
	if _, err := s.db.Exec("CREATE TABLE unexpected_data (value TEXT); INSERT INTO unexpected_data VALUES('hidden')"); err != nil {
		t.Fatal(err)
	}
	if err := v.save(s.db, true); err == nil {
		t.Fatal("unreviewed table persisted")
	}
	if _, err := s.db.Exec("DROP TABLE unexpected_data"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(v.path+".new", 0700); err != nil {
		t.Fatal(err)
	}
	if err := v.save(s.db, true); err == nil {
		t.Fatal("unexpected success writing to a directory")
	}
	if err := os.Remove(v.path + ".new"); err != nil {
		t.Fatal(err)
	}
	after, err := os.ReadFile(v.path)
	if err != nil || !bytes.Equal(original, after) {
		t.Fatal("previous copy lost")
	}
	second := testVault(t, root, strings.Repeat("f", 64))
	if err := os.WriteFile(second.path, original, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := second.read(); err == nil {
		t.Fatal("copied profile was accepted")
	}
	original[len(original)/2] ^= 0x80
	if err := os.WriteFile(v.path, original, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := v.read(); err == nil {
		t.Fatal("modified file was accepted")
	}
	v.close()
	srv := &server{localAppData: root}
	if got := srv.execute(request{Op: "restore", Profile: profile}); got["error"] != "storage" || len(got) != 2 {
		t.Fatal("invalid restore error")
	}
	if got := srv.execute(request{Op: "saved", Profile: profile}); got["saved"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "forget", Profile: profile}); got["ok"] != true {
		t.Fatal(got)
	}
	if got := srv.execute(request{Op: "saved", Profile: profile}); got["saved"] != false {
		t.Fatal(got)
	}
	if found, err := second.exists(); !found || err != nil {
		t.Fatal("removed unrelated profile")
	}
}

func TestVaultPlainCloseEndsProtocol(t *testing.T) {
	var output bytes.Buffer
	serve(strings.NewReader("{\"op\":\"close\"}\n{\"op\":\"hello\"}\n"), &output)
	if output.String() != "{\"ok\":true}\n" {
		t.Fatal("close did not end protocol")
	}
}

func TestVaultCheckpointAndExpiredSession(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("3", 64)
	s := testLinkedDevice(t)
	s.vault = testVault(t, root, profile)
	srv := &server{active: s, localAppData: root}
	if err := s.vault.save(s.db, false); err != nil {
		t.Fatal(err)
	}
	s.remembered = true
	if _, err := s.db.Exec("INSERT INTO whatsmeow_pre_keys VALUES(?,11,zeroblob(32),1)", s.client.Store.GetJID().String()); err != nil {
		t.Fatal(err)
	}
	s.saveChanges()
	if s.storageFailed.Load() {
		t.Fatal("checkpoint failed")
	}
	old, err := os.ReadFile(s.vault.path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.Exec("INSERT INTO whatsmeow_pre_keys VALUES(?,12,zeroblob(32),1)", s.client.Store.GetJID().String()); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(s.vault.path+".new", 0700); err != nil {
		t.Fatal(err)
	}
	s.saveChanges()
	if got := srv.execute(request{Op: "snapshot", Limit: 40}); got["error"] != "storage" || len(got) != 2 {
		t.Fatal("missing generic checkpoint error")
	}
	if got := srv.execute(request{Op: "snapshot", Limit: 40}); got["ok"] != true {
		t.Fatal("snapshot still blocked")
	}
	if err := os.Remove(s.vault.path + ".new"); err != nil {
		t.Fatal(err)
	}
	s.event(&events.LoggedOut{})
	s.saveChanges()
	if got := srv.execute(request{Op: "close"}); got["ok"] != true {
		t.Fatal(got)
	}
	current, err := os.ReadFile(s.vault.path)
	if err != nil || !bytes.Equal(old, current) {
		t.Fatal("expired session overwrote saved device")
	}
}

func TestReplacedStreamKeepsSavedCredentials(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("4", 64)
	s := testLinkedDevice(t)
	s.vault = testVault(t, root, profile)
	if err := s.vault.save(s.db, false); err != nil {
		t.Fatal(err)
	}
	s.remembered = true
	before, err := os.ReadFile(s.vault.path)
	if err != nil {
		t.Fatal(err)
	}
	srv := server{active: s, localAppData: root}
	s.event(&events.StreamReplaced{})
	s.saveChanges()
	if got := srv.execute(request{Op: "restore", Profile: profile}); got["error"] != "wa_replaced" {
		t.Fatal("wrong reason for active profile", got)
	}
	if got := srv.execute(request{Op: "restore", Profile: strings.Repeat("5", 64)}); got["error"] != "busy" {
		t.Fatal("disclosed reason to another profile", got)
	}
	if got := srv.execute(request{Op: "saved", Profile: profile}); got["saved"] != true {
		t.Fatal("credentials unavailable", got)
	}
	if got := srv.execute(request{Op: "close"}); got["ok"] != true {
		t.Fatal(got)
	}
	after, err := os.ReadFile(s.vault.path)
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("replaced session changed saved credentials")
	}
}

func TestVaultLogoutRemovesOnlySelectedProfile(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("4", 64)
	s := testLinkedDevice(t)
	s.vault = testVault(t, root, profile)
	other := testVault(t, root, strings.Repeat("5", 64))
	for _, v := range []*vault{s.vault, other} {
		if err := v.save(s.db, false); err != nil {
			t.Fatal(err)
		}
	}
	s.remembered = true
	if err := s.client.Store.Delete(context.Background()); err != nil {
		t.Fatal(err)
	}
	s.event(&events.LoggedOut{})
	srv := &server{active: s, localAppData: root}
	if got := srv.execute(request{Op: "logout"}); got["ok"] != true {
		t.Fatal(got)
	}
	if found, err := s.vault.exists(); found || err != nil {
		t.Fatal("explicit logout left session file")
	}
	if found, err := other.exists(); !found || err != nil {
		t.Fatal("unrelated device removed")
	}
}

func TestOfflineLogoutDoesNotLeaveResumableSession(t *testing.T) {
	root, profile := t.TempDir(), strings.Repeat("3", 64)
	s := testLinkedDevice(t)
	s.vault = testVault(t, root, profile)
	if err := s.vault.save(s.db, false); err != nil {
		t.Fatal(err)
	}
	s.remembered = true
	srv := &server{active: s, localAppData: root}
	if got := srv.execute(request{Op: "logout"}); got["error"] != "offline" {
		t.Fatalf("unconfirmed remote logout must be reported: %v", got)
	}
	if found, err := s.vault.exists(); found || err != nil {
		t.Fatal("offline logout left a local session")
	}
}
