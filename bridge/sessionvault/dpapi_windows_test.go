package sessionvault

import (
	"bytes"
	"strings"
	"testing"
)

func TestDPAPIServiceBindings(t *testing.T) {
	profile := strings.Repeat("a", 64)
	history := "history/1/" + profile + "/synthetic-device"
	wa, ms := WhatsApp(4096), Messenger(4096)
	data := []byte("synthetic session")
	for _, tc := range []struct {
		store, other  Protection
		scope, prefix string
	}{
		{wa, ms, profile, "EltenGlobalCommunicator/WhatsApp/1/"},
		{wa, ms, history, "EltenGlobalCommunicator/WhatsApp/1/"},
		{ms, wa, profile, "EltenGlobalCommunicator/Messenger/1/"},
	} {
		if tc.store.entropyPrefix != tc.prefix {
			t.Fatal("changed DPAPI entropy prefix")
		}
		sealed, err := tc.store.DPAPI(tc.scope, data, true)
		if err != nil || bytes.Contains(sealed, data) {
			t.Fatal("protection failed")
		}
		plain, err := tc.store.DPAPI(tc.scope, sealed, false)
		if err != nil || !bytes.Equal(plain, data) {
			t.Fatal("round trip failed")
		}
		if _, err := tc.other.DPAPI(tc.scope, sealed, false); err != ErrStorage {
			t.Fatal("accepted a different service")
		}
		if _, err := tc.store.DPAPI(tc.scope+"/other", sealed, false); err != ErrStorage {
			t.Fatal("accepted a different scope")
		}
	}
	small := Messenger(len(data))
	if _, err := small.DPAPI(profile, data, true); err != ErrStorage {
		t.Fatal("ignored output limit")
	}
}
