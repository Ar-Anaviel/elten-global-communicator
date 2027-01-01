package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"reflect"
	"testing"

	"egc.local/messenger/libhermes"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory/opaque"
)

func TestHistoryFailure(t *testing.T) {
	left, zero, invalid := 1, 0, -1
	for _, test := range []struct {
		err  error
		want response
	}{
		{errors.New("synthetic private detail"), failure("history_failed")},
		{securehistory.ErrNoPINBackup, failure("history_missing")},
		{securehistory.ErrRecoveryUnavailable, failure("history_unavailable")},
		{libhermes.ErrLocal, failure("storage")},
		{context.DeadlineExceeded, failure("timeout")},
		{context.Canceled, failure("interrupted")},
		{&securehistory.RecoveryError{Code: opaque.ErrInvalidPIN.Error()}, failure("history_pin")},
		{&securehistory.RecoveryError{Code: "synthetic", AttemptsRemaining: &invalid}, failure("history_failed")},
		{&securehistory.RecoveryError{Code: opaque.ErrInvalidPIN.Error(), AttemptsRemaining: &left},
			response{"ok": false, "error": "history_pin", "attempts_remaining": 1}},
		{&securehistory.RecoveryError{Code: "synthetic", AttemptsRemaining: &zero},
			response{"ok": false, "error": "history_exhausted", "attempts_remaining": 0}},
	} {
		if got := historyFailure(fmt.Errorf("wrapped: %w", test.err)); !reflect.DeepEqual(got, test.want) {
			t.Errorf("unexpected history status: %v", got)
		}
	}
}

func TestRestoreOnceClearsInputAndHonoursCancellation(t *testing.T) {
	for _, result := range []error{nil, securehistory.ErrRecoveryUnavailable, context.Canceled, errPINFormat} {
		ctx, cancel := context.WithCancel(context.Background())
		field := secretField("\"012345\"")
		wantCalls := 1
		if result == context.Canceled {
			cancel()
			wantCalls = 0
		} else if result == errPINFormat {
			field = secretField("\"12\"")
			wantCalls = 0
		}
		calls := 0
		err := restoreOnce(ctx, field, func(_ context.Context, pin string) error {
			calls++
			if pin != "012345" {
				t.Error("PIN changed")
			}
			return result
		})
		cancel()
		if err != result || calls != wantCalls || !bytes.Equal(field, make([]byte, len(field))) {
			t.Fatal("unexpected retry, status or retained PIN")
		}
	}
}
