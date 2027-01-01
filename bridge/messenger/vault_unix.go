//go:build darwin || linux

package main

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/unix"
)

func validVaultRoot(dir string) bool {
	real, err := filepath.EvalSymlinks(dir)
	return err == nil && real == dir
}

func vaultPrivateDir(info os.FileInfo, base bool) bool {
	st, ok := info.Sys().(*syscall.Stat_t)
	mask := os.FileMode(0077)
	if base {
		mask = 0022
	}
	return ok && info.IsDir() && st.Uid == uint32(os.Geteuid()) && info.Mode().Perm()&mask == 0
}

func vaultPrivateFile(f *os.File) bool {
	var st unix.Stat_t
	return unix.Fstat(int(f.Fd()), &st) == nil && st.Mode&unix.S_IFMT == unix.S_IFREG && st.Uid == uint32(os.Geteuid()) && st.Nlink == 1 && st.Mode&0077 == 0
}

func takeVaultLock(f *os.File) error {
	err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB)
	if errors.Is(err, unix.EWOULDBLOCK) {
		return errVaultBusy
	}
	if err != nil {
		return errVaultStorage
	}
	return nil
}

func (v *messengerVault) crypt(data []byte, encrypt bool) ([]byte, error) {
	if v.key == nil {
		exists, err := v.exists(vaultName)
		if err != nil {
			return nil, errVaultStorage
		}
		if !exists && encrypt {
			v.key, err = vaultProtection.SystemKeys(v.keychain).Create(v.profile)
		} else {
			v.key, err = vaultProtection.SystemKeys(v.keychain).Read(v.profile)
		}
		if err != nil {
			return nil, errVaultStorage
		}
	}
	return vaultProtection.CryptWithKey(v.key, v.profile, data, encrypt)
}

func (v *messengerVault) destroyKey() error {
	return vaultProtection.SystemKeys(v.keychain).Delete(v.profile)
}
