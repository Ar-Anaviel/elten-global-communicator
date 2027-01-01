// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"io"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"github.com/pion/stun/v4"
	"go.mau.fi/mautrix-meta/pkg/messagix/endpoints"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

func TestRPTurnInvitation(t *testing.T) {
	if out := rpServers(nil); len(out) != 1 || !slices.Equal(out[0].URLs, []string{rpSTUN}) || out[0].Credential != nil {
		t.Fatal("an outgoing call inherited a relay")
	}
	ring := rpExample(t, rpFields{1: int32(4)}, rpFields{8: rpFields{20: rpFields{
		1: []rpFields{
			{1: []byte{127, 0, 0, 1}, 3: int32(3478)},
			{1: []byte{157, 240, 1, 1}, 2: netip.MustParseAddr("2a03:2880::1").AsSlice(), 3: int32(3478), 5: int32(443), 7: int32(5349)},
		}, 3: "test-user", 4: "test-password",
	}}})
	defer ring.erase()
	got := rpServers(&ring)
	if len(got) != 2 || got[0].Username != "" || got[0].Credential != nil ||
		got[1].Username != "test-user" || got[1].Credential != "test-password" ||
		!slices.Equal(got[1].URLs, []string{
			"turn:157.240.1.1:3478?transport=udp", "turn:157.240.1.1:443?transport=tcp", "turns:157.240.1.1:5349?transport=tcp",
			"turn:[2a03:2880::1]:3478?transport=udp", "turn:[2a03:2880::1]:443?transport=tcp", "turns:[2a03:2880::1]:5349?transport=tcp",
		}) {
		t.Fatal("unexpected servers")
	}
	for _, s := range got {
		for _, u := range s.URLs {
			if _, err := stun.ParseURI(u); err != nil {
				t.Fatal(err)
			}
		}
	}
	ring.body.fields(20)[4] = []byte("bad\ncredential")
	if len(rpServers(&ring)) != 1 {
		t.Fatal("invalid credentials accepted")
	}
}

func TestRPTurnValidation(t *testing.T) {
	for _, raw := range []string{"127.0.0.1", "192.168.0.1", "169.254.169.254", "0.0.0.0", "224.1.1.1", "::1",
		"::ffff:157.240.1.1", "2a03:2880::1%net", "192.0.2.1", "2001:db8::1", "1.1.1.1"} {
		if rpMetaAddress(netip.MustParseAddr(raw)) {
			t.Errorf("allowed %s", raw)
		}
	}
	v4, v6 := netip.MustParseAddr("31.13.64.1"), netip.MustParseAddr("2a03:2880::1")
	if rpRelays("user", "password", v6, v4, 3478, 443, 5349) != nil ||
		rpRelays("user", "password", v4, v6, 65536, -1, 22) != nil ||
		rpRelays("user", "", v4, v6, 3478, 443, 5349) != nil ||
		rpRelays(strings.Repeat("x", 513), "password", v4, v6, 3478, 443, 5349) != nil {
		t.Fatal("unexpected TURN configuration accepted")
	}
}

func TestRPTurnDiscoveryOrigin(t *testing.T) {
	for _, tc := range []struct {
		platform types.Platform
		origin   string
		want     bool
	}{
		{types.MessengerLiteIOS, endpoints.MessengerLiteIOSEndpoints["base_url"], true},
		{types.Facebook, endpoints.FacebookEndpoints["base_url"], true},
		{types.MessengerLiteIOS, "https://www.facebook.com.unrelated.invalid", false},
		{types.Facebook, "http://www.facebook.com", false},
		{types.MessengerLiteAndroid, rpMetaOrigin, false},
		{types.FacebookTor, rpMetaOrigin, false},
		{types.Unset, rpMetaOrigin, false},
	} {
		if got := rpTurnOriginAllowed(tc.platform, tc.origin); got != tc.want {
			t.Errorf("platform %v origin %q: allowed = %v, want %v", tc.platform, tc.origin, got, tc.want)
		}
	}
}

func TestRPTurnAuthenticatedDiscovery(t *testing.T) {
	const payload = `for (;;);{"payload":{"ip":"157.240.1.1","udp_port":"3478","tcp_port":443,"tls_port":"","username":"u","password":"p"}}`
	for _, tc := range []struct {
		name, body string
		code, want int
	}{
		{"success", payload, 200, 1},
		{"login_redirect", payload, 307, 0},
		{"rate_limit", payload, 429, 0},
		{"untrusted", strings.ReplaceAll(payload, "157.240.1.1", "127.0.0.1"), 200, 0},
		{"hostname", strings.ReplaceAll(payload, "157.240.1.1", "unrelated.invalid"), 200, 0},
		{"bad_json", "not_json", 200, 0},
		{"large", payload + strings.Repeat(" ", rpTurnMaxResponse), 200, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			client := &http.Client{Transport: testMediaHandler(func(r *http.Request) (*http.Response, error) {
				calls++
				if r.Method != "POST" || r.URL.String() != rpTurnURL || r.Header.Get("Cookie") != "test=yes" || r.Header.Get("Origin") != rpMetaOrigin {
					t.Fatal("unexpected request")
				}
				data, err := io.ReadAll(r.Body)
				_ = r.Body.Close()
				if err != nil || string(data) != "test=form" {
					t.Fatal("unexpected form")
				}
				return &http.Response{StatusCode: tc.code, Header: http.Header{"Location": {"https://unrelated.invalid/"}}, Body: io.NopCloser(strings.NewReader(tc.body)), ContentLength: -1}, nil
			})}
			h := http.Header{"Cookie": {"test=yes"}}
			out := rpRequestRelays(t.Context(), client, h, "test=form")
			if len(out) != tc.want || calls != 1 || client.CheckRedirect != nil || h.Get("Origin") != "" {
				t.Fatal("unexpected TURN response, request count or changed shared session")
			}
			if len(out) > 0 && (out[0].Username != "u" || out[0].Credential != "p" || len(out[0].URLs) != 2) {
				t.Fatal("missing relay")
			}
			cancelled, cancel := context.WithCancel(t.Context())
			cancel()
			if rpRequestRelays(cancelled, client, h, "test=form") != nil || rpRequestRelays(t.Context(), client, nil, "test=form") != nil || calls != 1 {
				t.Fatal("request despite cancellation or missing login")
			}
		})
	}
	if new(Core).discoverRPServers(t.Context()) != nil {
		t.Fatal("discovery without a session")
	}
}
