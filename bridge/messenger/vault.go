package main

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync"

	"egc.local/sessionvault"
)

const (
	vaultName     = "session.dpapi"
	vaultLimit    = 64 << 20
	maxSealedSize = vaultLimit + (64 << 10)
)

var (
	vaultProtection = sessionvault.Messenger(maxSealedSize)
	errVaultStorage = sessionvault.ErrStorage
	errVaultBusy    = errors.New("busy")
	heldVaults      sync.Map
)

type messengerVault struct {
	mu       sync.Mutex
	profile  string
	dir      *os.Root
	lock     *os.File
	key      []byte
	keychain sessionvault.KeychainCommand
}

// Only Elten supplies the program's data directory. No machine-wide fallback.
func vaultBase() string {
	if len(os.Args) != 3 || os.Args[1] != "--data-dir" || !filepath.IsAbs(os.Args[2]) {
		return ""
	}
	return filepath.Clean(os.Args[2])
}

func openVaultAt(base, profile string, exclusive bool) (*messengerVault, error) {
	if !sessionvault.ValidProfile(profile) || !filepath.IsAbs(base) || filepath.Clean(base) != base {
		return nil, errVaultStorage
	}
	if !validVaultRoot(base) {
		return nil, errVaultStorage
	}
	info, err := os.Lstat(base)
	if err != nil || !vaultPrivateDir(info, true) {
		return nil, errVaultStorage
	}
	dir, err := os.OpenRoot(base)
	if err != nil {
		return nil, errVaultStorage
	}
	opened := false
	defer func() {
		if !opened {
			dir.Close()
		}
	}()
	for _, part := range []string{"Messenger", profile} {
		if exclusive {
			if err = dir.Mkdir(part, 0700); err != nil && !errors.Is(err, os.ErrExist) {
				return nil, errVaultStorage
			}
		}
		info, err = dir.Lstat(part)
		if errors.Is(err, os.ErrNotExist) && !exclusive {
			return nil, os.ErrNotExist
		}
		if err != nil || !vaultPrivateDir(info, false) {
			return nil, errVaultStorage
		}
		next, err := dir.OpenRoot(part)
		if err != nil {
			return nil, errVaultStorage
		}
		dir.Close()
		dir = next
	}
	v := &messengerVault{profile: profile, dir: dir}
	if exclusive {
		lock, err := v.file("session.lock", os.O_CREATE|os.O_RDWR)
		if err != nil {
			return nil, errVaultStorage
		}
		if err = takeVaultLock(lock); err != nil {
			lock.Close()
			return nil, err
		}
		v.lock = lock
		if err = v.remove(vaultName + ".new"); err != nil {
			lock.Close()
			return nil, errVaultStorage
		}
	}
	opened = true
	return v, nil
}

func (v *messengerVault) file(name string, flags int) (*os.File, error) {
	info, err := v.dir.Lstat(name)
	if errors.Is(err, os.ErrNotExist) {
		if flags&os.O_CREATE == 0 {
			return nil, os.ErrNotExist
		}
	} else if err != nil || !info.Mode().IsRegular() {
		return nil, errVaultStorage
	}
	f, err := v.dir.OpenFile(name, flags, 0600)
	if err != nil {
		return nil, errVaultStorage
	}
	if !vaultPrivateFile(f) {
		f.Close()
		return nil, errVaultStorage
	}
	return f, nil
}

func (v *messengerVault) close() {
	clear(v.key)
	v.key = nil
	if v.lock != nil {
		v.lock.Close()
		v.lock = nil
	}
	v.dir.Close()
}

func (v *messengerVault) exists(name string) (bool, error) {
	f, err := v.file(name, os.O_RDONLY)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, errVaultStorage
	}
	f.Close()
	return true, nil
}

func (v *messengerVault) remove(name string) error {
	found, err := v.exists(name)
	if err != nil || !found {
		return err
	}
	if v.dir.Remove(name) != nil {
		return errVaultStorage
	}
	return nil
}

