package sessionvault

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os/exec"
	"time"
)

func (p Protection) SystemKeys(run KeychainCommand) keychain {
	if run == nil {
		run = RunSecurity
	}
	return keychain{p, run}
}

type keychain struct {
	Protection
	run KeychainCommand
}

func (s keychain) Create(profile string) ([]byte, error) { return s.CreateKey(s.run, profile) }
func (s keychain) Read(profile string) ([]byte, error)   { return s.ReadKey(s.run, profile) }
func (s keychain) Delete(profile string) error           { return s.DeleteKey(s.run, profile) }

func RunSecurity(input []byte, args ...string) ([]byte, error) {
	if len(args) == 0 {
		return nil, ErrStorage
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/security", args...)
	cmd.Stdin = bytes.NewReader(input)
	cmd.Stderr = io.Discard
	var output toolOutput
	if args[0] == "find-generic-password" {
		cmd.Stdout = &output
	}
	err := cmd.Run()
	if err != nil {
		clear(output.bytes())
		// SecurityTool returns OSStatus as an eight-bit process exit status.
		var status *exec.ExitError
		if errors.As(err, &status) {
			switch {
			case args[0] == "delete-generic-password" && status.ExitCode() == 44: // errSecItemNotFound
				return nil, nil
			case args[0] == "-i" && status.ExitCode() == 45: // errSecDuplicateItem
				return nil, ErrKeyExists
			}
		}
		return nil, ErrStorage
	}
	return output.bytes(), nil
}
