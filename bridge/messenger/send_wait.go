package main

import (
	"context"
	"errors"
	"time"
)

const sendWaitLimit = 10 * time.Second

type inboxConnection interface {
	Ended() bool
	SessionError() error
	Owner() string
	Online() bool
	WaitToSend(ctx context.Context, owner, chat, changeID string) (func(context.Context) bool, error)
}

func endedConnection(c inboxConnection) response {
	if err := c.SessionError(); err != nil {
		if reason := metaLoginError(err); reason != nil {
			return failure(inboxReason(reason))
		}
	}
	return failure("expired")
}

// The pipe already dispatches requests in order. Only readiness is polled,
// never dispatch itself. Keep the parent context for the transfer.
func withConnection(ctx context.Context, c inboxConnection, q *inboxCommand, arrived time.Time, checkpoint func() error, dispatch func() response) response {
	if c.Ended() {
		return endedConnection(c)
	}
	if (q.Op != "snapshot" || q.Account != "" || q.Chat != "") && (q.Account == "" || q.Account != c.Owner()) {
		return q.unavailable("account_changed")
	}
	if ctx.Err() != nil {
		return failure("timeout")
	}
	chat, changeID := q.Chat, ""
	wait := true
	switch q.Op {
	case "send", "document", "album", "send_voice", "send_poll":
	case "react", "edit", "delete":
		if q.ID == "" {
			return failure("format")
		}
		changeID = q.ID
	case "forward":
		if q.Chat == "" || q.ID == "" || q.E2EE == nil || q.Chat == q.Target || len(q.Forward) != 32 {
			return failure("format")
		}
		chat = q.Target
	case "start_chat":
		chat = "" // Creating a direct thread needs both transports.
	case "info", "call_thread", "schedule_target":
		// Local identity checks do not need a socket or a storage checkpoint.
		return dispatch()
	default:
		wait = false
		if !c.Online() {
			return failure("busy")
		}
	}
	if wait && chat == "" && q.Op != "start_chat" {
		return failure("unavailable")
	}
	if checkpoint() != nil {
		return failure("storage")
	}
	if wait {
		deadline := arrived.Add(sendWaitLimit)
		ready, cancel := context.WithDeadline(ctx, deadline)
		recheck, err := c.WaitToSend(ready, q.Account, chat, changeID)
		cancel()
		switch {
		case c.Ended():
			return endedConnection(c)
		case c.Owner() != q.Account:
			return failure("unavailable")
		case ctx.Err() != nil:
			return failure("timeout")
		case !time.Now().Before(deadline) || errors.Is(err, context.DeadlineExceeded):
			return failure("send_wait")
		case err != nil:
			return failure("unavailable")
		}
		if recheck != nil {
			approve, _ := ctx.Value(sendApprovalKey{}).(func(context.Context) bool)
			if approve == nil || !approve(ctx) {
				return failure("send_wait")
			}
			if c.Ended() {
				return endedConnection(c)
			}
			if c.Owner() != q.Account || !recheck(ctx) || ctx.Err() != nil {
				return failure("unavailable")
			}
		}
	}
	return dispatch()
}
