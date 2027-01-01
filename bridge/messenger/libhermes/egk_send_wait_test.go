package libhermes

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"testing/synctest"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/types/events"
)

func TestSignInDistinguishesExplicitLogoutFromTemporaryFailures(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, test := range []struct {
			event any
			want  error
		}{
			{&events.LoggedOut{Reason: events.ConnectFailureLoggedOut}, httpclient.ErrTokenInvalidated},
			{&events.CATRefreshError{Error: fmt.Errorf("private URL: %w", httpclient.ErrTokenInvalidated)}, httpclient.ErrTokenInvalidated},
			{&events.CATRefreshError{Error: httpclient.RedirectedError{Type: httpclient.ErrChallengeRequired, URL: "private"}}, httpclient.ErrChallengeRequired},
			{&events.CATRefreshError{Error: httpclient.ErrCheckpointRequired}, httpclient.ErrCheckpointRequired},
			{&events.CATRefreshError{Error: httpclient.ErrConsentRequired}, httpclient.ErrConsentRequired},
			{&events.CATRefreshError{Error: httpclient.ErrAccountSuspended}, httpclient.ErrAccountSuspended},
			{&events.CATRefreshError{Error: context.DeadlineExceeded}, ErrPending},
			{&events.CATRefreshError{Error: httpclient.ErrRateLimited}, ErrPending},
			{&events.CATRefreshError{Error: errors.New("login required")}, ErrPending},
			{&events.ConnectFailure{Reason: events.ConnectFailureNotFound}, ErrPending},
			{&events.ConnectFailure{Reason: events.ConnectFailureClientUnknown}, ErrPending},
			{&events.ConnectFailure{Reason: events.ConnectFailureServiceUnavailable}, ErrPending},
			{nil, ErrPending},
		} {
			c := &Core{embedded: true, cli: &messagix.Client{}}
			ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
			time.AfterFunc(50*time.Millisecond, func() {
				if test.event != nil {
					c.handleWAEvent(test.event)
				} else {
					c.invalidated.Store(true) // The local device record could not be loaded.
				}
			})
			err := c.waitForSignIn(ctx)
			timedOut := ctx.Err() != nil
			cancel()
			if err != test.want || timedOut != (test.want == ErrPending) {
				t.Fatalf("event %T, got %v, timeout %v", test.event, err, timedOut)
			}
			if test.want != ErrPending {
				c.handleWAEvent(&events.LoggedOut{})
				if !c.Ended() || c.SessionError() != test.want {
					t.Fatal("lost original session failure")
				}
			} else if c.SessionError() != nil {
				t.Fatal("unexpected session failure")
			}
		}
	})
}

func TestSendWaitRoutes(t *testing.T) {
	c := rowFixture(t)
	assert := func(chat, change string, want sendRoute) {
		t.Helper()
		if got, err := c.sendRouteFor(chat, change); err != nil || got != want {
			t.Fatal(chat, change, got, err)
		}
	}
	assert("", "", sendRoute{facebook: true, encrypted: true})
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	assert("20", "", sendRoute{facebook: true})
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	assert("20", "", sendRoute{encrypted: true})
	assert("20", "one", sendRoute{facebook: true})
	if _, err := c.store.db.Exec("UPDATE messages SET wa_chat='20@msgr' WHERE id='one'"); err != nil {
		t.Fatal(err)
	}
	assert("20", "one", sendRoute{encrypted: true})
	for _, target := range [][2]string{{"90", ""}, {"20", "missing"}, {"20", "other"}} {
		if _, err := c.sendRouteFor(target[0], target[1]); !errors.Is(err, ErrAccount) {
			t.Fatal(target, err)
		}
	}
	if _, err := c.WaitToSend(t.Context(), "10", "20", ""); !errors.Is(err, ErrAccount) {
		t.Fatal("logged out", err)
	}
}

func TestSendReadyOnlyBeforeTimeout(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, test := range []struct {
			name     string
			duration time.Duration
			want     error
		}{
			{"online", 0, nil}, {"reconnected", 300 * time.Millisecond, nil}, {"timeout", 10 * time.Second, context.DeadlineExceeded},
			{"shutdown", 45 * time.Millisecond, ErrAccount}, {"cancelled", 45 * time.Millisecond, context.Canceled},
			{"wrong-owner", 0, ErrAccount}, {"changed-on-connect", 0, ErrAccount},
		} {
			start := time.Now()
			lifetime, stop := context.WithCancel(t.Context())
			ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
			current := test.name != "wrong-owner"
			if test.name == "shutdown" {
				time.AfterFunc(test.duration, stop)
			}
			if test.name == "cancelled" {
				time.AfterFunc(test.duration, cancel)
			}
			waited, err := waitUntilSendReady(ctx, lifetime, func() bool { return current }, func(context.Context) bool {
				switch test.name {
				case "online":
					return true
				case "reconnected":
					return time.Since(start) >= test.duration
				case "changed-on-connect":
					current = false
					return true
				}
				return false
			})
			stop()
			cancel()
			if !errors.Is(err, test.want) || time.Since(start) != test.duration || waited != (test.duration > 0) {
				t.Fatal(test.name, err, time.Since(start))
			}
		}
	})
}
