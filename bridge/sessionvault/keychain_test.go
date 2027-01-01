package sessionvault

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/hex"
	"slices"
	"strings"
	"testing"
)

func TestKeychain(t *testing.T) {
	for name, store := range map[string]Protection{
		"EltenGlobalCommunicator.WhatsApp.v1":  WhatsApp(1024),
		"EltenGlobalCommunicator.Messenger.v1": Messenger(1024),
	} {
		t.Run(name, func(t *testing.T) {
			testKeychainProtocol(t, store, name)
			testKeychainRejectsInvalidOrUnverifiedKey(t, store)
			testKeychainOrphanAfterInterruptedSave(t, store, name)
			testVaultAEAD(t, store, name)
		})
	}
}

func testKeychainProtocol(t *testing.T, store Protection, keychainService string) {
	profile := strings.Repeat("a", 64)
	var stored, input, output []byte
	calls := 0
	run := func(stdin []byte, args ...string) ([]byte, error) {
		calls++
		switch calls {
		case 1:
			prefix := []byte("add-generic-password -s " + keychainService + " -a " + profile + " -w ")
			if !slices.Equal(args, []string{"-i", "-q"}) || !bytes.HasPrefix(stdin, prefix) ||
				len(stdin) != len(prefix)+65 || stdin[len(stdin)-1] != '\n' {
				t.Fatal("invalid command or key exposed in arguments")
			}
			input = stdin
			stored = bytes.Clone(stdin[len(prefix):])
			return nil, nil
		case 2:
			if len(stdin) != 0 || !slices.Equal(args, []string{"find-generic-password", "-s", keychainService, "-a", profile, "-w"}) {
				t.Fatal("unexpected key lookup")
			}
			output = bytes.Clone(stored)
			return output, nil
		default:
			t.Fatal("unexpected command")
			return nil, ErrStorage
		}
	}
	key, err := store.CreateKey(run, profile)
	if err != nil || len(key) != 32 || calls != 2 || !bytes.Equal(hex.AppendEncode(nil, key), stored[:64]) {
		t.Fatal("key was not verified")
	}
	if !bytes.Equal(input, make([]byte, len(input))) || !bytes.Equal(output, make([]byte, len(output))) {
		t.Fatal("key transfer buffer retained")
	}
	if _, err := store.CreateKey(run, profile+"\n"); err == nil {
		t.Fatal("invalid profile")
	}
	if _, err := store.ReadKey(run, strings.ToUpper(profile)); err == nil {
		t.Fatal("invalid profile on read")
	}
	if err := store.DeleteKey(run, profile+"\n"); err == nil {
		t.Fatal("invalid profile on delete")
	}
	if err := store.DeleteKey(func(input []byte, args ...string) ([]byte, error) {
		if len(input) != 0 || !slices.Equal(args, []string{"delete-generic-password", "-s", keychainService, "-a", profile}) {
			t.Fatal("wrong key on delete")
		}
		calls++
		return nil, nil
	}, profile); err != nil || calls != 3 {
		t.Fatal("missing key deletion")
	}
}

func testKeychainRejectsInvalidOrUnverifiedKey(t *testing.T, store Protection) {
	profile := strings.Repeat("1", 64)
	for _, response := range []string{"", "string\n", strings.Repeat("x", 64) + "\n", strings.Repeat("a", 64) + "\nextra"} {
		key, err := store.ReadKey(func([]byte, ...string) ([]byte, error) { return []byte(response), nil }, profile)
		if err == nil || key != nil {
			t.Fatal("accepted invalid key")
		}
	}
	for _, failure := range []int{1, 2, 0} {
		calls := 0
		key, err := store.CreateKey(func(input []byte, args ...string) ([]byte, error) {
			calls++
			if calls == failure {
				return nil, ErrStorage
			}
			if calls == 1 {
				return nil, nil
			}
			return []byte(strings.Repeat("0", 64) + "\n"), nil
		}, profile)
		if err == nil || key != nil || failure != 0 && calls != failure {
			t.Fatal("ignored Keychain error or verification mismatch")
		}
	}
}

