package main

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMessengerVaultWindows(t *testing.T) {
	root := t.TempDir()
	profile := strings.Repeat("a", 64)
	other := strings.Repeat("b", 64)
	for _, bad := range []string{"", "..", strings.Repeat("A", 64), profile + "/b", profile + "\n"} {
		if _, err := savedInboxAt(root, bad); !errors.Is(err, errVaultStorage) {
			t.Fatal("invalid profile")
		}
	}
	if found, err := savedInboxAt(root, profile); found || err != nil {
		t.Fatal("new status", err)
	}
	if files, err := os.ReadDir(root); err != nil || len(files) != 0 {
		t.Fatal("status changed disk")
	}
	release, err := lockVaultAt(root, profile)
	if err != nil {
		t.Fatal("initial lock", err)
	}
	defer release()
	if _, err = lockVaultAt(root, profile); !errors.Is(err, errVaultBusy) {
		t.Fatal("double lock", err)
	}
	if err = forgetInboxAt(root, profile); !errors.Is(err, errVaultBusy) {
		t.Fatal("deleted active profile", err)
	}
	releaseOther, err := lockVaultAt(root, other)
	if err != nil {
		t.Fatal("unrelated lock", err)
	}
	defer releaseOther()
	if _, err = vaultLoad(profile); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("missing", err)
	}
	original := []byte("synthetic Messenger test private message")
	if err = vaultSave(profile, original); err != nil {
		t.Fatal("save", err)
	}
	if found, err := savedInboxAt(root, profile); !found || err != nil {
		t.Fatal("active status", err)
	}
	path := filepath.Join(root, "Messenger", profile, vaultName)
	sealed, err := os.ReadFile(path)
	if err != nil || bytes.Contains(sealed, original) {
		t.Fatal("not protected")
	}
	if err = os.WriteFile(filepath.Join(filepath.Dir(filepath.Dir(path)), other, vaultName), sealed, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = vaultLoad(other); !errors.Is(err, errVaultStorage) {
		t.Fatal("wrong profile", err)
	}
	if err = vaultSave(profile, nil); err == nil {
		t.Fatal("empty record")
	}
	updated := []byte("second synthetic Messenger test message")
	if err = vaultSave(profile, updated); err != nil {
		t.Fatal("replace", err)
	}
	release()
	release()
	if err = os.WriteFile(path+".new", sealed, 0600); err != nil {
		t.Fatal(err)
	}
	again, err := lockVaultAt(root, profile)
	if err != nil {
		t.Fatal("relock", err)
	}
	defer again()
	if _, err = os.Stat(path + ".new"); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("orphaned temporary file", err)
	}
	restored, err := vaultLoad(profile)
	if err != nil || !bytes.Equal(restored, updated) {
		t.Fatal("restore", err)
	}
	sealed[len(sealed)-1] ^= 1
	if err = os.WriteFile(path, sealed, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = vaultLoad(profile); !errors.Is(err, errVaultStorage) {
		t.Fatal("damaged record", err)
	}
	again()
	if err = forgetInboxAt(root, profile); err != nil {
		t.Fatal("forget", err)
	}
	if found, err := savedInboxAt(root, profile); found || err != nil {
		t.Fatal("after forget", err)
	}
	if found, err := savedInboxAt(root, other); !found || err != nil {
		t.Fatal("removed unrelated profile", err)
	}
}

func TestMessengerVaultRejectsLinks(t *testing.T) {
	root := t.TempDir()
	profile := strings.Repeat("d", 64)
	release, err := lockVaultAt(root, profile)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	first := filepath.Join(root, "keep")
	if err = os.WriteFile(first, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "Messenger", profile, vaultName)
	if err = os.Link(first, path); err != nil {
		t.Fatal(err)
	}
	if _, err = savedInboxAt(root, profile); err == nil {
		t.Fatal("accepted hard link")
	}
	if err = vaultSave(profile, []byte("overwrite")); err == nil {
		t.Fatal("overwrote hard link")
	}
	if content, err := os.ReadFile(first); err != nil || string(content) != "keep" {
		t.Fatal("changed target")
	}
}
