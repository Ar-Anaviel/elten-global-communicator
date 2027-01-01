// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"go.mau.fi/libsignal/ecc"
	"go.mau.fi/libsignal/keys/identity"
	"testing"
)

func rpIdentity(t *testing.T) *identity.KeyPair {
	t.Helper()
	id, err := ecc.GenerateKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	return identity.NewKeyPair(identity.NewKey(id.PublicKey()), id.PrivateKey())
}
func rpPair(t *testing.T) (*rpKeys, *rpKeys) {
	t.Helper()
	a, b := rpIdentity(t), rpIdentity(t)
	trust := func(_ context.Context, user string, d uint16, p []byte) bool {
		return (user == "10" && d == 5 && bytes.Equal(a.PublicKey().PublicKey().Serialize(), p)) ||
			(user == "20" && d == 6 && bytes.Equal(b.PublicKey().PublicKey().Serialize(), p))
	}
	first, err := newRPKeys("10", "20", 5, a, trust)
	if err != nil {
		t.Fatal(err)
	}
	second, err := newRPKeys("20", "10", 6, b, trust)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(first.erase)
	t.Cleanup(second.erase)
	return first, second
}
func rpState(t *testing.T, other *rpKeys, device int32, endpoint string) []byte {
	t.Helper()
	raw, err := other.publicState()
	if err != nil {
		t.Fatal(err)
	}
	var payload rpFields
	if readRP(raw, &payload) != nil {
		t.Fatal("client state")
	}
	data, err := writeRP(rpFields{5: rpMap{endpoint: rpFields{1: payload.binary(1), 3: device}}})
	if err != nil {
		t.Fatal(err)
	}
	return data
}
func TestRPAuthenticatedSession(t *testing.T) {
	a, b := rpPair(t)
	ctx := t.Context()
	left, err := a.observe(ctx, rpState(t, b, b.device, b.local))
	if err != nil || len(left) != 1 {
		t.Fatal("first peer", err)
	}
	if err := b.receive(ctx, left[0]); err != nil || b.rx != nil {
		t.Fatal("early envelope not held", err)
	}
	right, err := b.observe(ctx, rpState(t, a, a.device, a.local))
	if err != nil || len(right) != 1 {
		t.Fatal("second peer", err)
	}
	if err = a.receive(ctx, right[0]); err != nil {
		t.Fatal("decode", err)
	}
	if !bytes.Equal(a.tx, b.rx) || !bytes.Equal(b.tx, a.rx) || bytes.Equal(a.tx, b.tx) {
		t.Fatal("direction keys")
	}
	if err = a.receive(ctx, right[0]); err == nil {
		t.Fatal("duplicate key accepted")
	}
	if res, e := b.observe(ctx, rpState(t, a, a.device, a.local)); e != nil || len(res) != 0 {
		t.Fatal("duplicate sync")
	}
	prev := a.tx
	a.erase()
	if !bytes.Equal(prev, make([]byte, 32)) || a.sender != nil || a.identity != nil {
		t.Fatal("call memory retained")
	}
}
func TestRPAuthenticationFailure(t *testing.T) {
	a, b := rpPair(t)
	_, unknown := rpPair(t)
	for _, raw := range [][]byte{rpState(t, b, 7, b.local), rpState(t, b, 6, "44:xx"), rpState(t, unknown, 6, unknown.local)} {
		if res, err := a.observe(t.Context(), raw); err == nil || len(res) > 0 {
			t.Fatal("unknown device")
		}
	}
	b.sig[31] ^= 4
	if res, err := a.observe(t.Context(), rpState(t, b, 6, b.local)); err == nil || len(res) > 0 {
		t.Fatal("invalid signature")
	}
}
