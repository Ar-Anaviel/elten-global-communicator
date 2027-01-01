package main

import (
	"context"
	"errors"
	"strings"

	"egc.local/messenger/libhermes"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory/opaque"
)

var errPINFormat = errors.New("invalid PIN format")

// Keep the immutable string required by Messagix out of the subsequent save.
func restoreOnce(ctx context.Context, field secretField, restore func(context.Context, string) error) error {
	pin := field.consume()
	if len(pin) != 6 || strings.Trim(pin, "0123456789") != "" {
		return errPINFormat
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return restore(ctx, pin)
}

func historyFailure(err error) response {
	var recovery *securehistory.RecoveryError
	switch {
	case errors.Is(err, errPINFormat):
		return failure("format")
	case errors.Is(err, libhermes.ErrLocal):
		return failure("storage")
	case errors.Is(err, context.DeadlineExceeded):
		return failure("timeout")
	case errors.Is(err, context.Canceled):
		return failure("interrupted")
	case errors.Is(err, securehistory.ErrNoPINBackup):
		return failure("history_missing")
	case errors.Is(err, securehistory.ErrRecoveryUnavailable):
		return failure("history_unavailable")
	case errors.Is(err, opaque.ErrInvalidPIN):
		return failure("history_pin")
	case errors.As(err, &recovery):
		// Never pass an arbitrary server error string across the pipe.
		result := failure("history_failed")
		if recovery.Code == opaque.ErrInvalidPIN.Error() {
			result = failure("history_pin")
		}
		if n := recovery.AttemptsRemaining; n != nil && *n >= 0 {
			if *n == 0 {
				result = failure("history_exhausted")
			}
			result["attempts_remaining"] = *n
		}
		return result
	default:
		return failure("history_failed")
	}
}
