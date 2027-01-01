package sessionvault

import "io"

// A key is 64 hex digits, optionally followed by a newline. Keep one
// extra byte to detect overflow without reallocating a secret-bearing slice.
type toolOutput struct {
	data [66]byte
	n    int
}

func (b *toolOutput) bytes() []byte { return b.data[:b.n] }

func (b *toolOutput) Write(p []byte) (int, error) {
	if len(p) >= len(b.data)-b.n {
		return 0, ErrStorage
	}
	b.n += copy(b.data[b.n:], p)
	return len(p), nil
}

// os/exec copies pipe output with io.Copy. Read straight into the owned
// array so the caller can wipe it without leaving a second transfer buffer.
func (b *toolOutput) ReadFrom(r io.Reader) (int64, error) {
	start := b.n
	for {
		n, err := r.Read(b.data[b.n:])
		b.n += n
		if b.n == len(b.data) {
			return int64(b.n - start), ErrStorage
		}
		if err == io.EOF {
			return int64(b.n - start), nil
		}
		if err != nil {
			return int64(b.n - start), err
		}
	}
}
