package main

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"

	"egc.local/messenger/libhermes"
)

type callTestInbox struct {
	mockInbox
	emit    func(libhermes.CallEvent)
	content string
	done    chan struct{}
}

func (b *callTestInbox) SetCallHandler(send func(libhermes.CallEvent)) {
	if send == nil && b.done != nil {
		<-b.done
	}
	b.emit = send
}

func (b *callTestInbox) Handle(context.Context, []byte) response {
	return response{"ok": true, "data": b.content}
}

// Interrupt a large media frame at the point where a second writer would
// corrupt it. A call must be a complete independent line before close.
type splitMediaWriter struct {
	bytes.Buffer
	box *callTestInbox
}

func (w *splitMediaWriter) Write(data []byte) (int, error) {
	if len(data) < len(w.box.content) || w.box.emit == nil {
		return w.Buffer.Write(data)
	}
	n := len(data) / 2
	w.Buffer.Write(data[:n])
	w.box.done = make(chan struct{})
	started := make(chan struct{})
	go func() {
		defer close(w.box.done)
		close(started)
		w.box.emit(libhermes.CallEvent{
			Event: "call", ID: strings.Repeat("a", 64), State: "incoming", Time: 1234,
		})
	}()
	<-started
	w.Buffer.Write(data[n:])
	return len(data), nil
}

func TestCallStreamFramesDuringMediaReply(t *testing.T) {
	for _, closeRequest := range []string{"", "{\"op\":\"close\"}\n"} {
		box := &callTestInbox{content: strings.Repeat("A", 1<<20)}
		s := server{ops: operations{resume: func(context.Context, string) (inbox, error) { return box, nil }}}
		writer := &splitMediaWriter{box: box}
		input := `{"op":"resume","profile":"` + sampleProfile + `"}` + "\n" +
			`{"op":"media","account":"123","chat":"456","id":"abc"}` + "\n" + closeRequest
		s.serve(strings.NewReader(input), writer)
		if box.emit != nil || box.closed != 1 {
			t.Fatal("stream still open")
		}
		lines := bytes.Split(bytes.TrimSpace(writer.Bytes()), []byte("\n"))
		want := 3
		if closeRequest != "" {
			want++
		}
		if len(lines) != want {
			t.Fatalf("got %d lines", len(lines))
		}
		var ready, media, call response
		if json.Unmarshal(lines[0], &ready) != nil || ready["step"] != "ready" ||
			json.Unmarshal(lines[1], &media) != nil || media["data"] != box.content ||
			json.Unmarshal(lines[2], &call) != nil || call["event"] != "call" || call["state"] != "incoming" ||
			call["rejectable"] != false || call["video"] != false || call["ok"] != nil {
			t.Fatal("invalid reply sequence or interleaved frames")
		}
		if want == 4 && string(lines[3]) != "{\"ok\":true}" {
			t.Fatal("unexpected close response")
		}
	}
}
