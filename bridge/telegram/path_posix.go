//go:build (darwin && arm64) || (linux && (amd64 || arm64))

package main

import (
	"os"
	"path/filepath"
	"runtime"
	"syscall"
)

func newWorkspace() (*workspace, error) {
	dir, err := tempDirectory()
	if err != nil {
		return nil, err
	}
	return newWorkspaceIn(dir)
}

func tempDirectory() (string, error) {
	// macOS exposes /var and /tmp through symlinks into /private.
	path := filepath.Clean(os.TempDir())
	dir, err := filepath.EvalSymlinks(path)
	macAlias := runtime.GOOS == "darwin" && dir == "/private"+path
	if err != nil || !filepath.IsAbs(path) || (dir != path && !macAlias) {
		return "", errDirectory
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() {
		return "", errDirectory
	}
	uid := info.Sys().(*syscall.Stat_t).Uid
	if uid == uint32(os.Geteuid()) && info.Mode().Perm()&0022 == 0 {
		return dir, nil
	}
	if dir == systemTempDir && uid == 0 && info.Mode()&os.ModeSticky != 0 {
		return dir, nil
	}
	return "", errDirectory
}

func ordinaryPath(path string, directory bool) bool {
	if !filepath.IsAbs(path) {
		return false
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil || real != path {
		return false
	}
	info, err := os.Lstat(path)
	if err != nil || (directory && !info.IsDir()) || (!directory && !info.Mode().IsRegular()) {
		return false
	}
	stat := info.Sys().(*syscall.Stat_t)
	return stat.Uid == uint32(os.Geteuid()) && (directory || stat.Nlink == 1)
}

func trustedLibraryPath(path string, directory bool) bool {
	if !ordinaryPath(path, directory) {
		return false
	}
	info, err := os.Lstat(path)
	return err == nil && info.Mode().Perm()&0022 == 0
}
