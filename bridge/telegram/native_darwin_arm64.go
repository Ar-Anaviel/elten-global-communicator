package main

import "golang.org/x/sys/unix"

const tdJSONName = "libtdjson.dylib"
const systemTempDir = "/private/tmp"

func loadNative(dir string) (*native, error) {
	product, err := unix.Sysctl("kern.osproductversion")
	if err != nil {
		return nil, errLibrary
	}
	if err = checkMacOSVersion(product); err != nil {
		return nil, err
	}
	return loadTDJSON(dir)
}
