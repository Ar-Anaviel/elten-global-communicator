package main

import (
	"testing"
	"unicode/utf16"

	"golang.org/x/sys/windows"
)

func TestDesktopPackageProbe(t *testing.T) {
	short := uintptr(windows.ERROR_INSUFFICIENT_BUFFER)
	for _, tc := range []struct {
		result      uintptr
		count, size uint32
		present     bool
	}{
		{short, 1, 84, true},
		{short, 2, 168, true},
		{short, 0, 84, false},
		{short, 1, 0, false},
		{0, 0, 0, false},
		{uintptr(windows.ERROR_ACCESS_DENIED), 1, 84, false},
	} {
		if desktopPackagePresent(tc.result, tc.count, tc.size) != tc.present {
			t.Errorf("unexpected availability for %+v", tc)
		}
	}
}

func TestDesktopExplicitTarget(t *testing.T) {
	for _, phone := range []string{"", "1234567", "123456789012345"} {
		for _, success := range []bool{false, true} {
			checks, calls := 0, 0
			var buffer []uint16
			err := openDesktopWith(phone, func() bool {
				checks++
				return true
			}, func(id string, uri []uint16) bool {
				calls++
				if checks != 1 || id != "5319275A.WhatsAppDesktop_cv1g1gvanyjgm!App" {
					t.Fatal("activation must target the verified Store application")
				}
				if phone == "" {
					if uri != nil {
						t.Fatal("incoming launch must not carry a URI")
					}
				} else {
					if len(uri) == 0 || uri[len(uri)-1] != 0 ||
						string(utf16.Decode(uri[:len(uri)-1])) != "whatsapp://send?phone="+phone {
						t.Fatal("outgoing launch must contain only the selected chat")
					}
					buffer = uri
				}
				return success
			})
			if (err == nil) != success || checks != 1 || calls != 1 {
				t.Fatal("unexpected result, retry or fallback")
			}
			for _, unit := range buffer {
				if unit != 0 {
					t.Fatal("URI buffer was not cleared after the activation attempt")
				}
			}
		}
	}
}

func TestDesktopRejectsInvalidOrUnavailable(t *testing.T) {
	neverActivate := func(string, []uint16) bool {
		t.Fatal("unexpected activation")
		return true
	}
	for _, phone := range []string{"", "123456789"} {
		if err := openDesktopWith(phone, func() bool { return false }, neverActivate); err != errDesktop {
			t.Fatal("missing package must fail without opening another application")
		}
	}
	for _, phone := range []string{
		"123456", "1234567890123456", "0123456789", "+123456789", "1234567\n", "1234567\x00",
		"1234567&text=hello", "1234567?call=1", "whatsapp://send?phone=1234567", "１２３４５６７",
	} {
		if err := openDesktopWith(phone, func() bool {
			t.Fatal("invalid number should fail before checking package availability")
			return true
		}, neverActivate); err != errDesktop {
			t.Fatal("invalid number must fail with a generic error")
		}
	}
}
