// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"

	"go.mau.fi/libsignal/keys/identity"
	"go.mau.fi/libsignal/protocol"
	"go.mau.fi/libsignal/session"
	"go.mau.fi/libsignal/state/record"
)

// One direction, one remote endpoint, one lifetime. The signalling goroutine
// serialises access to this store. It cannot change chat identity records.
type rpMemory struct {
	k      *rpKeys
	one    *record.PreKey
	signed *record.SignedPreKey
	record *record.Session
}

func (m *rpMemory) builder() (*session.Builder, *protocol.SignalAddress) {
	addr := protocol.NewSignalAddress(m.k.remote, 1)
	return session.NewBuilder(m, m, m, m, addr, m.k.ser), addr
}
func (m *rpMemory) valid(a *protocol.SignalAddress) bool {
	return a != nil && m.k != nil && m.k.remote != "" && a.Name() == m.k.remote && a.DeviceID() == 1
}
func (m *rpMemory) GetIdentityKeyPair() *identity.KeyPair { return m.k.identity }
func (m *rpMemory) GetLocalRegistrationID() uint32        { return 0 }
func (m *rpMemory) IsTrustedIdentity(_ context.Context, a *protocol.SignalAddress, key *identity.Key) (bool, error) {
	return m.valid(a) && key != nil && key.PublicKey() != nil && bytes.Equal(key.PublicKey().Serialize(), m.k.pinned), nil
}
func (m *rpMemory) SaveIdentity(ctx context.Context, a *protocol.SignalAddress, key *identity.Key) error {
	ok, _ := m.IsTrustedIdentity(ctx, a, key)
	if !ok {
		return ErrEncryption
	}
	return nil
}
func (m *rpMemory) LoadPreKey(_ context.Context, id uint32) (*record.PreKey, error) {
	if id != 1 || m.one == nil {
		return nil, ErrEncryption
	}
	return m.one, nil
}
func (m *rpMemory) StorePreKey(context.Context, uint32, *record.PreKey) error { return ErrEncryption }
func (m *rpMemory) ContainsPreKey(_ context.Context, id uint32) (bool, error) {
	return id == 1 && m.one != nil, nil
}
func (m *rpMemory) RemovePreKey(_ context.Context, id uint32) error {
	if id != 1 {
		return ErrEncryption
	}
	m.one = nil
	return nil
}
func (m *rpMemory) LoadSignedPreKey(_ context.Context, id uint32) (*record.SignedPreKey, error) {
	if id != 1 || m.signed == nil {
		return nil, ErrEncryption
	}
	return m.signed, nil
}
func (m *rpMemory) LoadSignedPreKeys(context.Context) ([]*record.SignedPreKey, error) {
	if m.signed == nil {
		return nil, nil
	}
	return []*record.SignedPreKey{m.signed}, nil
}
func (m *rpMemory) StoreSignedPreKey(context.Context, uint32, *record.SignedPreKey) error {
	return ErrEncryption
}
func (m *rpMemory) ContainsSignedPreKey(_ context.Context, id uint32) (bool, error) {
	return id == 1 && m.signed != nil, nil
}
func (m *rpMemory) RemoveSignedPreKey(context.Context, uint32) error { return ErrEncryption }
func (m *rpMemory) LoadSession(_ context.Context, a *protocol.SignalAddress) (*record.Session, error) {
	if !m.valid(a) {
		return nil, ErrEncryption
	}
	if m.record == nil {
		return record.NewSession(m.k.ser.Session, m.k.ser.State), nil
	}
	return m.record, nil
}
func (m *rpMemory) GetSubDeviceSessions(context.Context, string) ([]uint32, error) { return nil, nil }
func (m *rpMemory) StoreSession(_ context.Context, a *protocol.SignalAddress, r *record.Session) error {
	if !m.valid(a) {
		return ErrEncryption
	}
	m.record = r
	return nil
}
func (m *rpMemory) ContainsSession(_ context.Context, a *protocol.SignalAddress) (bool, error) {
	return m.valid(a) && m.record != nil, nil
}
func (m *rpMemory) DeleteSession(_ context.Context, a *protocol.SignalAddress) error {
	if !m.valid(a) {
		return ErrEncryption
	}
	m.record = nil
	return nil
}
func (m *rpMemory) DeleteAllSessions(context.Context) error { m.record = nil; return nil }
