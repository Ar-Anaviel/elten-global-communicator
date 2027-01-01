package sessionvault

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
)

var ErrKeyExists = errors.New("profile key already exists")

// Keep the command protocol and encryption independent of process launch so
// the whole exchange can also be tested without touching a login keychain.
type KeychainCommand func(stdin []byte, args ...string) ([]byte, error)

func (p Protection) ReadKey(run KeychainCommand, profile string) ([]byte, error) {
	if p.keychain == "" || !ValidProfile(profile) {
		return nil, ErrStorage
	}
	output, err := run(nil, "find-generic-password", "-s", p.keychain, "-a", profile, "-w")
	defer clear(output)
	if err != nil || len(output) != 65 || output[64] != '\n' {
		return nil, ErrStorage
	}
	key := make([]byte, 32)
	if _, err := hex.Decode(key, output[:64]); err != nil {
		clear(key)
		return nil, ErrStorage
	}
	return key, nil
}

func (p Protection) CreateKey(run KeychainCommand, profile string) ([]byte, error) {
	if p.keychain == "" || !ValidProfile(profile) {
		return nil, ErrStorage
	}
	var key [32]byte
	rand.Read(key[:])
	defer clear(key[:])
	// All variable input is hexadecimal. Send a single command through a
	// pipe, never a password in argv. Do not update duplicates or grant ACLs.
	prefix := "add-generic-password -s " + p.keychain + " -a "
	line := make([]byte, 0, len(prefix)+len(profile)+4+64+1)
	line = append(line, prefix...)
	line = append(line, profile...)
	line = append(line, " -w "...)
	line = hex.AppendEncode(line, key[:])
	line = append(line, '\n')
	defer clear(line)
	if _, err := run(line, "-i", "-q"); err != nil {
		if errors.Is(err, ErrKeyExists) {
			// A crash or failed first file commit can leave an orphaned key.
			// Reuse that key only for this exact profile, never update the item.
			return p.ReadKey(run, profile)
		}
		return nil, ErrStorage
	}
	saved, err := p.ReadKey(run, profile)
	if err != nil || subtle.ConstantTimeCompare(saved, key[:]) != 1 {
		clear(saved)
		return nil, ErrStorage
	}
	return saved, nil
}

func (p Protection) DeleteKey(run KeychainCommand, profile string) error {
	if p.keychain == "" || !ValidProfile(profile) {
		return ErrStorage
	}
	_, err := run(nil, "delete-generic-password", "-s", p.keychain, "-a", profile)
	return err
}

func (p Protection) CryptWithKey(key []byte, scope string, src []byte, encrypt bool) ([]byte, error) {
	if len(key) != 32 || scope == "" || len(src) == 0 || len(src) > p.limit {
		return nil, ErrStorage
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, ErrStorage
	}
	// The Go AEAD prefixes each ciphertext with its own random 96-bit nonce.
	gcm, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		return nil, ErrStorage
	}
	aad := []byte(p.keychain + "/" + scope)
	if encrypt {
		if len(src) > p.limit-gcm.Overhead() {
			return nil, ErrStorage
		}
		return gcm.Seal(nil, nil, src, aad), nil
	}
	if len(src) <= gcm.Overhead() {
		return nil, ErrStorage
	}
	plain, err := gcm.Open(nil, nil, src, aad)
	if err != nil {
		return nil, ErrStorage
	}
	return plain, nil
}
