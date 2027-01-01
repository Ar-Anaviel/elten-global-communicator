package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"io"
	"time"
)

type sendApprovalKey struct{}

const sendApprovalLimit = 2 * time.Second
const maxApprovalFrame = 256

// Only a delayed operation needs a round trip to check that the UI still
// wants it. Read synchronously on the sole scanner. On timeout, close the
// input pipe and end the session so a late reply can never authorise a send.
func confirmWaitingSend(ctx context.Context, input io.Reader, scanner *bufio.Scanner, write func(any) error) (approved, keep bool) {
	pipe, ok := input.(io.Closer)
	if !ok || ctx.Err() != nil {
		return false, false
	}
	var random [16]byte
	rand.Read(random[:])
	nonce := hex.EncodeToString(random[:])
	if write(response{"event": "send_ready", "nonce": nonce}) != nil {
		return false, false
	}
	wait, cancel := context.WithTimeout(ctx, sendApprovalLimit)
	defer cancel()
	closed := make(chan struct{})
	stop := context.AfterFunc(wait, func() {
		_ = pipe.Close()
		close(closed)
	})
	ok = scanner.Scan()
	if !stop() {
		<-closed
	}
	if !ok {
		return false, false
	}
	line := scanner.Bytes()
	defer clear(line)
	deadline, _ := wait.Deadline()
	if wait.Err() != nil || !time.Now().Before(deadline) {
		return false, false
	}
	return parseSendApproval(line, nonce)
}

// Accept exactly two string fields in either order. These operations are
// deliberately not part of the top-level request parser.
func parseSendApproval(line []byte, expected string) (bool, bool) {
	if len(line) > maxApprovalFrame || !json.Valid(line) {
		return false, false
	}
	d := json.NewDecoder(bytes.NewReader(line))
	if start, _ := d.Token(); start != json.Delim('{') {
		return false, false
	}
	var op, nonce string
	for range 2 {
		key, _ := d.Token()
		value, _ := d.Token()
		switch key {
		case "op":
			op, _ = value.(string)
		case "nonce":
			nonce, _ = value.(string)
		}
	}
	if d.More() || nonce != expected {
		return false, false
	}
	return op == "continue_send", op == "continue_send" || op == "cancel_send"
}
