package main

import (
	"errors"
	"os"
	"path/filepath"

	"egc.local/sessionvault"
	"golang.org/x/sys/windows"
)

type vaultLock = windows.Handle

func (v *vault) openSealed() (*os.File, error) {
	return os.Open(v.path)
}

func openVault(base, profile string) (*vault, string) {
	if !sessionvault.ValidProfile(profile) {
		return nil, "format"
	}
	if !filepath.IsAbs(base) || len(filepath.VolumeName(base)) != 2 {
		return nil, "storage"
	}
	for part := base; ; part = filepath.Dir(part) {
		if attrs, err := fileAttributes(part); err != nil || attrs&windows.FILE_ATTRIBUTE_DIRECTORY == 0 {
			return nil, "storage"
		}
		if part == filepath.Dir(part) {
			break
		}
	}
	dir := base
	for _, part := range []string{"WhatsApp", profile} {
		dir = filepath.Join(dir, part)
		if err := os.Mkdir(dir, 0700); err != nil && !os.IsExist(err) {
			return nil, "storage"
		}
		attrs, err := fileAttributes(dir)
		if err != nil || attrs&windows.FILE_ATTRIBUTE_DIRECTORY == 0 {
			return nil, "storage"
		}
	}
	name, err := nativePath(filepath.Join(dir, "session.lock"))
	if err != nil {
		return nil, "storage"
	}
	lock, err := windows.CreateFile(name, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil,
		windows.OPEN_ALWAYS, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
		return nil, "busy"
	}
	if err != nil {
		return nil, "storage"
	}
	v := &vault{profile: profile, path: filepath.Join(dir, "session.dpapi"), lock: lock}
	if err := v.removeFile(v.path + ".new"); err != nil {
		v.close()
		return nil, "storage"
	}
	return v, ""
}

func nativePath(path string) (*uint16, error) {
	return windows.UTF16PtrFromString(`\\?\` + filepath.Clean(path))
}

func fileAttributes(path string) (uint32, error) {
	name, err := nativePath(path)
	if err != nil {
		return 0, err
	}
	attrs, err := windows.GetFileAttributes(name)
	if err != nil {
		return 0, err
	}
	if attrs&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		return 0, errStorage
	}
	return attrs, nil
}

func (v *vault) close() {
	if v.lock != 0 {
		windows.CloseHandle(v.lock)
		v.lock = 0
	}
}

func (v *vault) exists() (bool, error) {
	attrs, err := fileAttributes(v.path)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil || attrs&windows.FILE_ATTRIBUTE_DIRECTORY != 0 {
		return false, errStorage
	}
	return true, nil
}

func (v *vault) removeFile(path string) error {
	attrs, err := fileAttributes(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil || attrs&windows.FILE_ATTRIBUTE_DIRECTORY != 0 {
		return errStorage
	}
	return os.Remove(path)
}

func (v *vault) forget() error {
	if err := v.removeFile(v.historyPath() + ".new"); err != nil {
		return errStorage
	}
	if err := v.removeFile(v.historyPath()); err != nil {
		return errStorage
	}
	return v.removeFile(v.path)
}

func (v *vault) crypt(src []byte, encrypt bool) ([]byte, error) {
	return vaultProtection.DPAPI(v.profile, src, encrypt)
}

func (v *vault) commit(sealed []byte, replace bool) error {
	tmp := v.path + ".new"
	from, err := nativePath(tmp)
	if err != nil {
		return errStorage
	}
	to, err := nativePath(v.path)
	if err != nil {
		return errStorage
	}
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return errStorage
	}
	defer os.Remove(tmp)
	_, err = f.Write(sealed)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err != nil || closeErr != nil {
		return errStorage
	}
	flags := uint32(windows.MOVEFILE_WRITE_THROUGH)
	if replace {
		flags |= windows.MOVEFILE_REPLACE_EXISTING
	}
	return windows.MoveFileEx(from, to, flags)
}
