//go:build (darwin && arm64) || (linux && (amd64 || arm64))

package main

import (
	"encoding/json"
	"path/filepath"
	"time"
	"unsafe"

	"github.com/ebitengine/purego"
)

type native struct {
	create  func() int32
	send    func(int32, *byte)
	receive func(float64) *byte
	execute func(*byte) *byte
	strnlen func(*byte, uintptr) uintptr
}

func loadTDJSON(dir string) (*native, error) {
	path := filepath.Join(dir, tdJSONName)
	if !trustedLibraryPath(dir, true) || !trustedLibraryPath(path, false) {
		return nil, errLibrary
	}
	handle, err := purego.Dlopen(path, purego.RTLD_NOW|purego.RTLD_LOCAL)
	if err != nil {
		return nil, errLibrary
	}
	lib := new(native)
	for _, symbol := range []struct {
		handle uintptr
		name   string
		target any
	}{
		{handle, "td_create_client_id", &lib.create},
		{handle, "td_send", &lib.send},
		{handle, "td_receive", &lib.receive},
		{handle, "td_execute", &lib.execute},
		{purego.RTLD_DEFAULT, "strnlen", &lib.strnlen},
	} {
		addr, err := purego.Dlsym(symbol.handle, symbol.name)
		if err != nil || addr == 0 {
			_ = purego.Dlclose(handle)
			return nil, errLibrary
		}
		purego.RegisterFunc(symbol.target, addr)
	}
	return lib, disableLogging(lib)
}

// The pointer expires at the next td_receive or td_execute on this thread.
func (d *native) copyResponse(p *byte) json.RawMessage {
	if p == nil {
		return nil
	}
	const limit = 12 << 20
	n := d.strnlen(p, limit+1)
	if n == 0 || n > limit {
		return json.RawMessage{}
	}
	return append(json.RawMessage(nil), unsafe.Slice(p, n)...)
}

func (d *native) Execute(query string) json.RawMessage {
	request := append([]byte(query), 0)
	return d.copyResponse(d.execute(&request[0]))
}

func (d *native) Create() int32 {
	return d.create()
}

func (d *native) Send(id int32, query json.RawMessage) {
	request := make([]byte, len(query)+1)
	copy(request, query)
	d.send(id, &request[0])
	clear(request)
}

func (d *native) Receive(timeout time.Duration) json.RawMessage {
	return d.copyResponse(d.receive(timeout.Seconds()))
}
