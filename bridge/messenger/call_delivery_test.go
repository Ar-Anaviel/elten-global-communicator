package main

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"
	"testing/synctest"

	"egc.local/messenger/libhermes"
)

type blockedCallInbox struct {
	mockInbox
	started, returned chan struct{}
}

func (b *blockedCallInbox) SetCallHandler(send func(libhermes.CallEvent)) {
	if send == nil {
		<-b.returned
		return
	}
	go func() {
		defer close(b.returned)
		send(libhermes.CallEvent{Event: "call", State: "incoming"})
	}()
	<-b.started
}

type blockedCallWriter struct {
	bytes.Buffer
	started, resume chan struct{}
}

func (w *blockedCallWriter) Write(data []byte) (int, error) {
	if bytes.Contains(data, []byte(`"event":"call"`)) {
		close(w.started)
		<-w.resume
	}
	return w.Buffer.Write(data)
}

func TestCallWriteDoesNotBlockInboxCleanup(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		box := &blockedCallInbox{started: make(chan struct{}), returned: make(chan struct{})}
		s := server{ops: operations{resume: func(context.Context, string) (inbox, error) { return box, nil }}}
		output := &blockedCallWriter{started: box.started, resume: make(chan struct{})}
		input := "{\"op\":\"resume\",\"profile\":\"" + sampleProfile + "\"}\n{\"op\":\"close\"}\n"
		go s.serve(strings.NewReader(input), output)
		synctest.Wait()
		if box.closed != 1 || s.box != nil {
			t.Error("callback kept the session open while the reader was stalled")
		}
		close(output.resume)
		synctest.Wait()
		lines := bytes.Split(bytes.TrimSpace(output.Bytes()), []byte("\n"))
		var call response
		if len(lines) != 3 || !bytes.Contains(lines[0], []byte(`"step":"ready"`)) ||
			json.Unmarshal(lines[1], &call) != nil || call["event"] != "call" || string(lines[2]) != `{"ok":true}` {
			t.Fatal("missing or reordered frame on close")
		}
	})
}
