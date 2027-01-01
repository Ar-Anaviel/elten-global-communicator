// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"strconv"
	"strings"

	"go.mau.fi/libsignal/ecc"
	"go.mau.fi/libsignal/keys/identity"
	"go.mau.fi/libsignal/keys/prekey"
	"go.mau.fi/libsignal/protocol"
	"go.mau.fi/libsignal/serialize"
	"go.mau.fi/libsignal/session"
	"go.mau.fi/libsignal/state/record"
	"go.mau.fi/libsignal/util/optional"
	"go.mau.fi/whatsmeow/types"
)

// The call has its own one-time keys and two short-lived Signal sessions.
// Never advance, add, remove or mark a messaging session trusted from RP.
// Wire formats: MessengerX call_dtls_auth.go and thrift_compact.go, and
// fbapi-unofficial src/rtc/e2eeState.js (revisions in docs/egk-rozmowy.md).
type rpModes []int16
type rpFeatures []int32
type rpTrust func(context.Context, string, uint16, []byte) bool

func VoiceSupported() bool { return true }

func (c *Core) voiceReady() bool {
	e := c.e2eeClient()
	return e != nil && e.Store != nil && e.Store.ID != nil && e.Store.ID.Device != 0 &&
		e.Store.ID.User == c.Owner() && e.Store.IdentityKey != nil && e.Store.IdentityKey.Pub != nil &&
		e.Store.IdentityKey.Priv != nil && e.Store.Sessions != nil && e.Store.Identities != nil
}

func (c *Core) knownVoiceDevice(ctx context.Context, user string, device uint16, pub []byte) bool {
	if !callNumericID(user) || device == 0 || !validRPPublic(pub) || !c.voiceReady() {
		return false
	}
	e := c.e2eeClient()
	if e == nil {
		return false
	}
	jid := types.JID{User: user, Device: device, Server: types.MessengerServer}
	addr := jid.SignalAddress()
	// IsTrustedIdentity alone also returns true on first use. Require a prior
	// encrypted chat session whose current identity matches that exact device.
	r, err := e.Store.LoadSession(ctx, addr)
	if err != nil || r == nil || r.SessionState() == nil {
		return false
	}
	known := r.SessionState().RemoteIdentityKey()
	if known == nil || known.PublicKey() == nil || !bytes.Equal(known.PublicKey().Serialize(), pub) {
		return false
	}
	ok, err := e.Store.IsTrustedIdentity(ctx, addr, known)
	return err == nil && ok && c.e2eeClient() == e
}

type rpKeys struct {
	owner, peer, local, remote string
	device                     int32
	other                      uint16
	identity                   *identity.KeyPair
	signed, one                *ecc.ECKeyPair
	sig                        [64]byte
	tx, rx                     []byte
	txID, rxID                 uint64
	received                   [32]byte
	trusted                    rpTrust
	pinned                     []byte
	ser                        *serialize.Serializer
	sender, receiver           *rpMemory
	pending                    []byte
}

func newRPKeys(owner, peer string, device int32, id *identity.KeyPair, trusted rpTrust) (*rpKeys, error) {
	if id == nil || device <= 0 || !callNumericID(owner) || !callNumericID(peer) || owner == peer || trusted == nil {
		return nil, ErrEncryption
	}
	k := &rpKeys{owner: owner, peer: peer, device: device, identity: id, trusted: trusted, ser: serialize.NewProtoBufSerializer()}
	var err error
	if k.signed, err = ecc.GenerateKeyPair(); err != nil {
		return nil, err
	}
	if k.one, err = ecc.GenerateKeyPair(); err != nil {
		return nil, err
	}
	k.sig = ecc.CalculateSignature(id.PrivateKey(), k.signed.PublicKey().Serialize())
	var stream [12]byte
	rand.Read(stream[:])
	k.local = owner + ":" + base64.StdEncoding.EncodeToString(stream[:])
	k.txID = 1
	k.tx = make([]byte, rpAudioKeySize)
	rand.Read(k.tx)
	return k, nil
}

func (k *rpKeys) erase() {
	clear(k.tx)
	clear(k.rx)
	clear(k.pinned)
	clear(k.pending)
	if k.sender != nil {
		*k.sender = rpMemory{}
	}
	if k.receiver != nil {
		*k.receiver = rpMemory{}
	}
	*k = rpKeys{}
}

