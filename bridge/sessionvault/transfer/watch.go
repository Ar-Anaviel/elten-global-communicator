package transfer

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"time"
)

// Watch links cancellation on the UI side to the network request. Call stop
// after closing the payload so Windows can release a cancelled transfer.
func Watch(parent context.Context, id string) (context.Context, context.CancelFunc) {
	return watchTransfers(parent, []string{id})
}

func watchTransfers(parent context.Context, ids []string) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(parent)
	owners := make(map[string]os.FileInfo, len(ids))
	for _, id := range ids {
		if !Valid(id) {
			cancel()
			continue
		}
		dir := filepath.Join(os.TempDir(), "egk-transfer-"+id)
		owner, err := os.Lstat(dir)
		if err != nil || !owner.IsDir() || runtime.GOOS != "windows" && owner.Mode().Perm()&0077 != 0 {
			cancel()
			continue
		}
		owners[dir] = owner
	}
	abandoned := func() bool {
		for dir, owner := range owners {
			current, err := os.Lstat(dir)
			if err != nil || !os.SameFile(owner, current) {
				return true
			}
			if _, err = os.Lstat(filepath.Join(dir, "cancel")); !os.IsNotExist(err) {
				return true
			}
		}
		return false
	}
	var tasks sync.WaitGroup
	if ctx.Err() != nil || abandoned() {
		cancel()
	} else {
		tasks.Go(func() {
			tick := time.NewTicker(200 * time.Millisecond)
			defer tick.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-tick.C:
					if abandoned() {
						cancel()
						return
					}
				}
			}
		})
	}
	return ctx, sync.OnceFunc(func() {
		cancel()
		tasks.Wait()
		for dir, owner := range owners {
			cleanupCancelled(dir, owner)
		}
	})
}

func cleanupCancelled(dir string, owner os.FileInfo) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return
	}
	empty := removeCancelledFiles(root, owner)
	root.Close()
	if empty {
		if current, err := os.Lstat(dir); err == nil && os.SameFile(owner, current) {
			os.Remove(dir)
		}
	}
}

func removeCancelledFiles(root *os.Root, owner os.FileInfo) bool {
	current, err := root.Stat(".")
	if err != nil || !os.SameFile(owner, current) {
		return false
	}
	marker, err := root.Lstat("cancel")
	if err != nil || !marker.Mode().IsRegular() || marker.Size() != 0 {
		return false
	}
	if file, err := root.Lstat("payload"); err == nil {
		if !file.Mode().IsRegular() || root.Remove("payload") != nil {
			return false
		}
	} else if !os.IsNotExist(err) {
		return false
	}
	return root.Remove("cancel") == nil
}
