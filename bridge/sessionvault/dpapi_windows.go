package sessionvault

import (
	"bytes"
	"unsafe"

	"golang.org/x/sys/windows"
)

func (p Protection) DPAPI(binding string, src []byte, encrypt bool) ([]byte, error) {
	if binding == "" || len(src) == 0 || len(src) > p.limit {
		return nil, ErrStorage
	}
	scope := []byte(p.entropyPrefix + binding)
	entropy := windows.DataBlob{Size: uint32(len(scope)), Data: &scope[0]}
	in := windows.DataBlob{Size: uint32(len(src)), Data: &src[0]}
	var out windows.DataBlob
	var err error
	if encrypt {
		err = windows.CryptProtectData(&in, nil, &entropy, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &out)
	} else {
		err = windows.CryptUnprotectData(&in, nil, &entropy, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &out)
	}
	if err != nil || out.Data == nil {
		return nil, ErrStorage
	}
	defer windows.LocalFree(windows.Handle(unsafe.Pointer(out.Data)))
	buf := unsafe.Slice(out.Data, out.Size)
	defer clear(buf)
	if len(buf) == 0 || len(buf) > p.limit {
		return nil, ErrStorage
	}
	return bytes.Clone(buf), nil
}
