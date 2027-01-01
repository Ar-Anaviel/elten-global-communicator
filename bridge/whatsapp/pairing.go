package main

import (
	"context"
	"errors"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

// PairPhone requires a Browser (OS) label matching the pairing client type.
// The linked device name is set separately in store.DeviceProps.
func pairingDisplayName(platform string) string {
	switch platform {
	case "windows":
		return "Chrome (Windows)"
	case "darwin":
		return "Chrome (Mac OS)"
	case "linux":
		return "Chrome (Linux)"
	}
	return ""
}

func (s *session) saved() bool {
	s.saveMu.Lock()
	defer s.saveMu.Unlock()
	return s.remembered
}

func (s *session) confirmPairing(id types.JID) {
	if s.vault == nil || id.IsEmpty() || id.Device == 0 {
		return
	}
	s.saveMu.Lock()
	defer s.saveMu.Unlock()
	if s.remembered || s.stopping.Load() {
		return
	}
	ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
	defer cancel()
	var stored string
	if err := s.db.QueryRowContext(ctx, "SELECT jid FROM whatsmeow_device").Scan(&stored); err != nil || stored != id.String() {
		return
	}
	s.mu.Lock()
	if terminalPhase(s.phase) {
		s.mu.Unlock()
		return
	}
	s.paired = true
	s.deadline = time.Time{}
	s.mu.Unlock()
	s.retryAt = time.Now().Add(8 * time.Second)
	s.remembered = s.vault.save(s.db, false) == nil
}

func (s *session) canRetryPairing(now time.Time) bool {
	if !s.paired || !s.remembered || s.retries >= 2 || now.Before(s.retryAt) || s.stopping.Load() {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.account == "" && (s.phase == "waiting" || s.phase == "offline")
}

func (s *session) pairingStatus() response {
	s.saveMu.Lock()
	saved, paired := s.remembered, s.paired
	retry := s.canRetryPairing(time.Now())
	s.saveMu.Unlock()
	phase := s.status()
	if terminalPhase(phase) && phase != "expired" {
		return fail(phase)
	}
	return response{"ok": true, "state": phase, "saved": saved, "paired": paired,
		"retry": retry && !s.client.IsConnected()}
}

func (s *session) reconnectPairing() response {
	s.saveMu.Lock()
	if !s.canRetryPairing(time.Now()) {
		s.saveMu.Unlock()
		if phase := s.status(); terminalPhase(phase) {
			return fail(phase)
		}
		return fail("busy")
	}
	s.retries++
	s.retryAt = time.Now().Add(15 * time.Second)
	s.saveMu.Unlock()
	if s.client.IsConnected() {
		return response{"ok": true}
	}
	timer := time.AfterFunc(15*time.Second, s.cancel)
	defer timer.Stop()
	if err := s.client.ConnectContext(s.ctx); err != nil && !errors.Is(err, whatsmeow.ErrAlreadyConnected) {
		return networkFailure(err)
	}
	return response{"ok": true}
}
