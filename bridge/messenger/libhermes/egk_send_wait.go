// EGK adaptation of LibHermes dc71cc84b42f, GNU AGPL v3.
package libhermes

import (
	"context"
	"time"
)

type sendRoute struct {
	facebook, encrypted bool
}

func (c *Core) sendRouteFor(chat, changeID string) (sendRoute, error) {
	if chat == "" {
		return sendRoute{facebook: true, encrypted: true}, nil
	}
	t := c.store.GetThread(chat)
	if t == nil || !t.Visible() || t.IsRequest() {
		return sendRoute{}, ErrAccount
	}
	encrypted := t.Type.IsWhatsApp()
	if changeID != "" {
		// In an encrypted chat, actions on older Facebook messages still
		// go through LightSpeed. Match changeTarget.encrypted exactly.
		m := c.store.GetMessage(changeID)
		if m == nil || m.ThreadID != chat || m.IsUnsent || m.IsSystem {
			return sendRoute{}, ErrAccount
		}
		encrypted = (changeTarget{thread: t, message: m}).encrypted()
	}
	return sendRoute{facebook: !encrypted, encrypted: encrypted}, nil
}

const sendCheckInterval = 100 * time.Millisecond

// WaitToSend checks the transport this command will actually use. A live
// socket alone does not imply a logged-in Signal device or a ready LightSpeed
// connection. Return a final check only when the caller must confirm that
// the original request is still wanted after waiting for a reconnect.
func (c *Core) WaitToSend(ctx context.Context, owner, chat, changeID string) (func(context.Context) bool, error) {
	c.mu.Lock()
	cli, lifetime := c.cli, c.connCtx
	c.mu.Unlock()
	if !c.embedded || cli == nil || lifetime == nil || owner == "" {
		return nil, ErrAccount
	}
	route, err := c.sendRouteFor(chat, changeID)
	if err != nil {
		return nil, err
	}
	current := func() bool {
		return lifetime.Err() == nil && !c.invalidated.Load() && c.client() == cli && c.Owner() == owner
	}
	ready := func(wait context.Context) bool {
		if route.encrypted {
			e := c.e2eeClient()
			if e == nil || !e.IsConnected() || !e.IsLoggedIn() || e.Store == nil || e.Store.GetJID().IsEmpty() {
				return false
			}
		}
		return !route.facebook || cli.IsConnected() && cli.WaitUntilCanSendMessages(wait, sendCheckInterval) == nil
	}
	waited, err := waitUntilSendReady(ctx, lifetime, current, ready)
	if err != nil {
		return nil, err
	}
	// A sync during the wait must not change the destination's protection.
	sameRoute := func() bool {
		now, err := c.sendRouteFor(chat, changeID)
		return err == nil && now == route
	}
	if !sameRoute() {
		return nil, ErrAccount
	}
	if !waited {
		return nil, nil
	}
	return func(check context.Context) bool {
		return current() && sameRoute() && ready(check) && current() && check.Err() == nil
	}, nil
}

func waitUntilSendReady(ctx, lifetime context.Context, current func() bool, ready func(context.Context) bool) (bool, error) {
	tick := time.NewTicker(sendCheckInterval)
	defer tick.Stop()
	waited := false
	for {
		if lifetime.Err() != nil || !current() {
			return waited, ErrAccount
		}
		if ctx.Err() != nil {
			return waited, ctx.Err()
		}
		if ready(ctx) {
			if lifetime.Err() != nil || !current() {
				return waited, ErrAccount
			}
			return waited, ctx.Err()
		}
		waited = true
		select {
		case <-ctx.Done():
			return waited, ctx.Err()
		case <-lifetime.Done():
			return waited, ErrAccount
		case <-tick.C:
		}
	}
}
