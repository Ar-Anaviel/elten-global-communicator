package main

import (
	"strings"

	"golang.org/x/sys/unix"
)

// Keep each verified parent open until its child is open. O_NOFOLLOW alone
// on an absolute pathname would still follow links in intermediate components.
func openVaultDirectory(base string, flags int) (int, error) {
	dir, err := unix.Open("/", flags, 0)
	if err != nil {
		return -1, err
	}
	for part := range strings.SplitSeq(strings.TrimPrefix(base, "/"), "/") {
		next, err := unix.Openat(dir, part, flags|unix.O_NOFOLLOW, 0)
		unix.Close(dir)
		if err != nil {
			return -1, err
		}
		dir = next
	}
	return dir, nil
}

func commitNewFile(dir int, tmp, name string) error {
	return unix.Renameat2(dir, tmp, dir, name, unix.RENAME_NOREPLACE)
}
