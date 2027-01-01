package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"testing"

	"egc.local/messenger/libhermes"
)

func TestMessengerInMemorySnapshot(t *testing.T) {
	ctx := t.Context()
	db, err := memorySQL(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	keys, err := memorySQL(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer keys.Close()
	_, err = libhermes.Embedded(ctx, db, keys)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec("INSERT INTO kv(key,value) VALUES ('example','test')"); err != nil {
		t.Fatal(err)
	}
	cache, err := imageSQL(ctx, db)
	if err != nil {
		t.Fatal(err)
	}
	keyImage, err := imageSQL(ctx, keys)
	if err != nil {
		t.Fatal(err)
	}
	driver := &scriptedDriver{}
	_, jar, err := driver.DoLoginSteps(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	auth, err := json.Marshal(savedAuth{1, driver.native, jar.GetAll()})
	if err != nil {
		t.Fatal(err)
	}
	blob := []byte("EGM1")
	for _, data := range [][]byte{auth, cache, keyImage} {
		blob = binary.LittleEndian.AppendUint32(blob, uint32(len(data)))
		blob = append(blob, data...)
	}
	for _, bad := range [][]byte{nil, blob[:4], blob[:12], blob[:len(blob)-1], append(bytes.Clone(blob), 1), []byte("EGM1\xff\xff\xff\xff")} {
		if _, err := decodeSession(bad); err == nil {
			t.Fatal("damaged container")
		}
	}
	reject := func(ctx context.Context, data []byte, want error) {
		t.Helper()
		p := &personalInbox{}
		defer p.dispose()
		if err := p.openLocalData(ctx, data); err != want || !bytes.Equal(data, make([]byte, len(data))) {
			t.Fatal("snapshot rejection or cleanup failed", err)
		}
	}
	reject(ctx, bytes.Clone(blob[:len(blob)-1]), errVault)
	badAuth := bytes.Clone(blob)
	badAuth[8] = 0
	reject(ctx, badAuth, errInboxExpired)
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	reject(cancelled, bytes.Clone(blob), errVault)
	restored := &personalInbox{}
	defer restored.dispose()
	if err := restored.openLocalData(ctx, blob); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(blob, make([]byte, len(blob))) || restored.client.GetCookies().GetUserID() != 123 || restored.client.MessengerLite.GetNativeSession().AccessToken != "demo-token" {
		t.Fatal("retained snapshot or lost session")
	}
	db2 := restored.db
	core, err := libhermes.Embedded(ctx, db2, restored.keys)
	if err != nil {
		t.Fatal(err)
	}
	if core.HasDevice() || core.Online() {
		t.Fatal("phantom device")
	}
	var v string
	if err = db2.QueryRow("SELECT value FROM kv WHERE key='example'").Scan(&v); err != nil || v != "test" {
		t.Fatal("restored store")
	}
	if _, err = db2.Exec("INSERT INTO kv(key,value) VALUES ('new','restored')"); err != nil {
		t.Fatal(err)
	}
}
