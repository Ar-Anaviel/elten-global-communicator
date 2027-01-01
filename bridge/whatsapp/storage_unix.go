//go:build darwin || linux

package main

import (
	"os"
	"path/filepath"

	"egc.local/sessionvault"
	"golang.org/x/sys/unix"
)

// Session and history are opened relative to the same locked directory.
// Only the owning session closes the descriptors and releases the key.
type vaultLock = *unixVault

type unixVault struct {
	dir, lock int
	account   string
	key       []byte
	run       sessionvault.KeychainCommand
}

func (v *vault) crypt(src []byte, encrypt bool) ([]byte, error) {
	state := v.lock
	if state == nil || state.dir < 0 {
		return nil, errStorage
	}
	if state.key == nil {
		// A history checkpoint must never replace a missing session key.
		if v.profile != state.account {
			return nil, errStorage
		}
		var err error
		if encrypt {
			if saved, checkErr := v.exists(); checkErr != nil || saved {
				return nil, errStorage
			}
			state.key, err = vaultProtection.SystemKeys(state.run).Create(state.account)
		} else {
			state.key, err = vaultProtection.SystemKeys(state.run).Read(state.account)
		}
		if err != nil {
			return nil, errStorage
		}
	}
	return vaultProtection.CryptWithKey(state.key, v.profile, src, encrypt)
}

func openVault(base, profile string) (*vault, string) {
	if !sessionvault.ValidProfile(profile) {
		return nil, "format"
	}
	if !filepath.IsAbs(base) || filepath.Clean(base) != base {
		return nil, "storage"
	}
	const dirFlags = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_CLOEXEC
	dir, err := openVaultDirectory(base, dirFlags)
	if err != nil {
		return nil, "storage"
	}
	state := &unixVault{dir: dir, lock: -1, account: profile}
	v := &vault{profile: profile, lock: state}
	success := false
	defer func() {
		if !success {
			v.close()
		}
	}()
	var st unix.Stat_t
	if unix.Fstat(dir, &st) != nil || st.Uid != uint32(os.Geteuid()) || st.Mode&0022 != 0 {
		return nil, "storage"
	}
	for _, part := range []string{"WhatsApp", profile} {
		if err = unix.Mkdirat(state.dir, part, 0700); err != nil && err != unix.EEXIST {
			return nil, "storage"
		}
		next, err := unix.Openat(state.dir, part, dirFlags|unix.O_NOFOLLOW, 0)
		if err != nil {
			return nil, "storage"
		}
		unix.Close(state.dir)
		state.dir = next
		if unix.Fstat(next, &st) != nil || st.Uid != uint32(os.Geteuid()) || st.Mode&0077 != 0 {
			return nil, "storage"
		}
		base = filepath.Join(base, part)
	}
	lock, err := unix.Openat(state.dir, "session.lock", unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK, 0600)
	if err != nil {
		return nil, "storage"
	}
	state.lock = lock
	if unix.Fstat(lock, &st) != nil || !privateFile(&st) {
		return nil, "storage"
	}
	if err = unix.Flock(lock, unix.LOCK_EX|unix.LOCK_NB); err == unix.EWOULDBLOCK {
		return nil, "busy"
	} else if err != nil {
		return nil, "storage"
	}
	// All platforms use the same file names for the client's saved-session check.
	v.path = filepath.Join(base, "session.dpapi")
	if v.removeFile(v.path+".new") != nil {
		return nil, "storage"
	}
	success = true
	return v, ""
}

func privateFile(st *unix.Stat_t) bool {
	return st.Mode&unix.S_IFMT == unix.S_IFREG && st.Uid == uint32(os.Geteuid()) && st.Nlink == 1 && st.Mode&0077 == 0
}

func (v *vault) close() {
	if v.lock == nil {
		return
	}
	clear(v.lock.key)
	v.lock.key = nil
	if v.lock.lock >= 0 {
		unix.Close(v.lock.lock)
		v.lock.lock = -1
	}
	if v.lock.dir >= 0 {
		unix.Close(v.lock.dir)
		v.lock.dir = -1
	}
}

func (v *vault) checkFile(path string) (bool, error) {
	if filepath.Dir(path) != filepath.Dir(v.path) {
		return false, errStorage
	}
	var st unix.Stat_t
	err := unix.Fstatat(v.lock.dir, filepath.Base(path), &st, unix.AT_SYMLINK_NOFOLLOW)
	if err == unix.ENOENT {
		return false, nil
	}
	if err != nil || !privateFile(&st) {
		return false, errStorage
	}
	return true, nil
}

func (v *vault) exists() (bool, error) {
	return v.checkFile(v.path)
}

func (v *vault) openSealed() (*os.File, error) {
	fd, err := unix.Openat(v.lock.dir, filepath.Base(v.path), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, errStorage
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || !privateFile(&st) {
		unix.Close(fd)
		return nil, errStorage
	}
	return os.NewFile(uintptr(fd), v.path), nil
}

func (v *vault) removeFile(path string) error {
	found, err := v.checkFile(path)
	if err != nil || !found {
		return err
	}
	return unix.Unlinkat(v.lock.dir, filepath.Base(path), 0)
}

func (v *vault) forget() error {
	files := []string{v.historyPath() + ".new", v.historyPath(), v.path}
	for _, path := range files {
		if _, err := v.checkFile(path); err != nil {
			return errStorage
		}
	}
	if err := vaultProtection.SystemKeys(v.lock.run).Delete(v.lock.account); err != nil {
		return errStorage
	}
	clear(v.lock.key)
	v.lock.key = nil
	for _, path := range files {
		if v.removeFile(path) != nil {
			return errStorage
		}
	}
	return nil
}

func (v *vault) commit(sealed []byte, replace bool) error {
	dir := v.lock.dir
	name := filepath.Base(v.path)
	tmp := name + ".new"
	fd, err := unix.Openat(dir, tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return errStorage
	}
	f := os.NewFile(uintptr(fd), tmp)
	defer unix.Unlinkat(dir, tmp, 0)
	_, err = f.Write(sealed)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err != nil || closeErr != nil {
		return errStorage
	}
	if replace {
		if _, err := v.exists(); err != nil {
			return errStorage
		}
		return unix.Renameat(dir, tmp, dir, name)
	}
	return commitNewFile(dir, tmp, name)
}
