// SPDX-License-Identifier: GPL-3.0-only
// Package voiceipc separates short audio exchanges from the ordinary command
// scanner. Only inherited pipes are used. No socket or session key is exported.
package voiceipc

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"strconv"
	"sync"
)

// The child reserves its second output pipe for replies once a call is bound.
// A single input reader preserves the order of ordinary commands, including
// the two-phase Messenger send approval. A voice frame cannot approve a send.
type Channel struct {
	mu     sync.Mutex
	handle func([]byte) map[string]any
}

func Control(action string) bool {
	return action == "audio" || action == "poll" || action == "end"
}

func (c *Channel) Bind(handle func([]byte) map[string]any) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.handle = handle
}

func (c *Channel) reply(frame []byte, output io.Writer) error {
	header, body, ok := bytes.Cut(frame, []byte{':'})
	if !ok || len(header) > 20 || len(body) > 4096 {
		return errors.New("invalid voice frame")
	}
	id, err := strconv.ParseUint(string(header), 10, 64)
	if err != nil || id == 0 {
		return errors.New("invalid voice sequence")
	}
	result := c.dispatch(body)
	if result == nil {
		result = map[string]any{"ok": false, "error": "unavailable"}
	}
	result["sequence"] = id
	if audio, ok := result["audio"].([]byte); ok {
		return WriteMedia(output, result, audio)
	}
	return json.NewEncoder(output).Encode(result)
}

// Do not return an encoder buffer holding base64 media to encoding/json's
// shared pool. The transport owns both buffers until the write completes.
func WriteMedia(output io.Writer, frame map[string]any, data []byte) error {
	defer clear(data)
	prefix := `"data":"`
	if _, audio := frame["audio"]; audio {
		prefix = `"audio":"`
		delete(frame, "audio")
	} else {
		delete(frame, "data")
	}
	header, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	defer clear(header)
	buf := make([]byte, 0, len(header)+len(prefix)+base64.StdEncoding.EncodedLen(len(data))+3)
	buf = append(buf, header[:len(header)-1]...)
	if len(frame) > 0 {
		buf = append(buf, ',')
	}
	buf = append(buf, prefix...)
	buf = base64.StdEncoding.AppendEncode(buf, data)
	buf = append(buf, '"', '}', '\n')
	defer clear(buf)
	n, err := output.Write(buf)
	if err == nil && n != len(buf) {
		return io.ErrShortWrite
	}
	return err
}

func (c *Channel) dispatch(body []byte) map[string]any {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.handle == nil {
		return nil
	}
	return c.handle(body)
}

// Split streams large normal frames in bounded chunks, without allocating a
// second copy of an attachment. Only the first byte of a line can select voice.
func (c *Channel) Split(input io.Reader, output io.Writer) *io.PipeReader {
	r, w := io.Pipe()
	go func() {
		defer w.Close()
		reader := bufio.NewReaderSize(input, 8192)
		first := true
		for {
			line, err := reader.ReadSlice('\n')
			if len(line) > 0 {
				var failure error
				if first && line[0] == '~' {
					if err != nil {
						clear(line)
						return
					}
					failure = c.reply(line[1:len(line)-1], output)
				} else {
					_, failure = w.Write(line)
				}
				clear(line)
				if failure != nil {
					_ = w.CloseWithError(failure)
					return
				}
			}
			first = err != bufio.ErrBufferFull
			if first && err != nil {
				return
			}
		}
	}()
	return r
}
