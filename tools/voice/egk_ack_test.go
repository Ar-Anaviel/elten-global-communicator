package whatsmeow

import (
	"context"
	"testing"

	waBinary "go.mau.fi/whatsmeow/binary"
)

func TestEGKVoiceAckScope(t *testing.T) {
	c := &Client{nodeHandlers: make(map[string]nodeHandler)}
	count, calls := 0, 0
	c.nodeHandlers["call"] = func(context.Context, *waBinary.Node) { calls++ }
	fn := func(*waBinary.Node) { count++ }
	selected := &waBinary.Node{Tag: "call"}
	group := func(n *waBinary.Node) bool { return n == selected }
	if c.RegisterVoiceHandlers(fn, group) != nil || c.RegisterVoiceHandlers(fn, group) == nil {
		t.Fatal("duplicate callback not rejected")
	}
	c.nodeHandlers["call"](t.Context(), selected)
	c.nodeHandlers["call"](t.Context(), nil)
	for _, class := range []string{"message", "call", "receipt", ""} {
		c.nodeHandlers["ack"](t.Context(), &waBinary.Node{Tag: "ack", Attrs: waBinary.Attrs{"class": class}})
	}
	if count != 1 || calls != 1 {
		t.Fatal("wrong handler")
	}
}
