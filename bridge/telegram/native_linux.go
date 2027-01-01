//go:build amd64 || arm64

package main

const tdJSONName = "libtdjson.so"
const systemTempDir = "/tmp"

func loadNative(dir string) (*native, error) {
	return loadTDJSON(dir)
}
