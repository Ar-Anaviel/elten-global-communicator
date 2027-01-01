package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"reflect"
	"strings"
	"testing"
	"time"

	"egc.local/messenger/libhermes"
	"github.com/google/uuid"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/loginerrors"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/mautrix-meta/pkg/messagix/useragent"
	"go.mau.fi/util/l10n"
	"maunium.net/go/mautrix/bridgev2"
)

const sampleProfile = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

type scriptedDriver struct {
	inputs []map[string]string
	steps  []*bridgev2.LoginStep
	err    error
	native *types.NativeSession
}

func (d *scriptedDriver) GetNativeSession() *types.NativeSession { return d.native }
func (d *scriptedDriver) DoLoginSteps(ctx context.Context, input map[string]string) (*bridgev2.LoginStep, *cookies.Cookies, error) {
	copyIn := map[string]string{}
	for k, v := range input {
		copyIn[k] = v
	}
	d.inputs = append(d.inputs, copyIn)
	if d.err != nil {
		return nil, nil, d.err
	}
	if len(d.steps) > 0 {
		v := d.steps[0]
		d.steps = d.steps[1:]
		return v, nil, nil
	}
	jar := &cookies.Cookies{Platform: mobilePlatform}
	jar.UpdateValues(map[cookies.MetaCookieName]string{cookies.FBCookieCUser: "123", cookies.FBCookieXS: "demo-session", cookies.MetaCookieDatr: "demo-datr"})
	d.native = &types.NativeSession{AppID: useragent.MessengerLiteIOSAppID, AccessToken: "demo-token", DeviceID: uuid.New(), FamilyDeviceID: uuid.New()}
	return nil, jar, nil
}

func mockStep(kind, field string) *bridgev2.LoginStep {
	step := &bridgev2.LoginStep{StepID: messengerStepPrefix + kind, Type: bridgev2.LoginStepTypeUserInput}
	f := bridgev2.LoginInputDataField{ID: field, Type: bridgev2.LoginInputFieldType2FACode}
	if kind == "mfa_type" {
		f.Type = bridgev2.LoginInputFieldTypeSelect
		f.Options = bridgev2.UnlocalizedOptions("Email", "Text message", "WhatsApp", "Authentication app", "Notification on another device", "Unsupported(user@example.invalid)")
	}
	if kind == "afad_wait" {
		step.Type = bridgev2.LoginStepTypeDisplayAndWait
		step.DisplayAndWaitParams = &bridgev2.LoginDisplayAndWaitParams{Type: bridgev2.LoginDisplayTypeNothing}
		step.Instructions = l10n.Unlocalized("Open the notification on your phone 15 and choose 26 to confirm. user@example.invalid")
	} else {
		step.UserInputParams = &bridgev2.LoginUserInputParams{Fields: []bridgev2.LoginInputDataField{f}}
	}
	return step
}

type mockInbox struct {
	closed   int
	closeErr error
}

func (*mockInbox) SetCallHandler(func(libhermes.CallEvent)) {}

func (*mockInbox) Handle(_ context.Context, line []byte) response {
	return response{"ok": true, "length": len(line)}
}
func (b *mockInbox) Close() error {
	b.closed++
	return b.closeErr
}

func TestCloseReportsFailedCheckpointOnce(t *testing.T) {
	box := &mockInbox{closeErr: errVault}
	s := &server{box: box}
	got := requestServer(t, s, `{"op":"close"}`)
	if got["ok"] != false || got["error"] != "storage" || s.box != nil {
		t.Fatal("last checkpoint was not reported or inbox was not released")
	}
	if s.close() != nil || box.closed != 1 {
		t.Fatal("closing a second time retried the checkpoint")
	}
}

func requestServer(t *testing.T, s *server, line string) response {
	t.Helper()
	req, ok := parse([]byte(line))
	if !ok {
		t.Fatalf("invalid input for %q", req.op)
	}
	return s.handle(req, time.Now())
}

