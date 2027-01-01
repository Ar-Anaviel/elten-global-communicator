package main

import (
	"bytes"
	"egc.local/sessionvault/voiceipc"
	"encoding/json"
	"io"
	"testing"
)

type mediaWriteProbe struct {
	captured []byte
	partial  bool
}

func (w *mediaWriteProbe) Write(p []byte) (int, error) {
	w.captured = p
	if w.partial {
		return 1, nil
	}
	return len(p), nil
}

func TestMediaReplyClearsBothBuffersAfterWrite(t *testing.T) {
	for _, partial := range []bool{false, true} {
		data := []byte{1, 2, 255}
		writer := &mediaWriteProbe{partial: partial}
		err := voiceipc.WriteMedia(writer, response{"data": data, "ok": true}, data)
		if partial && err != io.ErrShortWrite || !partial && err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(data, make([]byte, len(data))) || len(writer.captured) == 0 ||
			!bytes.Equal(writer.captured, make([]byte, len(writer.captured))) {
			t.Fatal("media left in output buffers")
		}
	}
	var dst bytes.Buffer
	if err := voiceipc.WriteMedia(&dst, response{"id": "test", "ok": true}, []byte("hello")); err != nil {
		t.Fatal(err)
	}
	var reply struct {
		ID   string
		Data []byte
		OK   bool
	}
	if json.Unmarshal(dst.Bytes(), &reply) != nil || !reply.OK || string(reply.Data) != "hello" ||
		reply.ID != "test" || !bytes.HasSuffix(dst.Bytes(), []byte("\n")) {
		t.Fatal("invalid pipe message")
	}
}
