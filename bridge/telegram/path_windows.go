package main

import (
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows"
)

func newWorkspace() (*workspace, error) {
	dir, err := tempDirectory()
	if err == nil {
		if work, err := newWorkspaceIn(dir); err == nil {
			return work, nil
		}
	}
	// TMP can be stale, redirected or unwritable. Never follow a junction
	// or fall back to a shared directory for a Telegram session.
	profile, err := windows.KnownFolderPath(windows.FOLDERID_LocalAppData, 0)
	if err != nil {
		return nil, errDirectory
	}
	profile, err = workspaceDirectory(profile)
	if err != nil {
		return nil, errDirectory
	}
	return newWorkspaceIn(profile)
}

func tempDirectory() (string, error) {
	return workspaceDirectory(os.TempDir())
}

func workspaceDirectory(path string) (string, error) {
	dir := filepath.Clean(path)
	// Windows may supply an 8.3 alias for an ancestor of TEMP. Only expand
	// names here, never resolve a junction or relax the DLL/cleanup checks.
	if !ordinaryComponents(dir, true) {
		return "", errDirectory
	}
	ptr, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return "", errDirectory
	}
	size, err := windows.GetLongPathName(ptr, nil, 0)
	if err != nil || size == 0 {
		return "", errDirectory
	}
	buf := make([]uint16, size)
	n, err := windows.GetLongPathName(ptr, &buf[0], size)
	if err != nil || n == 0 || n >= size {
		return "", errDirectory
	}
	long := windows.UTF16ToString(buf[:n])
	if !ordinaryPath(long, true) {
		return "", errDirectory
	}
	if !strings.EqualFold(dir, long) {
		before, err := os.Stat(dir)
		if err != nil {
			return "", errDirectory
		}
		after, err := os.Stat(long)
		if err != nil || !os.SameFile(before, after) {
			return "", errDirectory
		}
	}
	return long, nil
}

func ordinaryPath(path string, directory bool) bool {
	if !ordinaryComponents(path, directory) {
		return false
	}
	real, err := filepath.EvalSymlinks(path)
	return err == nil && strings.EqualFold(filepath.Clean(path), real)
}

func ordinaryComponents(path string, directory bool) bool {
	if !filepath.IsAbs(path) || len(filepath.VolumeName(path)) != 2 {
		return false
	}
	for current := filepath.Clean(path); ; current = filepath.Dir(current) {
		ptr, err := windows.UTF16PtrFromString(current)
		if err != nil {
			return false
		}
		attrs, err := windows.GetFileAttributes(ptr)
		if err != nil || attrs&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 ||
			(attrs&windows.FILE_ATTRIBUTE_DIRECTORY != 0) != directory {
			return false
		}
		if filepath.Dir(current) == current {
			return true
		}
		directory = true
	}
}
