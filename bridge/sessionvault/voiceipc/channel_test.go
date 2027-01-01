// SPDX-License-Identifier: GPL-3.0-only
package voiceipc

import (
	"bytes"
	"encoding/json"
	"io"
	"strings"
	"testing"
)

func TestBlockedCommandAndApprovalStaySeparate(t *testing.T) {
	var c Channel
	var sound = []byte{7, 9}
	c.Bind(func(line []byte) map[string]any {
		if string(line) != "frame" {
			return nil
		}
		return map[string]any{"ok": true, "audio": sound}
	})
	const ordinary = "send\n"
	input := strings.NewReader(ordinary + "~13:frame\ncontinue\n")
	r, w := io.Pipe()
	defer r.Close()
	defer w.Close()
	commands := c.Split(input, w)
	defer commands.Close()
	b := make([]byte, len(ordinary))
	if _, err := io.ReadFull(commands, b); err != nil || string(b) != ordinary {
		t.Fatal("regular command lost")
	}
	// The ordinary command cannot finish until it receives an approval.
	// Its scanner does not read the pipe while waiting for the server.
	var result struct {
		OK       bool
		Sequence int
		Audio    []byte
	}
	if err := json.NewDecoder(r).Decode(&result); err != nil || !result.OK || result.Sequence != 13 || !bytes.Equal(result.Audio, []byte{7, 9}) {
		t.Fatal("delayed or invalid audio reply", err)
	}
	if rest, err := io.ReadAll(commands); err != nil || string(rest) != "continue\n" || !bytes.Equal(sound, []byte{0, 0}) {
		t.Fatal("approval or buffer lifetime")
	}
}

func TestLargeOrdinaryFramesAndUnboundCall(t *testing.T) {
	var c Channel
	large := strings.Repeat("x", 8192) + "~12:ignore\n"
	var output bytes.Buffer
	r := c.Split(strings.NewReader(large+"~15:audio\npartial"), &output)
	defer r.Close()
	if got, err := io.ReadAll(r); err != nil || string(got) != large+"partial" {
		t.Fatal("ordinary frame changed")
	}
	if !strings.Contains(output.String(), "unavailable") || strings.Contains(output.String(), "ignore") {
		t.Fatal("unbound exchange")
	}
}

func TestMalformedVoiceNeverBecomesAnOrdinaryCommand(t *testing.T) {
	for _, line := range []string{"~0:x\n", "~19:incomplete", "~bad:poll\n", "~1:" + strings.Repeat("x", 9000) + "\n"} {
		var c Channel
		r := c.Split(strings.NewReader(line), io.Discard)
		got, _ := io.ReadAll(r)
		r.Close()
		if len(got) != 0 {
			t.Fatal("control reached command scanner")
		}
	}
}
