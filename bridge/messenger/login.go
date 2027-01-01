package main

import (
	"context"
	"errors"
	"net"
	"regexp"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/bloks"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/loginerrors"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/bridgev2"
)

type loginDriver interface {
	DoLoginSteps(context.Context, map[string]string) (*bridgev2.LoginStep, *cookies.Cookies, error)
	GetNativeSession() *types.NativeSession
}

type loginResult struct {
	step   *bridgev2.LoginStep
	client *messagix.Client
	err    error
}

type loginAttempt struct {
	challenge
	ctx     context.Context
	cancel  context.CancelFunc
	driver  loginDriver
	waiting <-chan loginResult
}

func beginLogin(parent context.Context, driver loginDriver) *loginAttempt {
	log := zerolog.Nop()
	ctx, cancel := context.WithTimeout(log.WithContext(parent), attemptLifetime)
	return &loginAttempt{challenge: challenge{kind: "credentials"}, ctx: ctx, cancel: cancel, driver: driver}
}

func runLogin(ctx context.Context, driver loginDriver, input map[string]string) (result loginResult) {
	defer clear(input)
	defer func() {
		if recover() != nil {
			result = loginResult{err: errAuth}
		}
	}()
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	step, session, err := driver.DoLoginSteps(context.WithValue(ctx, cancelLoginKey{}, cancel), input)
	if ctx.Err() != nil {
		return loginResult{err: context.Cause(ctx)}
	}
	if err != nil {
		return loginResult{err: err}
	}
	if step != nil {
		if session != nil {
			return loginResult{err: errAuth}
		}
		return loginResult{step: step}
	}
	if session == nil || session.Platform != mobilePlatform {
		return loginResult{err: errAuth}
	}
	auth := savedAuth{1, driver.GetNativeSession(), session.GetAll()}
	result.client, result.err = auth.client()
	return result
}

var (
	errAccountSuspended = errors.New("messenger account suspended")
	errRateLimited      = errors.New("messenger rate limited")
	errSMSUnavailable   = errors.New("messenger SMS unavailable")
)

// Meta can reject an account both during verification and when SignIn
// reopens an existing session. Neither case is a transient network failure.
func metaLoginError(err error) error {
	// WithMessage changes the presentation text used by bridgev2.RespError.Is.
	// Match the stable Meta code even when a server supplies its own message.
	if reason, ok := errors.AsType[mautrix.RespError](err); ok {
		switch reason.ErrCode {
		case loginerrors.AccountSuspended.ErrCode:
			return errAccountSuspended
		case loginerrors.NoSMSAvailable.ErrCode:
			return errSMSUnavailable
		case loginerrors.RateLimited.ErrCode:
			return errRateLimited
		case loginerrors.Challenge.ErrCode, loginerrors.Consent.ErrCode, loginerrors.Checkpoint.ErrCode,
			loginerrors.AccountRecovery("Facebook").ErrCode, loginerrors.PasswordResetRequired("Facebook").ErrCode,
			loginerrors.ReCaptcha.ErrCode, loginerrors.MandatoryPasskey.ErrCode:
			return errWebConfirmation
		case loginerrors.TokenInvalidated.ErrCode:
			return errInboxExpired
		}
	}
	var checkpoint bloks.CheckpointError
	switch {
	case errors.Is(err, httpclient.ErrAccountSuspended):
		return errAccountSuspended
	case errors.Is(err, httpclient.ErrCheckpointRequired), errors.Is(err, httpclient.ErrConsentRequired),
		errors.Is(err, httpclient.ErrChallengeRequired), errors.As(err, &checkpoint):
		return errWebConfirmation
	case errors.Is(err, httpclient.ErrTokenInvalidated):
		return errInboxExpired
	case errors.Is(err, httpclient.ErrRateLimited), bloks.IsRateLimitError(err):
		return errRateLimited
	default:
		return nil
	}
}

func loginFailure(err error) response {
	if reason := metaLoginError(err); reason != nil {
		if reason == errWebConfirmation {
			return next("browser")
		}
		return failure(inboxReason(reason))
	}
	var network net.Error
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		return failure("timeout")
	case errors.Is(err, context.Canceled), errors.Is(err, loginerrors.AFADStopped):
		return failure("expired")
	case errors.Is(err, loginerrors.PhoneNumber), errors.Is(err, loginerrors.InvalidUsername):
		return failure("credentials")
	case errors.Is(err, loginerrors.NoSupportedMFA), errors.Is(err, loginerrors.MandatoryOAuth), bloks.IsUnsupportedFlowError(err):
		return failure("unsupported")
	case errors.As(err, &network):
		if network.Timeout() {
			return failure("timeout")
		}
		return failure("offline")
	case errors.Is(err, loginerrors.ClientHTTPFailed), httpclient.IsClientHTTPError(err):
		return failure("offline")
	case errors.Is(err, errAuth):
		return failure("denied")
	default:
		return failure("service")
	}
}

var loginCode = regexp.MustCompile(`^[0-9]{4,10}$`)

func (a *loginAttempt) advance(req request) (response, *messagix.Client) {
	if a.ctx.Err() != nil {
		return failure("expired"), nil
	}
	var result loginResult
	if a.kind == "device" {
		if req.op != "poll" {
			return failure("format"), nil
		}
		if a.waiting == nil {
			ch := make(chan loginResult, 1)
			a.waiting = ch
			go func() { ch <- runLogin(a.ctx, a.driver, nil) }()
		}
		select {
		case result = <-a.waiting:
			a.waiting = nil
		case <-a.ctx.Done():
			return failure("expired"), nil
		case <-time.After(time.Second):
			r := next("device")
			if a.number != "" {
				r["number"] = a.number
			}
			return r, nil
		}
	} else {
		if req.op != a.kind {
			return failure("format"), nil
		}
		var input map[string]string
		switch a.kind {
		case "credentials":
			name := strings.TrimSpace(req.username)
			password := req.password.consume()
			if name == "" || len(name) > 320 || strings.ContainsAny(name, "\r\n\x00") || password == "" || len(password) > 4096 || strings.ContainsRune(password, 0) {
				return failure("format"), nil
			}
			input = map[string]string{"username": name, "password": password}
		case "method":
			choice, ok := a.methods[req.method]
			if !ok {
				return failure("unsupported"), nil
			}
			a.channel = req.method
			input = map[string]string{"mfatype": choice}
		case "code":
			code := req.code.consume()
			if !loginCode.MatchString(code) {
				return failure("invalid_code"), nil
			}
			input = map[string]string{a.field: code}
		default:
			return failure("unsupported"), nil
		}
		ctx, cancel := context.WithTimeout(a.ctx, 25*time.Second)
		defer cancel()
		result = runLogin(ctx, a.driver, input)
	}
	if result.err != nil {
		return loginFailure(result.err), nil
	}
	if result.client != nil {
		return nil, result.client
	}
	return a.apply(result.step), nil
}