func TestOfflineDiagnostic(t *testing.T) {
	r := diagnostic()
	if r["ok"] != true || r["e2ee"] != true || r["version"] != "v0.2612.1-0.20261223023547-fcd011b4fe66" || r["live"] != true || r["call_thread"] != true {
		t.Fatalf("offline diagnostic %v, version %q", r, messengerVersion())
	}
}

func TestMobileCodeFlow(t *testing.T) {
	d := &scriptedDriver{steps: []*bridgev2.LoginStep{mockStep("mfa_type", "mfatype"), mockStep("otp_code", "otp_code")}}
	box := &mockInbox{}
	var data []byte
	s := server{ops: operations{
		login: func() loginDriver { return d },
		open: func(ctx context.Context, c *messagix.Client, p string) (inbox, error) {
			if p != sampleProfile || c.GetCookies().GetUserID() != 123 {
				t.Fatal("profile mismatch")
			}
			var err error
			data, err = marshalAuth(c)
			if err != nil {
				t.Fatal(err)
			}
			return box, nil
		},
	}}
	var out bytes.Buffer
	s.serve(strings.NewReader(`{"op":"start","profile":"`+sampleProfile+`"}
{"op":"credentials","username":"demo@example.invalid","password":"demo-password"}
{"op":"method","method":"email"}
{"op":"code","code":"202939"}
{"op":"snapshot","limit":20}
{"op":"close"}
`), &out)
	raw := out.String()
	for _, secret := range []string{"demo-", "@", "202939", sampleProfile} {
		if strings.Contains(raw, secret) {
			t.Fatal("sensitive response")
		}
	}
	dec := json.NewDecoder(&out)
	for i, want := range []string{"credentials", "method", "code", "ready", "", ""} {
		var r response
		if dec.Decode(&r) != nil || r["ok"] != true || (want != "" && r["step"] != want) {
			t.Fatalf("step %d: %v", i, r)
		}
		if want == "code" && r["channel"] != "email" {
			t.Fatal("wrong code channel")
		}
	}
	if dec.Decode(new(any)) != io.EOF || box.closed != 1 {
		t.Fatal("wrong cleanup")
	}
	if len(d.inputs) != 3 || d.inputs[1]["mfatype"] != "Email" || d.inputs[2]["otp_code"] != "202939" {
		t.Fatal("wrong library arguments")
	}
	if bytes.Contains(data, []byte("demo-password")) || bytes.Contains(data, []byte("202939")) {
		t.Fatal("retained credentials")
	}
	reloaded, err := unmarshalAuth(data)
	if err != nil || reloaded.GetCookies().GetUserID() != 123 || !reflect.DeepEqual(reloaded.MessengerLite.GetNativeSession(), d.native) {
		t.Fatal("session round trip")
	}
	for _, invalid := range [][]byte{nil, append(bytes.Clone(data), '0'), bytes.ReplaceAll(data, []byte("demo-session"), nil), bytes.ReplaceAll(data, []byte("demo-token"), nil), bytes.ReplaceAll(data, []byte("123\""), []byte("0\""))} {
		if _, err := unmarshalAuth(invalid); err == nil {
			t.Fatal("accepted invalid authentication state")
		}
	}
}

func startCodeTest(t *testing.T, steps ...*bridgev2.LoginStep) (*server, *scriptedDriver) {
	t.Helper()
	d := &scriptedDriver{steps: steps}
	s := &server{ops: operations{
		login: func() loginDriver { return d },
		open: func(context.Context, *messagix.Client, string) (inbox, error) {
			return &mockInbox{}, nil
		},
	}}
	t.Cleanup(func() {
		if err := s.close(); err != nil {
			t.Errorf("closing test inbox: %v", err)
		}
	})
	requestServer(t, s, `{"op":"start","profile":"`+sampleProfile+`"}`)
	first := requestServer(t, s, `{"op":"credentials","username":"demo@example.invalid","password":"synthetic"}`)
	if first["step"] != "code" || first["retry"] != nil {
		t.Fatal("expected initial code prompt")
	}
	return s, d
}

