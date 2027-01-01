package main

import "golang.org/x/sys/unix"

func openVaultDirectory(base string, flags int) (int, error) {
	return unix.Open(base, flags|unix.O_NOFOLLOW_ANY, 0)
}

func commitNewFile(dir int, tmp, name string) error {
	return unix.RenameatxNp(dir, tmp, dir, name, unix.RENAME_EXCL)
}
