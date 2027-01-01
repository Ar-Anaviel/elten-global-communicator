package transfer

import (
	"context"
	"errors"
	"io"
	"os"
	"testing"
)

func TestFileCancellation(t *testing.T) {
	handle, err := os.CreateTemp(t.TempDir(), "transfer-")
	if err != nil {
		t.Fatal(err)
	}
	defer handle.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	file := File{File: handle, Context: ctx}
	if _, ok := any(file).(io.Closer); ok {
		t.Fatal("HTTP client can prematurely close a transfer")
	}
	if _, err := file.Write([]byte("abc")); err != nil {
		t.Fatal(err)
	}
	if _, err := file.WriteAt([]byte("z"), 0); err != nil {
		t.Fatal(err)
	}
	if err := file.Truncate(2); err != nil {
		t.Fatal(err)
	}
	if stat, err := file.Stat(); err != nil || stat.Size() != 2 {
		t.Fatal("file size", err)
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 2)
	if _, err := file.Read(buf); err != nil || string(buf) != "zb" {
		t.Fatal("data", err)
	}
	if _, err := file.ReadAt(buf, 0); err != nil || string(buf) != "zb" {
		t.Fatal("positional read", err)
	}
	cancel()
	check := func(err error) {
		t.Helper()
		if !errors.Is(err, context.Canceled) {
			t.Fatal("ignored cancellation", err)
		}
	}
	_, err = file.Read(buf)
	check(err)
	_, err = file.ReadAt(buf, 0)
	check(err)
	_, err = file.Write(buf)
	check(err)
	_, err = file.WriteAt(buf, 0)
	check(err)
	_, err = file.Seek(0, io.SeekStart)
	check(err)
	check(file.Truncate(0))
	_, err = file.Stat()
	check(err)
	if _, err := handle.ReadAt(buf, 0); err != nil || string(buf) != "zb" {
		t.Fatal("cancelled transfer changed the file", err)
	}
}