func TestMobileCodeRetry(t *testing.T) {
	for _, tc := range []struct{ id, field, channel string }{
		{"otp_code", "otp_code", "email"},
		{"totp", "totp_code", "totp"},
		{"sms", "sms_code", "sms"},
		{"whatsapp", "whatsapp_code", "whatsapp"},
	} {
		t.Run(tc.channel, func(t *testing.T) {
			first, repeated := mockStep(tc.id, tc.field), mockStep(tc.id, tc.field)
			if tc.channel == "email" {
				first.Instructions = l10n.Unlocalized("Code sent by email")
				repeated.Instructions = l10n.Unlocalized("Please re-enter the code")
			}
			s, d := startCodeTest(t, first, repeated)
			attempt, expiry := s.attempt, s.expiry
			r := requestServer(t, s, `{"op":"code","code":"012345"}`)
			want := response{"ok": true, "step": "code", "channel": tc.channel, "retry": true}
			if !reflect.DeepEqual(r, want) || s.attempt != attempt || s.expiry != expiry || s.box != nil {
				t.Fatal("retry must retain only the current challenge and original deadline")
			}
			if len(d.inputs) != 2 || !reflect.DeepEqual(d.inputs[1], map[string]string{tc.field: "012345"}) {
				t.Fatal("unexpected automatic submission or repeated credentials")
			}
			r = requestServer(t, s, `{"op":"code","code":"654321"}`)
			if r["step"] != "ready" || len(d.inputs) != 3 || !reflect.DeepEqual(d.inputs[2], map[string]string{tc.field: "654321"}) {
				t.Fatal("expected a fresh code from the user")
			}
		})
	}
}

func TestMobileCodeRetryRequiresSameChallenge(t *testing.T) {
	first := mockStep("otp_code", "otp_code")
	first.Instructions = l10n.Unlocalized("Code sent by email")
	other := mockStep("otp_code", "otp_code")
	other.Instructions = l10n.Unlocalized("Code sent by SMS")
	s, _ := startCodeTest(t, first, other, mockStep("sms", "sms_code"))
	for range 2 {
		r := requestServer(t, s, `{"op":"code","code":"012345"}`)
		if !reflect.DeepEqual(r, response{"ok": true, "step": "code", "channel": "sms"}) {
			t.Fatal("changed channel or field is a new challenge")
		}
	}
}

func TestMobileCodeRetryRejectsErrors(t *testing.T) {
	for _, tc := range []struct {
		name, code, want string
		step             *bridgev2.LoginStep
		err              error
	}{
		{"malformed", "bad", "invalid_code", nil, nil},
		{"wrong step", "012345", "unsupported", mockStep("unknown", "sms_code"), nil},
		{"wrong field", "012345", "unsupported", mockStep("totp", "sms_code"), nil},
		{"rejected login", "012345", "credentials", mockStep("email_password", "sms_code"), nil},
		{"throttled", "012345", "rate_limited", nil, loginerrors.RateLimited},
		{"timed out", "012345", "timeout", nil, context.DeadlineExceeded},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, d := startCodeTest(t, mockStep("sms", "sms_code"), tc.step)
			d.err = tc.err
			r := requestServer(t, s, `{"op":"code","code":"`+tc.code+`"}`)
			if !reflect.DeepEqual(r, failure(tc.want)) || s.attempt != nil || s.box != nil {
				t.Fatal("unexpected retry after terminal error")
			}
			if tc.want == "invalid_code" && len(d.inputs) != 1 {
				t.Fatal("invalid input reached the driver")
			}
		})
	}
}

func TestMobileCodeRetryCancellationAndExpiry(t *testing.T) {
	for _, stop := range []string{"close", "expiry"} {
		t.Run(stop, func(t *testing.T) {
			s, d := startCodeTest(t, mockStep("totp", "totp_code"), mockStep("totp", "totp_code"))
			ctx := s.attempt.ctx
			if requestServer(t, s, `{"op":"code","code":"012345"}`)["retry"] != true {
				t.Fatal("expected retry")
			}
			now, want := s.expiry, "expired"
			if stop == "close" {
				requestServer(t, s, `{"op":"close"}`)
				want = "offline"
			}
			r := s.handle(request{op: "code", code: secretField(`"654321"`)}, now)
			if r["error"] != want || ctx.Err() == nil || s.attempt != nil || len(d.inputs) != 2 {
				t.Fatal("accepted a code after the challenge ended")
			}
		})
	}
}

