package sessionvault

import (
	"bytes"
	"context"
	"errors"
	"os/exec"
	"time"
)

func (p Protection) SystemKeys(run KeychainCommand) secretService {
	if run == nil {
		run = runSecretTool
	}
	return secretService{p, run}
}

func runSecretTool(input []byte, args ...string) ([]byte, error) {
	if len(args) == 0 {
		return nil, ErrStorage
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/secret-tool", args...)
	cmd.Stdin = bytes.NewReader(input)
	var output, diagnostic toolOutput
	cmd.Stdout, cmd.Stderr = &output, &diagnostic
	err := cmd.Run()
	defer clear(diagnostic.bytes())
	if ctx.Err() != nil || len(diagnostic.bytes()) != 0 {
		clear(output.bytes())
		return nil, ErrStorage
	}
	if err != nil {
		defer clear(output.bytes())
		var status *exec.ExitError
		// A cancelled unlock can also return status 1 without a diagnostic.
		// The caller must confirm absence before creating or deleting.
		if errors.As(err, &status) && status.ExitCode() == 1 && len(output.bytes()) == 0 &&
			(args[0] == "lookup" || args[0] == "clear") {
			return nil, errNoSecret
		}
		return nil, ErrStorage
	}
	if args[0] != "lookup" && len(output.bytes()) != 0 {
		clear(output.bytes())
		return nil, ErrStorage
	}
	return output.bytes(), nil
}
