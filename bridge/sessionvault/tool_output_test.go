package sessionvault

import (
	"bytes"
	"io"
	"testing"
	"testing/iotest"
)

func TestKeyOutputHasOneBoundedBuffer(t *testing.T) {
	for _, size := range []int{0, 64, 65, 66, 4096} {
		data := bytes.Repeat([]byte("a"), size)
		for _, reader := range []io.Reader{bytes.NewReader(data), iotest.OneByteReader(bytes.NewReader(data))} {
			var b toolOutput
			_, err := io.Copy(&b, reader)
			if size >= len(b.data) {
				if err != ErrStorage {
					t.Fatal("oversized tool output accepted")
				}
			} else if err != nil || !bytes.Equal(b.bytes(), data) {
				t.Fatal("output truncated", err)
			}
			clear(b.bytes())
			if b.data != [66]byte{} {
				t.Fatal("tool output retained")
			}
		}
	}
}
