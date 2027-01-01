package main

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/windows"
)

func validVaultRoot(path string) bool {
	if len(filepath.VolumeName(path)) != 2 {
		return false
	}
	for current := path; ; current = filepath.Dir(current) {
		info, err := os.Lstat(current)
		if err != nil || !vaultPrivateDir(info, true) {
			return false
		}
		if current == filepath.Dir(current) {
			return true
		}
	}
}

func vaultPrivateDir(info os.FileInfo, _ bool) bool {
	attrs, ok := info.Sys().(*syscall.Win32FileAttributeData)
	return ok && info.IsDir() && attrs.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT == 0
}

func vaultPrivateFile(f *os.File) bool {
	var info windows.ByHandleFileInformation
	return windows.GetFileInformationByHandle(windows.Handle(f.Fd()), &info) == nil &&
		info.NumberOfLinks == 1 && info.FileAttributes&(windows.FILE_ATTRIBUTE_DIRECTORY|windows.FILE_ATTRIBUTE_REPARSE_POINT) == 0
}

func takeVaultLock(f *os.File) error {
	err := windows.LockFileEx(windows.Handle(f.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &windows.Overlapped{})
	if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
		return errVaultBusy
	}
	if err != nil {
		return errVaultStorage
	}
	return nil
}

func (v *messengerVault) destroyKey() error { return nil }

func (v *messengerVault) crypt(src []byte, encrypt bool) ([]byte, error) {
	return vaultProtection.DPAPI(v.profile, src, encrypt)
}
