package main

import (
	"context"
	"errors"
	"io"
	"log"
	"os"
	"runtime/debug"

	"github.com/rs/zerolog"
	signallog "go.mau.fi/libsignal/logger"
)

// Standard output is reserved for framed IPC. In particular Signal's
// default logger must never print protocol details into this stream.
type quietSignal struct{}

func (quietSignal) Debug(string, string)   {}
func (quietSignal) Info(string, string)    {}
func (quietSignal) Warning(string, string) {}
func (quietSignal) Error(string, string)   {}
func (quietSignal) Configure(string)       {}

func inboxReason(err error) string {
	switch {
	case errors.Is(err, errWebConfirmation):
		return "browser_required"
	case errors.Is(err, errAccountSuspended):
		return "account_suspended"
	case errors.Is(err, errRateLimited):
		return "rate_limited"
	case errors.Is(err, errSMSUnavailable):
		return "sms_unavailable"
	case errors.Is(err, errEncryption):
		return "encryption"
	case errors.Is(err, errVault), errors.Is(err, errVaultStorage):
		return "storage"
	case errors.Is(err, errInboxExpired):
		return "expired"
	case errors.Is(err, errInboxOffline):
		return "offline"
	case errors.Is(err, errInboxBusy), errors.Is(err, errVaultBusy):
		return "busy"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	default:
		return "service"
	}
}

func main() {
	var sink signallog.Loggable = quietSignal{}
	signallog.Setup(&sink)
	log.SetOutput(io.Discard)
	zerolog.SetGlobalLevel(zerolog.Disabled)
	debug.SetTraceback("none")
	defer func() {
		if recover() != nil {
			os.Exit(1)
		}
	}()
	s := server{ops: operations{
		open: openInbox, resume: resumeInbox, saved: savedInbox, forget: forgetInbox, why: inboxReason,
		login: func() loginDriver { return mobileLoginClient(nil).MessengerLite },
	}}
	stream := s.channel.Split(os.Stdin, os.Stderr)
	defer stream.Close()
	s.serve(stream, os.Stdout)
}
