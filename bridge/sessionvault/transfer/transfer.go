// Package transfer exchanges attachment bodies outside the JSON control pipe.
package transfer

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
)

var errInvalid = errors.New("invalid temporary attachment")

func Valid(id string) bool {
	if len(id) != 32 {
		return false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

func Open(id string) (*os.File, error)   { return access(id, false) }
func Create(id string) (*os.File, error) { return access(id, true) }

func Temp() (*os.File, error) {
	return os.CreateTemp("", "egk-forward-")
}

func access(id string, create bool) (*os.File, error) {
	if !Valid(id) {
		return nil, errInvalid
	}
	dir := filepath.Join(os.TempDir(), "egk-transfer-"+id)
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || runtime.GOOS != "windows" && info.Mode().Perm()&0077 != 0 {
		return nil, errInvalid
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	current, err := root.Stat(".")
	if err != nil || !os.SameFile(info, current) {
		return nil, errInvalid
	}
	const name = "payload"
	flags := os.O_RDWR
	if create {
		flags |= os.O_CREATE | os.O_EXCL
	} else {
		info, err = root.Lstat(name)
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
			return nil, errInvalid
		}
	}
	file, err := root.OpenFile(name, flags, 0600)
	if err != nil {
		return nil, err
	}
	opened, err := file.Stat()
	if err != nil || !opened.Mode().IsRegular() || !create && !os.SameFile(info, opened) {
		file.Close()
		return nil, errInvalid
	}
	return file, nil
}
