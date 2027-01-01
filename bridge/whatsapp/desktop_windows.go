package main

import (
	"errors"
	"runtime"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	desktopFamily = "5319275A.WhatsAppDesktop_cv1g1gvanyjgm"
	desktopAppID  = desktopFamily + "!App"

	// ShObjIdl_core.h, including the three IUnknown slots.
	desktopRelease             = 2
	desktopActivateApplication = 3
	desktopActivateForProtocol = 5
	desktopLocalServer         = 4 // CLSCTX_LOCAL_SERVER
)

var (
	errDesktop          = errors.New("WhatsApp Desktop unavailable")
	desktopManagerClass = windows.GUID{Data1: 0x45ba127d, Data2: 0x10a8, Data3: 0x46ea, Data4: [8]byte{0x8a, 0xb7, 0x56, 0xea, 0x90, 0x78, 0x94, 0x3c}}
	desktopManagerIID   = windows.GUID{Data1: 0x2e941141, Data2: 0x7f97, Data3: 0x4756, Data4: [8]byte{0xba, 0x1d, 0x9d, 0xec, 0xde, 0x89, 0x4a, 0x3d}}
	desktopItemIID      = windows.GUID{Data1: 0x43826d1e, Data2: 0xe718, Data3: 0x42ee, Data4: [8]byte{0xbc, 0x55, 0xa1, 0xe2, 0x61, 0xc3, 0x7b, 0xfe}}
	desktopArrayIID     = windows.GUID{Data1: 0xb63ea76d, Data2: 0x1f85, Data3: 0x456f, Data4: [8]byte{0xa1, 0x9c, 0x48, 0x15, 0x9e, 0xfa, 0x85, 0x8b}}

	desktopPackages = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetPackagesByPackageFamily")
	desktopCreate   = windows.NewLazySystemDLL("ole32.dll").NewProc("CoCreateInstance")
	desktopShell    = windows.NewLazySystemDLL("shell32.dll")
	desktopItem     = desktopShell.NewProc("SHCreateItemFromParsingName")
	desktopArray    = desktopShell.NewProc("SHCreateShellItemArrayFromShellItem")
)

// Probe just the official Store family for the current Windows user. No COM
// activation or protocol-handler lookup takes place when reporting capability.
func desktopAvailable() bool {
	if desktopPackages.Find() != nil {
		return false
	}
	family, _ := windows.UTF16PtrFromString(desktopFamily)
	var count, size uint32
	code, _, _ := desktopPackages.Call(uintptr(unsafe.Pointer(family)), uintptr(unsafe.Pointer(&count)), 0,
		uintptr(unsafe.Pointer(&size)), 0)
	return desktopPackagePresent(code, count, size)
}

func desktopPackagePresent(code uintptr, count, size uint32) bool {
	// A non-empty result needs buffers on a second call. We don't need names.
	return uint32(code) == uint32(windows.ERROR_INSUFFICIENT_BUFFER) && count > 0 && size > 0
}

func openWhatsAppDesktop(phone string) error {
	return openDesktopWith(phone, desktopAvailable, activateDesktop)
}

func openDesktopWith(phone string, available func() bool, activate func(string, []uint16) bool) error {
	if (phone != "" && !internationalNumber.MatchString(phone)) || !available() {
		return errDesktop
	}
	var uri []uint16
	if phone != "" {
		uri, _ = windows.UTF16FromString("whatsapp://send?phone=" + phone)
		if len(uri) == 0 {
			return errDesktop
		}
		defer clear(uri)
	}
	if !activate(desktopAppID, uri) {
		return errDesktop
	}
	return nil
}

type desktopObject struct{ vtable *[6]uintptr }

func (obj *desktopObject) release() {
	syscall.SyscallN(obj.vtable[desktopRelease], uintptr(unsafe.Pointer(obj)))
}

// The shell items carry data to the explicit AUMID only. Never invoke the
// default handler, retry a failed URI as another launch, or pass command text.
func activateDesktop(appID string, uri []uint16) bool {
	if desktopCreate.Find() != nil || (uri != nil && (desktopItem.Find() != nil || desktopArray.Find() != nil)) {
		return false
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	// Both S_OK and S_FALSE need a matching CoUninitialize on this thread.
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != syscall.Errno(1) {
		return false
	}
	defer windows.CoUninitialize()
	var manager *desktopObject
	hr, _, _ := desktopCreate.Call(uintptr(unsafe.Pointer(&desktopManagerClass)), 0, desktopLocalServer,
		uintptr(unsafe.Pointer(&desktopManagerIID)), uintptr(unsafe.Pointer(&manager)))
	if uint32(hr) != 0 || manager == nil {
		return false
	}
	defer manager.release()
	app, _ := windows.UTF16PtrFromString(appID)
	var pid uint32
	if uri == nil {
		hr, _, _ = syscall.SyscallN(manager.vtable[desktopActivateApplication], uintptr(unsafe.Pointer(manager)),
			uintptr(unsafe.Pointer(app)), 0, 0, uintptr(unsafe.Pointer(&pid)))
	} else {
		var item, array *desktopObject
		hr, _, _ = desktopItem.Call(uintptr(unsafe.Pointer(&uri[0])), 0, uintptr(unsafe.Pointer(&desktopItemIID)),
			uintptr(unsafe.Pointer(&item)))
		if uint32(hr) != 0 || item == nil {
			return false
		}
		defer item.release()
		hr, _, _ = desktopArray.Call(uintptr(unsafe.Pointer(item)), uintptr(unsafe.Pointer(&desktopArrayIID)),
			uintptr(unsafe.Pointer(&array)))
		if uint32(hr) != 0 || array == nil {
			return false
		}
		defer array.release()
		hr, _, _ = syscall.SyscallN(manager.vtable[desktopActivateForProtocol], uintptr(unsafe.Pointer(manager)),
			uintptr(unsafe.Pointer(app)), uintptr(unsafe.Pointer(array)), uintptr(unsafe.Pointer(&pid)))
	}
	return uint32(hr) == 0 && pid != 0
}
