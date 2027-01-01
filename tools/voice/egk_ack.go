// This overlay extends the MPL-2.0 Whatsmeow client solely for EGK.
// SPDX-License-Identifier: MPL-2.0
package whatsmeow

import (
	"context"
	"errors"

	waBinary "go.mau.fi/whatsmeow/binary"
)

// Register before Connect. A handled group control already has a typed
// acknowledgement. Everything else goes through the original handler once.
func (cli *Client) RegisterVoiceHandlers(fn func(*waBinary.Node), group func(*waBinary.Node) bool) error {
	if cli == nil || cli.nodeHandlers == nil || fn == nil || group == nil || cli.IsConnected() {
		return errors.New("voice registration unavailable")
	}
	original := cli.nodeHandlers["call"]
	if _, exists := cli.nodeHandlers["ack"]; exists || original == nil {
		return errors.New("incompatible voice handlers")
	}
	cli.nodeHandlers["call"] = func(ctx context.Context, node *waBinary.Node) {
		if !group(node) {
			original(ctx, node)
		}
	}
	cli.nodeHandlers["ack"] = func(_ context.Context, node *waBinary.Node) {
		if node != nil && node.Tag == "ack" && node.AttrGetter().OptionalString("class") == "call" {
			fn(node)
		}
	}
	return nil
}