func (k *rpKeys) publicState() ([]byte, error) {
	registration := rpFields{2: int64(0), 3: ""}
	bundle, err := writeRP(rpFields{2: registration, 3: "", 4: k.identity.PublicKey().PublicKey().Serialize(),
		5:  rpFields{2: rpFields{2: k.signed.PublicKey().Serialize(), 3: int32(1)}, 3: k.sig[:]},
		6:  rpFields{2: k.one.PublicKey().Serialize(), 3: int32(1)},
		12: rpFields{2: registration, 3: "", 4: "", 5: rpFields{2: rpFields{2: "", 3: int32(0)}, 3: ""}, 6: rpFields{2: "", 3: int32(0)}}})
	if err != nil {
		return nil, err
	}
	defer clear(bundle)
	return writeRP(rpFields{1: bundle, 2: rpModes{2}, 3: rpFields{1: []rpFields{{1: int16(4), 2: int16(7)}}},
		4: rpFields{1: int16(0), 3: true}, 5: rpFields{1: int16(2)}, 6: k.device, 7: rpMap{}, 8: rpFeatures{0}})
}

func (k *rpKeys) signedSDP(sdp string) ([]byte, error) {
	const marker = "a=fingerprint:"
	var fp string
	for _, line := range strings.Split(sdp, "\r\n") {
		if strings.HasPrefix(line, "a=x-dtls-auth:") {
			return nil, ErrEncryption
		}
		if strings.HasPrefix(line, marker) {
			if fp != "" && fp != line {
				return nil, ErrEncryption
			}
			fp = line
		}
	}
	fields := strings.Fields(strings.TrimPrefix(fp, marker))
	if len(fields) != 2 || fields[0] != "sha-256" || len(fields[1]) != 95 {
		return nil, ErrEncryption
	}
	pub := k.identity.PublicKey().PublicKey().Serialize()
	input := append([]byte("dtls_authentication_context"+k.owner+strconv.Itoa(int(k.device))+"2"+fields[0]+fields[1]), pub...)
	sig := ecc.CalculateSignature(k.identity.PrivateKey(), input)
	auth, err := writeRP(rpFields{1: int32(1), 2: rpFields{1: int16(2), 2: k.device, 3: pub}, 3: sig[:]})
	if err != nil {
		return nil, err
	}
	return []byte(strings.ReplaceAll(sdp, fp+"\r\n", fp+"\r\na=x-dtls-auth:"+base64.StdEncoding.EncodeToString(auth)+"\r\n")), nil
}

func validRPPublic(p []byte) bool {
	return len(p) == 33 && p[0] == 5 && !bytes.Equal(p[1:], make([]byte, 32))
}

func (k *rpKeys) observe(ctx context.Context, state []byte) ([][]byte, error) {
	var v rpFields
	if readRP(state, &v) != nil {
		return nil, ErrEncryption
	}
	defer wipeRP(v)
	endpoints, ok := v[5].(rpMap)
	if !ok && v[5] != nil {
		return nil, ErrEncryption
	}
	return k.observeEndpoints(ctx, endpoints, ok)
}

func (k *rpKeys) observeEndpoints(ctx context.Context, endpoints rpMap, ok bool) ([][]byte, error) {
	var peer string
	var info rpFields
	for name, raw := range endpoints {
		if name == k.local {
			continue
		}
		user, cname, ok := strings.Cut(name, ":")
		if !ok || cname == "" || len(cname) > 128 || strings.ContainsAny(cname, ": \x00\r\n\t") || user != k.peer || peer != "" {
			return nil, ErrEncryption
		}
		peer = name
		info, _ = raw.(rpFields)
	}
	if peer == "" {
		if k.remote != "" && ok {
			return nil, ErrEncryption
		}
		return nil, nil
	}
	device := info.number(3)
	var bundle rpFields
	if device < 1 || device > 65535 || readRP(info.binary(1), &bundle) != nil {
		return nil, ErrEncryption
	}
	defer wipeRP(bundle)
	pub := bundle.binary(4)
	if !validRPPublic(pub) || !k.trusted(ctx, k.peer, uint16(device), pub) {
		return nil, ErrEncryption
	}
	if k.remote != "" {
		if peer != k.remote || uint16(device) != k.other || !bytes.Equal(pub, k.pinned) {
			return nil, ErrEncryption
		}
		return nil, nil
	}
	signed := bundle.fields(5)
	spk, opk := signed.fields(2), bundle.fields(6)
	if !validRPPublic(spk.binary(2)) || !validRPPublic(opk.binary(2)) || len(signed.binary(3)) != 64 ||
		spk.number(3) < 0 || spk.number(3) > 0xffffffff || opk.number(3) < 0 || opk.number(3) > 0xffffffff {
		return nil, ErrEncryption
	}
	identityPoint, err := ecc.DecodePoint(pub, 0)
	if err != nil {
		return nil, ErrEncryption
	}
	sp, err := ecc.DecodePoint(spk.binary(2), 0)
	if err != nil {
		return nil, ErrEncryption
	}
	op, err := ecc.DecodePoint(opk.binary(2), 0)
	if err != nil {
		return nil, ErrEncryption
	}
	var signature [64]byte
	copy(signature[:], signed.binary(3))
	pk := prekey.NewBundle(0, 1, optional.NewOptionalUint32(uint32(opk.number(3))), uint32(spk.number(3)), op, sp, signature, identity.NewKey(identityPoint))
	k.remote, k.other, k.pinned = peer, uint16(device), bytes.Clone(pub)
	k.sender = &rpMemory{k: k}
	k.receiver = &rpMemory{k: k, one: record.NewPreKey(1, k.one, k.ser.PreKeyRecord), signed: record.NewSignedPreKey(1, 0, k.signed, k.sig, k.ser.SignedPreKeyRecord)}
	b, _ := k.sender.builder()
	if b.ProcessBundle(ctx, pk) != nil {
		return nil, ErrEncryption
	}
	if len(k.pending) > 0 {
		data := k.pending
		k.pending = nil
		defer clear(data)
		if k.receive(ctx, data) != nil {
			return nil, ErrEncryption
		}
	}
	wrapped, err := k.wrapSenderKey(ctx)
	if err != nil {
		return nil, err
	}
	return [][]byte{wrapped}, nil
}