func testKeychainOrphanAfterInterruptedSave(t *testing.T, store Protection, keychainService string) {
	profile := strings.Repeat("b", 64)
	old := bytes.Repeat([]byte{77}, 32)
	calls := 0
	run := func(stdin []byte, args ...string) ([]byte, error) {
		calls++
		if calls == 1 && len(stdin) > 0 && !bytes.Contains(stdin, []byte("-U")) {
			return nil, ErrKeyExists
		}
		if calls == 2 && slices.Equal(args, []string{"find-generic-password", "-s", keychainService, "-a", profile, "-w"}) {
			return append(hex.AppendEncode(nil, old), '\n'), nil
		}
		return nil, ErrStorage
	}
	key, err := store.CreateKey(run, profile)
	if err != nil || !bytes.Equal(key, old) || calls != 2 {
		t.Fatal("orphaned key was not reused")
	}
}

func testVaultAEAD(t *testing.T, store Protection, keychainService string) {
	key := bytes.Repeat([]byte{1}, 32)
	profile := strings.Repeat("c", 64)
	scope := "history/1/" + profile + "/synthetic-device"
	data := []byte("test chat with private content")
	first, err := store.CryptWithKey(key, scope, data, true)
	if err != nil || bytes.Contains(first, data) || len(first) != len(data)+12+16 {
		t.Fatal("invalid encrypted payload")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	legacy, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		t.Fatal(err)
	}
	compat, err := legacy.Open(nil, nil, first, []byte(keychainService+"/"+scope))
	if err != nil || !bytes.Equal(compat, data) {
		t.Fatal("changed session format")
	}
	second, err := store.CryptWithKey(key, scope, data, true)
	if err != nil || bytes.Equal(first[:12], second[:12]) {
		t.Fatal("repeated nonce")
	}
	plain, err := store.CryptWithKey(key, scope, first, false)
	if err != nil || !bytes.Equal(plain, data) {
		t.Fatal("round trip failed")
	}
	for _, other := range []string{"", profile, scope + "-other-device", "history/1/" + strings.Repeat("d", 64) + "/synthetic-device"} {
		if _, err := store.CryptWithKey(key, other, first, false); err == nil {
			t.Fatal("accepted different binding")
		}
	}
	for _, wrongKey := range [][]byte{nil, key[:16], bytes.Repeat([]byte{2}, 32)} {
		if _, err := store.CryptWithKey(wrongKey, scope, first, false); err == nil {
			t.Fatal("accepted different key")
		}
	}
	for _, index := range []int{0, 12, len(first) - 1} {
		first[index] ^= 0x80
		if _, err := store.CryptWithKey(key, scope, first, false); err == nil {
			t.Fatal("accepted modified ciphertext")
		}
		first[index] ^= 0x80
	}
	if _, err := store.CryptWithKey(key, scope, first[:20], false); err == nil {
		t.Fatal("accepted partial ciphertext")
	}
}

func TestServiceIsolationAndLimit(t *testing.T) {
	key := bytes.Repeat([]byte{7}, 32)
	profile := strings.Repeat("a", 64)
	data := []byte("synthetic session")
	limit := len(data) + 12 + 16
	wa := WhatsApp(limit)
	ms := Messenger(limit + 1)
	sealed, err := wa.CryptWithKey(key, profile, data, true)
	if err != nil || len(sealed) != limit {
		t.Fatal("rejected maximum payload")
	}
	if _, err := ms.CryptWithKey(key, profile, sealed, false); err != ErrStorage {
		t.Fatal("accepted a different service")
	}
	if _, err := wa.CryptWithKey(key, profile, append(data, 0), true); err != ErrStorage {
		t.Fatal("ignored WhatsApp limit")
	}
	if _, err := ms.CryptWithKey(key, profile, append(data, 0), true); err != nil {
		t.Fatal("used WhatsApp limit for Messenger")
	}
}
