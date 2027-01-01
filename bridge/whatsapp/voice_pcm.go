package main

import (
	"encoding/binary"
	"io"
	"math"
	"sync"
)

// EGK exchanges 20 ms of signed mono 48 kHz PCM. The WhatsApp engine works
// with floats at 16 kHz, typically three such intervals per codec frame.
const (
	pcmBytes   = 1920
	voiceBlock = 320
	voiceFrame = 3 * voiceBlock
	queueSize  = 2 * voiceFrame
)

type pcmQueue struct {
	samples [queueSize]float32
	n       int
}

func (q *pcmQueue) reset() { clear(q.samples[:]); q.n = 0 }
func (q *pcmQueue) append(data []float32) {
	if len(data) > queueSize {
		data = data[len(data)-queueSize:]
	}
	if over := q.n + len(data) - queueSize; over > 0 {
		q.n = copy(q.samples[:], q.samples[over:q.n])
	}
	q.n += copy(q.samples[q.n:], data)
}

func (q *pcmQueue) take(out []float32) {
	n := copy(out, q.samples[:q.n])
	q.n = copy(q.samples[:], q.samples[n:q.n])
	clear(q.samples[q.n : q.n+n])
}

type voicePCM struct {
	mu       sync.Mutex
	closed   bool
	tx, rx   pcmQueue
	previous float32
	filter   [27]float64
}

// Low-pass before decimation. Windowed sinc, 7 kHz cutoff, unit DC gain.
var decimator = func() (h [27]float64) {
	total := 0.0
	for i := range h {
		x := float64(i - 13)
		v := 14.0 / 48.0
		if x != 0 {
			v = math.Sin(math.Pi*x*v) / (math.Pi * x)
		}
		h[i] = v * (0.54 + 0.46*math.Cos(math.Pi*x/13))
		total += h[i]
	}
	for i := range h {
		h[i] /= total
	}
	return
}()

func (p *voicePCM) exchange(raw *documentBytes) []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	if raw == nil {
		// Muting must also silence buffered samples which the codec has not consumed.
		p.tx.reset()
		clear(p.filter[:])
	} else {
		var frame [voiceBlock]float32
		for i := range frame {
			copy(p.filter[:], p.filter[3:])
			for j := 0; j < 3; j++ {
				p.filter[24+j] = float64(int16(binary.LittleEndian.Uint16((*raw)[6*i+2*j:]))) / 32768
			}
			sample := 0.0
			for k, h := range decimator {
				sample += h * p.filter[k]
			}
			frame[i] = float32(min(1, max(-1, sample)))
		}
		p.tx.append(frame[:])
		clear(frame[:])
	}
	if p.rx.n < voiceBlock {
		return nil
	}
	out := make([]byte, pcmBytes)
	var frame [voiceBlock]float32
	p.rx.take(frame[:])
	for i, v := range frame {
		if math.IsNaN(float64(v)) {
			v = 0
		}
		v = min(1, max(-1, v))
		for j := 0; j < 3; j++ {
			y := p.previous + (v-p.previous)*float32(j+1)/3
			binary.LittleEndian.PutUint16(out[6*i+2*j:], uint16(int16(min(32767, max(-32768, y*32768)))))
		}
		p.previous = v
	}
	clear(frame[:])
	return out
}

func (p *voicePCM) ReadFrame() ([]float32, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil, io.EOF
	}
	out := make([]float32, voiceFrame)
	p.tx.take(out)
	return out, nil
}

func (p *voicePCM) WriteFrame(in []float32) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return io.ErrClosedPipe
	}
	p.rx.append(in)
	return nil
}

func (p *voicePCM) Close() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closed = true
	p.tx.reset()
	p.rx.reset()
	clear(p.filter[:])
	p.previous = 0
	return nil
}