func (v *messengerVault) load() ([]byte, error) {
	f, err := v.file(vaultName, os.O_RDONLY)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.Size() <= 0 || info.Size() > maxSealedSize {
		return nil, errVaultStorage
	}
	sealed := make([]byte, info.Size())
	defer clear(sealed)
	if _, err = io.ReadFull(f, sealed); err != nil {
		return nil, errVaultStorage
	}
	payload, err := v.crypt(sealed, false)
	if err != nil || len(payload) <= sha256.Size || len(payload) > vaultLimit+sha256.Size {
		clear(payload)
		return nil, errVaultStorage
	}
	data := payload[sha256.Size:]
	sum := sha256.Sum256(data)
	if !bytes.Equal(sum[:], payload[:sha256.Size]) {
		clear(payload)
		return nil, errVaultStorage
	}
	clear(payload[:sha256.Size])
	return data, nil
}

func (v *messengerVault) save(data []byte) error {
	if len(data) == 0 || len(data) > vaultLimit {
		return errVaultStorage
	}
	payload := make([]byte, sha256.Size+len(data))
	digest := sha256.Sum256(data)
	copy(payload, digest[:])
	copy(payload[sha256.Size:], data)
	sealed, err := v.crypt(payload, true)
	clear(payload)
	defer clear(sealed)
	if err != nil || len(sealed) == 0 || len(sealed) > maxSealedSize {
		return errVaultStorage
	}
	if _, err = v.exists(vaultName); err != nil {
		return errVaultStorage
	}
	const tmp = vaultName + ".new"
	f, err := v.file(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY)
	if err != nil {
		return errVaultStorage
	}
	defer v.dir.Remove(tmp)
	if _, err = f.Write(sealed); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err != nil || closeErr != nil {
		return errVaultStorage
	}
	if err = v.dir.Rename(tmp, vaultName); err != nil {
		return errVaultStorage
	}
	return nil
}

func lockVaultAt(base, profile string) (func(), error) {
	v, err := openVaultAt(base, profile, true)
	if err != nil {
		return nil, err
	}
	if _, present := heldVaults.LoadOrStore(profile, v); present {
		v.close()
		return nil, errVaultBusy
	}
	return sync.OnceFunc(func() {
		v.mu.Lock()
		defer v.mu.Unlock()
		heldVaults.CompareAndDelete(profile, v)
		v.close()
	}), nil
}

func lockVault(profile string) (func(), error) {
	return lockVaultAt(vaultBase(), profile)
}

func withVault(profile string, fn func(*messengerVault) error) error {
	value, ok := heldVaults.Load(profile)
	if !ok {
		unlock, err := lockVault(profile)
		if err != nil {
			return err
		}
		defer unlock()
		value, _ = heldVaults.Load(profile)
	}
	v := value.(*messengerVault)
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.lock == nil {
		return errVaultStorage
	}
	return fn(v)
}

func vaultLoad(profile string) (data []byte, err error) {
	err = withVault(profile, func(v *messengerVault) error {
		var readErr error
		data, readErr = v.load()
		return readErr
	})
	return
}

func vaultSave(profile string, data []byte) error {
	return withVault(profile, func(v *messengerVault) error { return v.save(data) })
}

func savedInboxAt(base, profile string) (bool, error) {
	v, err := openVaultAt(base, profile, false)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	defer v.close()
	return v.exists(vaultName)
}

func savedInbox(profile string) (bool, error) {
	return savedInboxAt(vaultBase(), profile)
}

func forgetInboxAt(base, profile string) error {
	v, err := openVaultAt(base, profile, true)
	if err != nil {
		return err
	}
	defer v.close()
	if _, err = v.exists(vaultName); err != nil {
		return errVaultStorage
	}
	if err = v.destroyKey(); err != nil {
		return errVaultStorage
	}
	return v.remove(vaultName)
}

func forgetInbox(profile string) error {
	return forgetInboxAt(vaultBase(), profile)
}
