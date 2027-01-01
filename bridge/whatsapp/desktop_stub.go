//go:build !windows

package main

import "errors"

func desktopAvailable() bool { return false }

func openWhatsAppDesktop(string) error {
	return errors.New("WhatsApp Desktop unavailable")
}
