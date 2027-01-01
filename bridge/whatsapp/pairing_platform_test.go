package main

import "testing"

func TestPairingDisplayNameMatchesHost(t *testing.T) {
	for platform, expected := range map[string]string{
		"windows": "Chrome (Windows)",
		"darwin":  "Chrome (Mac OS)",
		"linux":   "Chrome (Linux)",
		"unknown": "",
	} {
		if got := pairingDisplayName(platform); got != expected {
			t.Errorf("%s: got %q, want %q", platform, got, expected)
		}
	}
}
