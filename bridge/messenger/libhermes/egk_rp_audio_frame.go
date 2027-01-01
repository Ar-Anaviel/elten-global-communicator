// SPDX-License-Identifier: AGPL-3.0-or-later
// Adapted for voice only from MessengerX (MN1356), 21 December 2026.
// https://github.com/MN1356/MessengerX/blob/7f216034389adbdd6f2f74a65cb48792b764dbac/backend/internal/client/call_sframe.go
// EGK uses crypto/hkdf and crypto/cipher, rejects replays, and retains only
// the last authenticated receive key and the seed for its successor.
package libhermes

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
)

const (
	rpAudioKeySize    = 32
	rpAudioTagSize    = 8
	rpAudioMaxTrailer = 2*binary.MaxVarintLen64 + 1
	rpAudioMaxAdvance = 32
	rpAudioKeyLimit   = 1 << 32
)

type rpAudioKey struct {
	block       cipher.Block
	gcm         cipher.AEAD
	salt        [12]byte
	next        [rpAudioKeySize]byte
	id, counter uint64
	started     bool
}

func (k *rpAudioKey) init(chain []byte, id uint64) error {
	var zero [rpAudioKeySize]byte
	if len(chain) != rpAudioKeySize || subtle.ConstantTimeCompare(chain, zero[:]) == 1 || id == 0 {
		return ErrEncryption
	}
	material, err := hkdf.Key(sha256.New, chain, nil, "", aes.BlockSize+len(k.salt)+len(k.next))
	if err != nil {
		return ErrEncryption
	}
	defer clear(material)
	block, err := aes.NewCipher(material[:aes.BlockSize])
	if err != nil {
		return ErrEncryption
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return ErrEncryption
	}
	*k = rpAudioKey{block: block, gcm: gcm, id: id}
	copy(k.salt[:], material[aes.BlockSize:])
	copy(k.next[:], material[aes.BlockSize+len(k.salt):])
	return nil
}

func (k *rpAudioKey) nonce(counter uint64) [12]byte {
	n := k.salt
	binary.BigEndian.PutUint64(n[4:], binary.BigEndian.Uint64(n[4:])^counter)
	return n
}

func (k *rpAudioKey) seal(packet []byte) ([]byte, error) {
	if k.gcm == nil || k.counter >= rpAudioKeyLimit-1 || len(packet) == 0 || len(packet) > rpAudioMaxOpus {
		return nil, ErrEncryption
	}
	k.counter++
	var trailer [rpAudioMaxTrailer]byte
	aad := binary.AppendUvarint(trailer[:0], k.id)
	aad = binary.AppendUvarint(aad, k.counter)
	aad = append(aad, byte(len(aad)+1))
	nonce := k.nonce(k.counter)
	defer clear(nonce[:])
	out := make([]byte, 0, len(packet)+k.gcm.Overhead()+len(aad))
	out = k.gcm.Seal(out, nonce[:], packet, aad)
	n := len(packet) + rpAudioTagSize
	clear(out[n:])
	return append(out[:n], aad...), nil
}

func (k *rpAudioKey) open(frame []byte) ([]byte, error) {
	if k.gcm == nil || len(frame) < rpAudioTagSize+4 || len(frame) > rpAudioMaxOpus+rpAudioTagSize+rpAudioMaxTrailer {
		return nil, ErrEncryption
	}
	size := int(frame[len(frame)-1])
	n := len(frame) - size - rpAudioTagSize
	if size < 3 || size > rpAudioMaxTrailer || n < 1 || n > rpAudioMaxOpus {
		return nil, ErrEncryption
	}
	aad := frame[len(frame)-size:]
	id, i := binary.Uvarint(aad[:size-1])
	if i <= 0 || id == 0 || (i > 1 && aad[i-1] == 0) {
		return nil, ErrEncryption
	}
	counter, j := binary.Uvarint(aad[i : size-1])
	if j <= 0 || i+j != size-1 || (j > 1 && aad[i+j-1] == 0) || counter >= rpAudioKeyLimit {
		return nil, ErrEncryption
	}
	if id < k.id || id == k.id && k.started && counter <= k.counter {
		return nil, errRPAudioReplay
	}
	if id-k.id > rpAudioMaxAdvance {
		return nil, ErrEncryption
	}

	// Do not rotate or advance replay state on an unauthenticated trailer.
	candidate := *k
	defer func() { candidate = rpAudioKey{} }()
	for candidate.id < id {
		if err := candidate.init(candidate.next[:], candidate.id+1); err != nil {
			return nil, err
		}
	}

	// Messenger uses AES-128-GCM-64. Go's GCM.Open only accepts tags of
	// at least 12 bytes. Keep tentative plaintext private, reproduce the
	// sealed packet with the standard library, and verify all ciphertext
	// and all eight protocol tag bytes before exposing any Opus data.
	nonce := candidate.nonce(counter)
	defer clear(nonce[:])
	var iv [aes.BlockSize]byte
	defer clear(iv[:])
	copy(iv[:], nonce[:])
	binary.BigEndian.PutUint32(iv[12:], 2)
	packet := make([]byte, n)
	cipher.NewCTR(candidate.block, iv[:]).XORKeyStream(packet, frame[:n])
	sealed := candidate.gcm.Seal(nil, nonce[:], packet, aad)
	defer clear(sealed)
	end := n + rpAudioTagSize
	if subtle.ConstantTimeCompare(sealed[:end], frame[:end]) != 1 {
		clear(packet)
		return nil, ErrEncryption
	}
	candidate.counter, candidate.started = counter, true
	*k = candidate
	return packet, nil
}
