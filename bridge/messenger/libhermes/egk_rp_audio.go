// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"sync"

	"github.com/thesyncim/gopus"
)

const (
	rpAudioRate    = 48000
	rpAudioSamples = rpAudioRate / 50
	rpAudioMaxOpus = 1500
	rpAudioMaxPCM  = rpAudioRate * 120 / 1000
)

var (
	errRPAudioReplay = errors.New("late or duplicate call audio")
	errRPAudioCodec  = errors.New("invalid call audio")
)

// A single private call owns its codecs and both key chains. Reusing an
// outgoing chain in a new call would reset the frame counter for that key.
type rpAudio struct {
	mu      sync.Mutex
	encoder *gopus.Encoder
	decoder *gopus.Decoder
	tx, rx  rpAudioKey
}

func newRPAudio(tx, rx []byte) (*rpAudio, error) {
	if len(tx) != rpAudioKeySize || len(rx) != rpAudioKeySize || subtle.ConstantTimeCompare(tx, rx) == 1 {
		return nil, ErrEncryption
	}
	var a rpAudio
	if err := a.tx.init(tx, 1); err != nil {
		return nil, err
	}
	if err := a.rx.init(rx, 1); err != nil {
		a.close()
		return nil, err
	}
	var err error
	a.encoder, err = gopus.NewEncoder(gopus.EncoderConfig{SampleRate: rpAudioRate, Channels: 1, Application: gopus.ApplicationVoIP})
	if err != nil || a.encoder.SetBitrate(32000) != nil {
		a.close()
		return nil, errRPAudioCodec
	}
	a.decoder, err = gopus.NewDecoder(gopus.DefaultDecoderConfig(rpAudioRate, 1))
	if err != nil {
		a.close()
		return nil, errRPAudioCodec
	}
	return &a, nil
}

func (a *rpAudio) encode(pcm []byte) ([]byte, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.encoder == nil || len(pcm) != 2*rpAudioSamples {
		return nil, errRPAudioCodec
	}
	var samples [rpAudioSamples]int16
	defer clear(samples[:])
	for i := range samples {
		samples[i] = int16(binary.LittleEndian.Uint16(pcm[2*i:]))
	}
	var packet [rpAudioMaxOpus]byte
	defer clear(packet[:])
	n, err := a.encoder.EncodeInt16(samples[:], packet[:])
	if err != nil || n <= 0 || n > len(packet) {
		return nil, errRPAudioCodec
	}
	return a.tx.seal(packet[:n])
}

func (a *rpAudio) decode(payload []byte) ([]byte, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.decoder == nil {
		return nil, errRPAudioCodec
	}
	packet, err := a.rx.open(payload)
	if err != nil {
		return nil, err
	}
	defer clear(packet)
	var samples [rpAudioMaxPCM]int16
	defer clear(samples[:])
	n, err := a.decoder.DecodeInt16(packet, samples[:])
	if err != nil || n <= 0 || n > len(samples) {
		return nil, errRPAudioCodec
	}
	pcm := make([]byte, n*2)
	for i, sample := range samples[:n] {
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16(sample))
	}
	return pcm, nil
}

func (a *rpAudio) close() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.tx, a.rx = rpAudioKey{}, rpAudioKey{}
	if a.encoder != nil {
		a.encoder.Reset()
		a.encoder = nil
	}
	if a.decoder != nil {
		a.decoder.Reset()
		a.decoder = nil
	}
}