func TestMobileApproval(t *testing.T) {
	d := &scriptedDriver{steps: []*bridgev2.LoginStep{mockStep("afad_wait", "")}}
	a := beginLogin(t.Context(), d)
	defer a.cancel()
	r, _ := a.advance(request{op: "credentials", username: "synthetic", password: secretField(`"demo"`)})
	if r["step"] != "device" || r["number"] != "26" {
		t.Fatal("missing number")
	}
	if r, c := a.advance(request{op: "poll"}); r != nil || c == nil || len(d.inputs) != 2 || len(d.inputs[1]) != 0 {
		t.Fatal("device approval")
	}
	for _, msg := range []string{"Check your notifications on Pixel 10", "Select 42 on a device or choose 23 on another", "Select 1017 to verify"} {
		step := mockStep("afad_wait", "")
		step.Instructions = l10n.Unlocalized(msg)
		if a.apply(step)["number"] != nil {
			t.Fatal("inferred unsafe number")
		}
	}
}

func TestMetaRestrictionsOnResume(t *testing.T) {
	for _, test := range []struct {
		cause error
		want  string
	}{
		{httpclient.ErrConsentRequired, "browser_required"},
		{httpclient.ErrChallengeRequired, "browser_required"},
		{httpclient.ErrCheckpointRequired, "browser_required"},
		{httpclient.ErrAccountSuspended, "account_suspended"},
		{httpclient.ErrRateLimited, "rate_limited"},
		{httpclient.ErrTokenInvalidated, "expired"},
		{loginerrors.WithMessage(loginerrors.AccountSuspended, "private"), "account_suspended"},
		{loginerrors.WithMessage(loginerrors.Consent, "private"), "browser_required"},
		{loginerrors.WithMessage(loginerrors.NoSMSAvailable, "private"), "sms_unavailable"},
	} {
		err := fmt.Errorf("private response: %w", test.cause)
		if got := inboxReason(metaLoginError(err)); got != test.want {
			t.Errorf("want %s, got %s", test.want, got)
		}
	}
	if metaLoginError(context.DeadlineExceeded) != nil {
		t.Fatal("a temporary timeout blocked reconnection")
	}
}

func TestLoginErrorCodes(t *testing.T) {
	tests := []struct {
		err  error
		key  string
		want string
	}{
		{context.DeadlineExceeded, "error", "timeout"}, {loginerrors.RateLimited, "error", "rate_limited"},
		{loginerrors.Checkpoint, "step", "browser"}, {loginerrors.PhoneNumber, "error", "credentials"},
		{loginerrors.ClientHTTPFailed, "error", "offline"}, {loginerrors.AFADStopped, "error", "expired"},
		{loginerrors.AccountSuspended, "error", "account_suspended"},
		{loginerrors.WithMessage(loginerrors.NoSMSAvailable, "private"), "error", "sms_unavailable"},
		{loginerrors.AccountRecovery("Facebook"), "step", "browser"},
		{loginerrors.PasswordResetRequired("Facebook"), "step", "browser"},
		{httpclient.ErrAccountSuspended, "error", "account_suspended"},
		{httpclient.ErrConsentRequired, "step", "browser"},
		{httpclient.ErrRateLimited, "error", "rate_limited"},
		{errors.New("demo-password"), "error", "service"},
	}
	for _, v := range tests {
		d := &scriptedDriver{err: fmt.Errorf("private response: %w", v.err)}
		s := server{ops: operations{login: func() loginDriver { return d }}}
		requestServer(t, &s, `{"op":"start","profile":"`+sampleProfile+`"}`)
		r := requestServer(t, &s, `{"op":"credentials","username":"x","password":"y"}`)
		if r[v.key] != v.want || len(r) != 2 || s.attempt != nil || len(d.inputs) != 1 {
			t.Fatalf("want %s, got %v", v.want, r)
		}
	}
}
