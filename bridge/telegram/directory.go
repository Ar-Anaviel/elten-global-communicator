package main

import (
	"crypto/rand"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

var errDirectory = errors.New("invalid temporary directory")

type workspace struct {
	parent *os.Root
	owned  *os.Root
	path   string
	info   os.FileInfo
}

func newWorkspaceIn(dir string) (*workspace, error) {
	name := "egc-td-" + rand.Text()
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, errDirectory
	}
	if err := root.Mkdir(name, 0700); err != nil {
		root.Close()
		return nil, errDirectory
	}
	path := filepath.Join(dir, name)
	owned, err := root.OpenRoot(name)
	if err != nil {
		root.Remove(name)
		root.Close()
		return nil, errDirectory
	}
	info, err := owned.Stat(".")
	if err != nil || !info.IsDir() || !ordinaryPath(path, true) {
		owned.Close()
		root.Remove(name)
		root.Close()
		return nil, errDirectory
	}
	return &workspace{parent: root, owned: owned, path: path, info: info}, nil
}

func checkWorkspace() error {
	work, err := newWorkspace()
	if err != nil {
		return err
	}
	err = work.owned.WriteFile("probe", []byte{0}, 0600)
	if cleanup := work.remove(); cleanup != nil || err != nil {
		return errDirectory
	}
	return nil
}

func (w *workspace) remove() error {
	defer w.parent.Close()
	defer w.owned.Close()
	name := filepath.Base(w.path)
	if !strings.HasPrefix(name, "egc-td-") || filepath.Dir(w.path) != w.parent.Name() ||
		!ordinaryPath(w.path, true) {
		return errDirectory
	}
	info, err := w.parent.Lstat(name)
	if err != nil || !os.SameFile(info, w.info) {
		return errDirectory
	}
	if err = filepath.WalkDir(w.path, func(path string, d fs.DirEntry, err error) error {
		if err != nil || !ordinaryPath(path, d.IsDir()) {
			return errDirectory
		}
		return nil
	}); err != nil {
		return errDirectory
	}
	children, err := fs.ReadDir(w.owned.FS(), ".")
	if err != nil {
		return errDirectory
	}
	// Recursion stays below the original directory handle, even if its path changes.
	for _, child := range children {
		if err = w.owned.RemoveAll(child.Name()); err != nil {
			return errDirectory
		}
	}
	if err = w.owned.Close(); err != nil {
		return errDirectory
	}
	info, err = w.parent.Lstat(name)
	if err != nil || !os.SameFile(info, w.info) {
		return errDirectory
	}
	return w.parent.Remove(name)
}
