// Package vaulttest simulates the system key store for POSIX file tests.
package vaulttest

import (
	"bytes"
	"runtime"
	"slices"
	"testing"

	"egc.local/sessionvault"
)

type Store struct {
	t                testing.TB
	service, profile string
	value            []byte
	Locked           bool
}

func New(t testing.TB, service, profile string) *Store {
	s := &Store{t: t, service: service, profile: profile}
	if runtime.GOOS == "linux" {
		// Exercise recovery of a key left behind by a failed file commit.
		// The separate Secret Service tests cover initial key generation.
		s.value = bytes.Repeat([]byte("a"), 64)
	}
	return s
}

func (s *Store) HasKey() bool { return s.value != nil }

func (s *Store) Run(input []byte, args ...string) ([]byte, error) {
	s.t.Helper()
	if s.Locked {
		return nil, sessionvault.ErrStorage
	}
	if runtime.GOOS == "darwin" {
		identity := []string{"-s", s.service, "-a", s.profile}
		switch args[0] {
		case "-i":
			prefix := []byte("add-generic-password -s " + s.service + " -a " + s.profile + " -w ")
			if s.HasKey() || !slices.Equal(args, []string{"-i", "-q"}) || !bytes.HasPrefix(input, prefix) || len(input) != len(prefix)+65 {
				s.t.Fatal("unsafe or duplicate key creation")
			}
			s.value = bytes.Clone(input[len(prefix):])
			return nil, nil
		case "find-generic-password":
			if len(input) == 0 && slices.Equal(args[1:], append(identity, "-w")) && s.HasKey() {
				return bytes.Clone(s.value), nil
			}
		case "delete-generic-password":
			if len(input) == 0 && slices.Equal(args[1:], identity) {
				s.value = nil
				return nil, nil
			}
		}
	} else if runtime.GOOS == "linux" && len(input) == 0 {
		identity := []string{"service", s.service, "profile", s.profile}
		switch args[0] {
		case "lookup":
			if slices.Equal(args[1:], identity) && s.HasKey() {
				return bytes.Clone(s.value), nil
			}
		case "clear":
			if slices.Equal(args[1:], identity) {
				s.value = nil
				return nil, nil
			}
		case "search":
			if slices.Equal(args[1:], append([]string{"--all"}, identity...)) && !s.HasKey() {
				return nil, nil
			}
		}
	}
	s.t.Fatal("unexpected key command or service/profile mismatch")
	return nil, sessionvault.ErrStorage
}
