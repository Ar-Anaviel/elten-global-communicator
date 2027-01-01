package main

import (
	"bytes"
	"context"
	"testing"
)

func TestMemoryStoreConsumesSessionImage(t *testing.T) {
	ctx := t.Context()
	db, err := memoryStore(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.ExecContext(ctx, "CREATE TABLE sample AS SELECT 'fixture' AS marker"); err != nil {
		t.Fatal(err)
	}
	image, err := serialize(ctx, db)
	if err != nil || !bytes.Contains(image, []byte("fixture")) {
		t.Fatal("missing synthetic database image", err)
	}
	broken := bytes.Clone(image)
	copy(broken, "invalid header")
	restored, err := memoryStore(ctx, image)
	if err != nil {
		t.Fatal(err)
	}
	defer restored.Close()
	zeros := make([]byte, len(image))
	var marker string
	if !bytes.Equal(image, zeros) || restored.QueryRowContext(ctx, "SELECT marker FROM sample").Scan(&marker) != nil || marker != "fixture" {
		t.Fatal("plaintext retained or restored database depends on its original buffer")
	}
	if s, err := openSession(broken); err == nil {
		s.close()
		t.Fatal("damaged session accepted")
	}
	if !bytes.Equal(broken, zeros) {
		t.Fatal("damaged image retained")
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	copy(image, "fixture")
	if rejected, err := memoryStore(cancelled, image); err == nil {
		rejected.Close()
		t.Fatal("cancelled restore accepted")
	}
	if !bytes.Equal(image, zeros) {
		t.Fatal("image retained when cancelled before deserialisation")
	}
}
