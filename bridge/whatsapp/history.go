package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"path/filepath"
	"sync"
	"sync/atomic"
)

// The session image stays independent of chat data. A corrupt or missing
// history file must never force the user to pair their device again.
type historyStore struct {
	writer sync.Mutex
	digest [sha256.Size]byte
	failed atomic.Bool
}

func (v *vault) historyPath() string {
	return filepath.Join(filepath.Dir(v.path), "history.dpapi")
}

func (s *session) historyVault() *vault {
	device := s.client.Store
	jid := device.GetJID()
	if s.vault == nil || jid.IsEmpty() || jid.Device == 0 || device.NoiseKey == nil || device.NoiseKey.Pub == nil {
		return nil
	}
	// The public key changes on re-pairing, even if the device number is reused.
	return &vault{
		profile: "history/1/" + s.vault.profile + "/" + jid.String() + "/" + hex.EncodeToString(device.NoiseKey.Pub[:]),
		path:    s.vault.historyPath(),
		lock:    s.vault.lock,
	}
}

func (v *vault) loadHistory() ([]byte, error) {
	if v.removeFile(v.path+".new") != nil {
		return nil, errStorage
	}
	exists, err := v.exists()
	if err != nil {
		return nil, errStorage
	}
	if !exists {
		return nil, nil
	}
	f, err := v.openSealed()
	if err != nil {
		return nil, errStorage
	}
	defer f.Close()
	const maxSealed = maxHistoryBytes + 65536
	sealed, err := io.ReadAll(io.LimitReader(f, maxSealed+1))
	if err != nil || len(sealed) > maxSealed {
		return nil, errStorage
	}
	return v.crypt(sealed, false)
}

// Called before ConnectContext. The live client cannot dispatch events yet.
func (s *session) restoreHistory() {
	v := s.historyVault()
	if v == nil {
		s.history.failed.Store(true)
		return
	}
	s.recovery = "pending"
	// Deliver scoped markers from snapshots whatsmeow already receives
	// after reconnecting, including when a local history cache exists.
	s.client.EmitAppStateEventsOnFullSync = true
	data, err := v.loadHistory()
	defer clear(data)
	if err != nil {
		s.history.failed.Store(true)
	} else if len(data) > 0 {
		if len(data) > maxHistoryBytes+1 || data[0] > 2 {
			s.history.failed.Store(true)
		} else if book, err := parseHistory(data[1:]); err == nil {
			s.book = book
			s.loadMentionProfiles(s.cachedMentions())
			s.history.digest = sha256.Sum256(data)
			if data[0] == 2 && len(book.chats) == 0 {
				s.recovery = "empty"
				return
			}
			if data[0] != 1 {
				s.recovery = ""
				for _, chat := range book.chats {
					if chat.recovered {
						s.recovery = "partial"
						break
					}
				}
				return
			}
		} else {
			s.history.failed.Store(true)
		}
	}
}

func (s *session) checkpointHistory() bool {
	s.history.writer.Lock()
	defer s.history.writer.Unlock()
	v := s.historyVault()
	if v == nil {
		return false
	}
	s.mu.Lock()
	if terminalPhase(s.phase) || s.account == "" {
		s.mu.Unlock()
		return false
	}
	payload, err := s.book.historyBytes()
	state := s.recovery
	if state == "partial" {
		for _, t := range s.book.chats {
			if t.recovered && t.oldest == nil {
				state = "pending"
				break
			}
		}
	}
	s.mu.Unlock()
	if err != nil || len(payload) == 0 || len(payload) > maxHistoryBytes {
		s.history.failed.Store(true)
		return false
	}
	defer clear(payload)
	// Remember that a legacy session still needs recovery even if a new
	// message arrived while the chat list was being fetched.
	data := make([]byte, len(payload)+1)
	defer clear(data)
	switch state {
	case "pending", "failed":
		data[0] = 1
	case "empty":
		data[0] = 2
	}
	copy(data[1:], payload)
	digest := sha256.Sum256(data)
	exists, err := v.exists()
	if err != nil {
		s.history.failed.Store(true)
		return false
	}
	if exists && s.history.digest == digest {
		s.history.failed.Store(false)
		return true
	}
	sealed, err := v.crypt(data, true)
	if err != nil || v.commit(sealed, exists) != nil {
		s.history.failed.Store(true)
		return false
	}
	s.history.digest = digest
	s.history.failed.Store(false)
	return true
}

// Called under s.mu once, after authenticating the restored device.
func (s *session) startRecovery() {
	ctx, cancel := context.WithCancel(s.ctx)
	s.stopRecovery = cancel
	s.recoveryDone = make(chan struct{})
	go func() {
		defer close(s.recoveryDone)
		defer cancel()
		err := s.recoverConversations(ctx)
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.stopping.Load() || s.recovery != "pending" {
			return
		}
		switch {
		case err != nil:
			s.recovery = "failed"
		case len(s.book.chats) == 0:
			s.recovery = "empty"
		default:
			s.recovery = "partial"
		}
	}()
}
