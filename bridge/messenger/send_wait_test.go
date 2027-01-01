package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
)

type testInboxConnection struct {
	owner         string
	failure       error
	ended, online bool
	wait          func(context.Context, string, string, string) error
	recheck       func(context.Context) bool
}

func (c *testInboxConnection) SessionError() error { return c.failure }
func (c *testInboxConnection) Ended() bool         { return c.ended }
func (c *testInboxConnection) Owner() string       { return c.owner }
func (c *testInboxConnection) Online() bool        { return c.online }
func (c *testInboxConnection) WaitToSend(ctx context.Context, owner, chat, changeID string) (func(context.Context) bool, error) {
	if err := c.wait(ctx, owner, chat, changeID); err != nil {
		return nil, err
	}
	return c.recheck, nil
}

func TestSessionRejectionDuringRefreshPreservesReason(t *testing.T) {
	for _, test := range []struct {
		cause error
		want  string
	}{
		{httpclient.ErrChallengeRequired, "browser_required"},
		{httpclient.ErrConsentRequired, "browser_required"},
		{httpclient.ErrCheckpointRequired, "browser_required"},
		{httpclient.ErrTokenInvalidated, "expired"},
		{httpclient.ErrAccountSuspended, "account_suspended"},
		{nil, "expired"},
	} {
		c := &testInboxConnection{ended: true, failure: test.cause}
		got := withConnection(t.Context(), c, &inboxCommand{Op: "snapshot"}, time.Now(), nil, nil)
		if got["error"] != test.want {
			t.Fatal("unexpected session response", got)
		}
	}
}

func TestSendWaitDispatchOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, test := range []struct{ op, chat, change string }{
			{"send", "20", ""}, {"start_chat", "", ""}, {"document", "20", ""}, {"album", "20", ""}, {"send_voice", "20", ""},
			{"edit", "20", "m"}, {"react", "20", "m"}, {"delete", "20", "m"}, {"forward", "30", ""}, {"send_poll", "20", ""},
		} {
			q := &inboxCommand{Op: test.op, Account: "10", Chat: "20", ID: "m", Target: "30", Forward: strings.Repeat("a", 32), E2EE: new(true)}
			c := &testInboxConnection{owner: "10"}
			waits, dispatches := 0, 0
			start := time.Now()
			c.wait = func(ctx context.Context, owner, chat, change string) error {
				waits++
				if owner != "10" || chat != test.chat || change != test.change {
					t.Fatal(test.op, owner, chat, change)
				}
				if deadline, ok := ctx.Deadline(); !ok || deadline.Sub(start) != 10*time.Second {
					t.Fatal("wrong wait deadline", test.op)
				}
				time.Sleep(2 * time.Second)
				c.online = true
				return nil
			}
			got := withConnection(t.Context(), c, q, start, func() error { time.Sleep(time.Second); return nil }, func() response {
				dispatches++
				if !c.online {
					t.Fatal("dispatched early")
				}
				// Losing the socket after issuing the operation must not retry it.
				c.online = false
				return failure("uncertain")
			})
			if got["error"] != "uncertain" || dispatches != 1 || waits != 1 {
				t.Fatal(test.op, got, dispatches, waits)
			}
		}
	})
}

func TestSendWaitStopsBeforeDispatch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, test := range []struct{ scenario, reason string }{
			{"elapsed", "send_wait"}, {"stale", "send_wait"}, {"late", "send_wait"}, {"context", "timeout"},
			{"cancelled", "timeout"}, {"owner", "unavailable"}, {"shutdown", "expired"},
			{"expired", "expired"}, {"changed", "unavailable"}, {"save", "storage"},
		} {
			c := &testInboxConnection{owner: "10"}
			q := &inboxCommand{Op: "send", Account: "10", Chat: "20"}
			start := time.Now()
			ctx, cancel := context.WithCancel(t.Context())
			switch test.scenario {
			case "expired":
				c.ended = true
			case "changed":
				c.owner = "11"
			case "stale":
				start = start.Add(-12 * time.Second)
			case "context":
				short, stop := context.WithTimeout(ctx, 2*time.Second)
				defer stop()
				ctx = short
			}
			c.wait = func(ctx context.Context, _, _, _ string) error {
				switch test.scenario {
				case "owner":
					c.owner = "11"
				case "shutdown":
					c.ended = true
				case "cancelled":
					cancel()
				case "late":
					time.Sleep(10 * time.Second)
				case "elapsed", "context", "stale":
					<-ctx.Done()
					return ctx.Err()
				default:
					t.Fatal("unexpected wait", test.scenario)
				}
				return nil
			}
			now := time.Now()
			got := withConnection(ctx, c, q, start, func() error {
				if test.scenario == "save" {
					return errors.New("save")
				}
				return nil
			}, func() response { t.Fatal("unexpected send", test.scenario); return nil })
			cancel()
			if got["error"] != test.reason {
				t.Fatal(test.scenario, got)
			}
			if elapsed := time.Since(now); test.scenario == "elapsed" && elapsed != 10*time.Second ||
				test.scenario == "context" && elapsed != 2*time.Second || test.scenario == "stale" && elapsed != 0 {
				t.Fatal(test.scenario, elapsed)
			}
		}
	})
}

func TestSnapshotRejectsForeignAccountBeforeCheckpoint(t *testing.T) {
	c := &testInboxConnection{owner: "10"}
	for _, account := range []string{"", "11"} {
		q := &inboxCommand{Account: account, Op: "snapshot", Chat: "20"}
		got := withConnection(t.Context(), c, q, time.Now(), func() error { t.Fatal("unexpected checkpoint"); return nil },
			func() response { t.Fatal("foreign snapshot dispatched"); return nil })
		if got["error"] != "unavailable" {
			t.Fatal("accepted a foreign account")
		}
	}
}

func TestSendWaitLeavesOtherCommandsAlone(t *testing.T) {
	c := &testInboxConnection{owner: "10"}
	for _, op := range []string{"info", "call_thread", "snapshot", "history", "read", "media", "mute", "contacts", "restore_history"} {
		q := &inboxCommand{Account: "10", Op: op}
		got := withConnection(t.Context(), c, q, time.Now(), func() error { t.Fatal("unexpected checkpoint"); return nil },
			func() response { return response{"ok": true} })
		local := op == "info" || op == "call_thread"
		if local && got["ok"] != true || !local && got["error"] != "busy" {
			t.Fatal(op, got)
		}
	}
}
