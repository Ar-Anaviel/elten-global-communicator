package sessionvault

import (
	"bytes"
	"encoding/hex"
	"slices"
	"strings"
	"testing"
)

func TestSecretService(t *testing.T) {
	for _, p := range []Protection{WhatsApp(1024), Messenger(1024)} {
		profile := strings.Repeat("a", 64)
		var stored, input, output []byte
		s := secretService{p, func(data []byte, args ...string) ([]byte, error) {
			if !slices.Equal(args[len(args)-4:], []string{"service", p.keychain, "profile", profile}) {
				t.Fatal("wrong service or account")
			}
			switch args[0] {
			case "lookup":
				if stored == nil {
					return nil, errNoSecret
				}
				output = bytes.Clone(stored)
				return output, nil
			case "search":
				if len(args) != 6 || args[1] != "--all" || stored != nil || len(data) != 0 {
					t.Fatal("unexpected search or unlock")
				}
			case "store":
				if len(args) != 6 || args[1] != "--label="+p.keychain || len(data) != 64 || stored != nil {
					t.Fatal("unsafe or duplicate write")
				}
				input, stored = data, bytes.Clone(data)
			case "clear":
				stored = nil
			default:
				t.Fatal("unexpected command")
			}
			return nil, nil
		}}
		if _, err := s.Read(profile); err == nil || stored != nil {
			t.Fatal("read created a key")
		}
		key, err := s.Create(profile)
		if err != nil || !bytes.Equal(hex.AppendEncode(nil, key), stored) ||
			!bytes.Equal(input, make([]byte, 64)) || !bytes.Equal(output, make([]byte, 64)) {
			t.Fatal("key verification or cleanup failed")
		}
		if again, err := s.Create(profile); err != nil || !bytes.Equal(again, key) {
			t.Fatal("orphaned key not reused")
		}
		if s.Delete(profile) != nil || stored != nil {
			t.Fatal("delete failed")
		}
		if _, err := s.Create(profile + "x"); err == nil {
			t.Fatal("invalid profile")
		}
	}
}

func TestSecretServiceFailure(t *testing.T) {
	for _, failure := range []int{1, 2, 3, 4, 5} {
		calls := 0
		s := secretService{Messenger(1024), func(data []byte, args ...string) ([]byte, error) {
			calls++
			if calls == failure {
				return nil, ErrStorage
			}
			if calls == 1 {
				return nil, errNoSecret
			}
			if calls < 4 {
				return nil, nil
			}
			return bytes.Repeat([]byte("0"), 64), nil
		}}
		if key, err := s.Create(strings.Repeat("1", 64)); err == nil || key != nil || calls != min(failure, 4) {
			t.Fatal("did not stop after failed lookup, write or verification")
		}
	}
}

func TestLockedSecretIsNotMissing(t *testing.T) {
	profile := strings.Repeat("a", 64)
	for _, action := range []string{"lookup", "clear"} {
		for _, result := range []string{"locked", "unavailable", "missing"} {
			for _, success := range []bool{false, true} {
				if action == "lookup" && success {
					continue
				}
				calls := 0
				var output []byte
				s := secretService{Messenger(1024), func(data []byte, args ...string) ([]byte, error) {
					calls++
					if calls == 1 && args[0] == action {
						if success {
							return nil, nil
						}
						return nil, errNoSecret
					}
					if calls != 2 || !slices.Equal(args, []string{"search", "--all", "service", "EltenGlobalCommunicator.Messenger.v1", "profile", profile}) {
						t.Fatal("unexpected write or additional unlock request")
					}
					if result == "locked" {
						output = []byte("locked record")
						return output, nil
					}
					if result == "unavailable" {
						return nil, ErrStorage
					}
					return nil, errNoSecret // A failed search is never confirmation.
				}}
				var err error
				if action == "lookup" {
					_, err = s.Create(profile)
				} else {
					err = s.Delete(profile)
				}
				if err != ErrStorage || calls != 2 || !bytes.Equal(output, make([]byte, len(output))) {
					t.Fatal("accepted uncertain key state or retained output", action, result)
				}
			}
		}
	}
}