func (k *rpKeys) wrapSenderKey(ctx context.Context) ([]byte, error) {
	b, addr := k.sender.builder()
	ct, err := session.NewCipher(b, addr).Encrypt(ctx, k.tx)
	if err != nil {
		return nil, ErrEncryption
	}
	ciphertext := ct.Serialize()
	defer clear(ciphertext)
	body := rpFields{1: int64(k.txID), 2: ciphertext}
	switch ct.Type() {
	case protocol.WHISPER_TYPE:
		return writeRP(rpFields{1: k.local, 2: body})
	case protocol.PREKEY_TYPE:
		body[3] = int64(7)
		inner, err := writeRP(body)
		if err != nil {
			return nil, err
		}
		defer clear(inner)
		return writeRP(rpFields{1: k.local, 3: rpFields{2: inner, 3: int16(2), 4: int64(1), 5: ""}})
	}
	return nil, ErrEncryption
}

func (k *rpKeys) receive(ctx context.Context, payload []byte) error {
	if len(payload) == 0 || len(payload) > 32768 {
		return ErrEncryption
	}
	if k.remote == "" {
		if k.pending != nil && !bytes.Equal(k.pending, payload) {
			return ErrEncryption
		}
		if k.pending == nil {
			k.pending = bytes.Clone(payload)
		}
		return nil
	}
	var frame rpFields
	if readRP(payload, &frame) != nil {
		return ErrEncryption
	}
	defer wipeRP(frame)
	if frame.text(1) != k.remote || !k.trusted(ctx, k.peer, k.other, k.pinned) || (frame[3] == nil) == (frame[2] == nil) {
		return ErrEncryption
	}
	var data []byte
	var err error
	id := frame.fields(2).number(1)
	if frame[3] != nil {
		var pre rpFields
		if readRP(frame.fields(3).binary(2), &pre) != nil {
			return ErrEncryption
		}
		defer wipeRP(pre)
		id = pre.number(1)
		if len(pre.binary(2)) < 2 {
			return ErrEncryption
		}
		msg, e := protocol.NewPreKeySignalMessageFromBytes(pre.binary(2), k.ser.PreKeySignalMessage, k.ser.SignalMessage)
		if e != nil || msg.IdentityKey() == nil || !bytes.Equal(msg.IdentityKey().PublicKey().Serialize(), k.pinned) {
			return ErrEncryption
		}
		b, addr := k.receiver.builder()
		data, err = session.NewCipher(b, addr).DecryptMessage(ctx, msg)
	} else {
		buf := frame.fields(2).binary(2)
		if len(buf) < 2 {
			return ErrEncryption
		}
		msg, e := protocol.NewSignalMessageFromBytes(buf, k.ser.SignalMessage)
		if e != nil {
			return ErrEncryption
		}
		dest := k.sender
		if k.receiver.record != nil {
			dest = k.receiver
		}
		b, addr := dest.builder()
		data, err = session.NewCipher(b, addr).Decrypt(ctx, msg)
	}
	if err != nil || len(data) != 32 || bytes.Equal(data, k.tx) || k.rx != nil {
		clear(data)
		return ErrEncryption
	}
	if id < 1 {
		id = 1
	}
	k.rxID = uint64(id)
	k.received = sha256.Sum256(payload)
	k.rx = data
	return nil
}
