package transfer

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestWatch(t *testing.T) {
	temp := t.TempDir()
	for _, k := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(k, temp)
	}
	const id = "0123456789abcdef0123456789abcdef"
	dir := filepath.Join(os.TempDir(), "egk-transfer-"+id)
	for _, scenario := range []string{"missing", "ready", "before", "cancel", "removed", "replaced"} {
		t.Run(scenario, func(t *testing.T) {
			if scenario != "missing" {
				if err := os.Mkdir(dir, 0700); err != nil {
					t.Fatal(err)
				}
			}
			marker := func() {
				if err := os.WriteFile(filepath.Join(dir, "cancel"), nil, 0600); err != nil {
					t.Fatal(err)
				}
			}
			if scenario == "before" {
				marker()
			}
			ctx, stop := Watch(t.Context(), id)
			defer stop()
			if scenario == "missing" || scenario == "before" {
				if !errors.Is(ctx.Err(), context.Canceled) {
					t.Fatal("late transfer accepted")
				}
				return
			}
			if ctx.Err() != nil {
				t.Fatal("cancelled a live transfer")
			}
			switch scenario {
			case "ready":
				stop()
				if err := os.Remove(dir); err != nil {
					t.Fatal("live directory was removed")
				}
				return
			case "cancel":
				f, err := Create(id)
				if err != nil {
					t.Fatal(err)
				}
				marker()
				if err = f.Close(); err != nil {
					t.Fatal(err)
				}
			case "removed":
				if err := os.Remove(dir); err != nil {
					t.Fatal(err)
				}
			case "replaced":
				if err := os.Rename(dir, dir+"-old"); err != nil {
					t.Fatal(err)
				}
				if err := os.Mkdir(dir, 0700); err != nil {
					t.Fatal(err)
				}
				marker()
			}
			select {
			case <-ctx.Done():
			case <-time.After(3 * time.Second):
				t.Fatal("network request not cancelled")
			}
			stop()
			if _, err := os.Stat(dir); scenario == "replaced" {
				if err != nil {
					t.Fatal("deleted an unrelated directory")
				}
			} else if !os.IsNotExist(err) {
				t.Fatal("abandoned temporary directory")
			}
		})
	}
}
