package sessionvault

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
)

// Keep the command protocol testable without a desktop session or user secrets.
type secretService struct {
	Protection
	run KeychainCommand
}

var errNoSecret = errors.New("secret not found")

func (s secretService) lookup(profile string) ([]byte, error) {
	if s.keychain == "" || !ValidProfile(profile) {
		return nil, ErrStorage
	}
	output, err := s.run(nil, "lookup", "service", s.keychain, "profile", profile)
	defer clear(output)
	if err != nil {
		return nil, err
	}
	if len(output) != 64 {
		return nil, ErrStorage
	}
	key := make([]byte, 32)
	if _, err := hex.Decode(key, output); err != nil {
		clear(key)
		return nil, ErrStorage
	}
	return key, nil
}

func (s secretService) Read(profile string) ([]byte, error) {
	key, err := s.lookup(profile)
	if err != nil {
		return nil, ErrStorage
	}
	return key, nil
}

// Unlike lookup, search --all also includes locked matches without asking
// to unlock them. Only an empty, successful search confirms absence.
func (s secretService) confirmAbsent(profile string) error {
	output, err := s.run(nil, "search", "--all", "service", s.keychain, "profile", profile)
	defer clear(output)
	if err != nil || len(output) != 0 {
		return ErrStorage
	}
	return nil
}

func (s secretService) Create(profile string) ([]byte, error) {
	// Only called with the profile lock held and no existing session file.
	// Reuse a key left behind by a crash. Never replace on a failed lookup.
	key, err := s.lookup(profile)
	if err == nil {
		return key, nil
	}
	if !errors.Is(err, errNoSecret) || s.confirmAbsent(profile) != nil {
		return nil, ErrStorage
	}
	var fresh [32]byte
	rand.Read(fresh[:])
	defer clear(fresh[:])
	input := hex.AppendEncode(nil, fresh[:])
	defer clear(input)
	if _, err = s.run(input, "store", "--label="+s.keychain, "service", s.keychain, "profile", profile); err != nil {
		return nil, ErrStorage
	}
	saved, err := s.Read(profile)
	if err != nil || subtle.ConstantTimeCompare(saved, fresh[:]) != 1 {
		clear(saved)
		return nil, ErrStorage
	}
	return saved, nil
}

func (s secretService) Delete(profile string) error {
	if s.keychain == "" || !ValidProfile(profile) {
		return ErrStorage
	}
	_, err := s.run(nil, "clear", "service", s.keychain, "profile", profile)
	if err != nil && !errors.Is(err, errNoSecret) {
		return ErrStorage
	}
	return s.confirmAbsent(profile)
}
