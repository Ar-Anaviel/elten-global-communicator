// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"math"
	"sync"
	"testing"
)

func rpAudioTestChain() []byte {
	chain := make([]byte, rpAudioKeySize)
	for i := range chain {
		chain[i] = byte(i + 1)
	}
	return chain
}

func rpAudioTestFrame(t *testing.T, data string) []byte {
	t.Helper()
	p, err := hex.DecodeString(data)
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestRPAudioSyntheticVectors(t *testing.T) {
	// Synthetic 20 ms Opus silence. Values generated independently with
	// OpenSSL 3.6.4 HKDF-SHA256 and AES-128-GCM-64 using the MessengerX
	// trailer format. No recorded audio or account keys are involved.
	opus := []byte{0xf8, 0xff, 0xfe}
	var tx, rx rpAudioKey
	if tx.init(rpAudioTestChain(), 1) != nil || rx.init(rpAudioTestChain(), 1) != nil {
		t.Fatal("key initialisation")
	}
	for _, v := range []struct {
		id, counter uint64
		frame       string
	}{
		{1, 0, "c0ead12b1d3818fc902c84010003"},
		{1, 1, "2a1f758d870f859dd2ffbc010103"},
		{1, 320, "718101d870f75bf0500a0201c00204"},
		{1, 321, "0b56fcbb84f7779131fc5901c10204"},
		{3, 0, "4f2d1a7aab684c1baeba61030003"},
		{3, 1, "fe7802209f5c9750b2d173030103"},
	} {
		frame := rpAudioTestFrame(t, v.frame)
		p, err := rx.open(frame)
		if err != nil || !bytes.Equal(p, opus) || rx.id != v.id || rx.counter != v.counter {
			t.Fatalf("opening vector %d/%d: %v", v.id, v.counter, err)
		}
		if _, err := rx.open(frame); err != errRPAudioReplay {
			t.Fatal("duplicate accepted")
		}
		if v.counter == 0 {
			continue
		}
		for tx.id < v.id {
			if tx.init(tx.next[:], tx.id+1) != nil {
				t.Fatal("test ratchet")
			}
		}
		tx.counter = v.counter - 1
		out, err := tx.seal(opus)
		if err != nil || !bytes.Equal(out, frame) {
			t.Fatalf("sealing vector %d/%d: %v", v.id, v.counter, err)
		}
	}
	if _, err := rx.open(rpAudioTestFrame(t, "4ca426cf51548e369aee4602c00204")); err != errRPAudioReplay {
		t.Fatal("accepted packet from previous key")
	}
	tx.counter = rpAudioKeyLimit - 1
	if _, err := tx.seal(opus); err != ErrEncryption {
		t.Fatal("sender key exhausted")
	}
}

func TestRPAudioAuthenticationBeforeDecode(t *testing.T) {
	a, err := newRPAudio(bytes.Repeat([]byte{0x41}, rpAudioKeySize), rpAudioTestChain())
	if err != nil {
		t.Fatal(err)
	}
	defer a.close()
	frame := rpAudioTestFrame(t, "718101d870f75bf0500a0201c00204")
	for i := range frame {
		bad := bytes.Clone(frame)
		bad[i] ^= 1
		if p, err := a.decode(bad); err == nil || p != nil {
			t.Fatalf("accepted modified byte %d", i)
		}
		if p, err := a.decode(frame[:i]); err == nil || p != nil {
			t.Fatalf("accepted truncated packet of length %d", i)
		}
	}
	for _, bad := range [][]byte{
		make([]byte, rpAudioMaxOpus+rpAudioTagSize+rpAudioMaxTrailer+1),
		rpAudioTestFrame(t, "4f2d1a7aab684c1baeba60030003"),
		rpAudioTestFrame(t, "4f2d1a7aab684c1baeba61230003"),
		rpAudioTestFrame(t, "4f2d1a7aab684c1baeba6181000004"),
		rpAudioTestFrame(t, "4f2d1a7aab684c1baeba6101800004"),
	} {
		if p, err := a.decode(bad); err == nil || p != nil {
			t.Fatal("accepted invalid packet")
		}
	}
	if a.rx.id != 1 || a.rx.started {
		t.Fatal("unverified input changed receive state")
	}
	pcm, err := a.decode(frame)
	if err != nil || len(pcm) != 1920 {
		t.Fatalf("valid frame after invalid input: %v", err)
	}
	if pcm, err := a.decode(frame); err != errRPAudioReplay || pcm != nil {
		t.Fatal("duplicate produced sound")
	}
}

func TestRPAudioPrivateDuplex(t *testing.T) {
	tx, rx := rpAudioTestChain(), bytes.Repeat([]byte{0x42}, rpAudioKeySize)
	a, err := newRPAudio(tx, rx)
	if err != nil {
		t.Fatal(err)
	}
	defer a.close()
	b, err := newRPAudio(rx, tx)
	if err != nil {
		t.Fatal(err)
	}
	defer b.close()
	clear(tx)
	clear(rx)
	pcm := make([]byte, 1920)
	for i := 0; i < len(pcm)/2; i++ {
		v := int16(12000 * math.Sin(float64(i)*2*math.Pi*500/48000))
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16(v))
	}
	var wg sync.WaitGroup
	send := func(from, to *rpAudio) {
		for range 10 {
			wire, err := from.encode(pcm)
			if err != nil || len(wire) == 0 {
				t.Errorf("encoding: %v", err)
				return
			}
			copyOfWire := bytes.Clone(wire)
			if audio, err := from.decode(wire); err == nil || audio != nil {
				t.Error("reflected packet accepted")
				return
			}
			out, err := to.decode(wire)
			if err != nil || len(out) != len(pcm) || !bytes.Equal(copyOfWire, wire) {
				t.Errorf("decoding: %v", err)
				return
			}
			if bytes.Equal(out, make([]byte, len(out))) {
				t.Error("silent output")
				return
			}
		}
	}
	wg.Go(func() { send(a, b) })
	wg.Go(func() { send(b, a) })
	wg.Wait()
}

func TestRPAudioLifetime(t *testing.T) {
	chain := rpAudioTestChain()
	for _, wrong := range [][]byte{nil, chain[:31], chain, make([]byte, 32)} {
		if a, err := newRPAudio(chain, wrong); err == nil || a != nil {
			t.Fatal("invalid receive key")
		}
		if a, err := newRPAudio(wrong, chain); err == nil || a != nil {
			t.Fatal("invalid send key")
		}
	}
	a, err := newRPAudio(chain, bytes.Repeat([]byte{0x30}, rpAudioKeySize))
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range []int{0, 1, 1919, 1921} {
		if p, err := a.encode(make([]byte, n)); err == nil || p != nil || a.tx.counter != 0 {
			t.Fatal("accepted invalid PCM")
		}
	}
	a.close()
	a.close()
	if a.tx != (rpAudioKey{}) || a.rx != (rpAudioKey{}) || a.encoder != nil || a.decoder != nil {
		t.Fatal("audio state retained")
	}
	if p, err := a.encode(make([]byte, 1920)); err == nil || p != nil {
		t.Fatal("encoded after close")
	}
	if p, err := a.decode(rpAudioTestFrame(t, "c0ead12b1d3818fc902c84010003")); err == nil || p != nil {
		t.Fatal("decoded after close")
	}
}
