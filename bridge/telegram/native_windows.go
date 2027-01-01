package main

import (
	"encoding/json"
	"path/filepath"
	"runtime"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

type native struct {
	create, send, receive, execute uintptr
}

func loadNative(dir string) (*native, error) {
	if !ordinaryPath(dir, true) || !ordinaryPath(filepath.Join(dir, "libtdjson.dll"), false) {
		return nil, errLibrary
	}
	dll, err := windows.LoadLibraryEx(filepath.Join(dir, "libtdjson.dll"), 0,
		windows.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|windows.LOAD_LIBRARY_SEARCH_SYSTEM32)
	if err != nil {
		return nil, errLibrary
	}
	lib := new(native)
	for name, ptr := range map[string]*uintptr{"td_create_client_id": &lib.create, "td_send": &lib.send,
		"td_receive": &lib.receive, "td_execute": &lib.execute} {
		*ptr, err = windows.GetProcAddress(dll, name)
		if err != nil || *ptr == 0 {
			windows.FreeLibrary(dll)
			return nil, errLibrary
		}
	}
	return lib, disableLogging(lib)
}

var cStringLength = windows.NewLazySystemDLL("kernel32.dll").NewProc("lstrlenA")
var copyMemory = windows.NewLazySystemDLL("ntdll.dll").NewProc("RtlMoveMemory")

// TDLib invalidates the returned C string at the next td_receive or td_execute.
func copyResponse(address uintptr) json.RawMessage {
	if address == 0 {
		return nil
	}
	n, _, _ := cStringLength.Call(address)
	if n == 0 || n > 12<<20 {
		return json.RawMessage{}
	}
	result := make(json.RawMessage, n)
	copyMemory.Call(uintptr(unsafe.Pointer(&result[0])), address, n)
	runtime.KeepAlive(result)
	return result
}

func (d *native) Execute(query string) json.RawMessage {
	request := append([]byte(query), 0)
	ptr, _, _ := syscall.SyscallN(d.execute, uintptr(unsafe.Pointer(&request[0])))
	runtime.KeepAlive(request)
	return copyResponse(ptr)
}

func (d *native) Create() int32 {
	id, _, _ := syscall.SyscallN(d.create)
	return int32(id)
}

func (d *native) Send(id int32, query json.RawMessage) {
	request := make([]byte, len(query)+1)
	copy(request, query)
	syscall.SyscallN(d.send, uintptr(id), uintptr(unsafe.Pointer(&request[0])))
	clear(request)
}
