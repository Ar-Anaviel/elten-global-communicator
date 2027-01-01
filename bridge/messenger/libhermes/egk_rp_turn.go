// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/google/go-querystring/query"
	"github.com/pion/webrtc/v4"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

// MessengerX RelayInfo and TURN discovery fields:
// https://github.com/MN1356/MessengerX/tree/7f216034389adbdd6f2f74a65cb48792b764dbac/backend/internal/client
const (
	rpMetaOrigin      = "https://www.facebook.com"
	rpTurnURL         = rpMetaOrigin + "/videocall/turndiscovery/?call_id=ZenonPlatform&version=1"
	rpSTUN            = "stun:stun.fbsbx.com:3478"
	rpTurnMaxResponse = 32 << 10
)

// Selected Meta AS32934 networks. Review the list during library updates
// against https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS32934
// Never trust arbitrary relay hosts or ports supplied in a call invitation.
var rpMetaNets = [...]netip.Prefix{
	netip.MustParsePrefix("31.13.24.0/21"),
	netip.MustParsePrefix("31.13.64.0/18"),
	netip.MustParsePrefix("45.64.40.0/22"),
	netip.MustParsePrefix("57.144.0.0/14"),
	netip.MustParsePrefix("66.220.144.0/20"),
	netip.MustParsePrefix("69.63.176.0/20"),
	netip.MustParsePrefix("69.171.224.0/19"),
	netip.MustParsePrefix("102.132.96.0/20"),
	netip.MustParsePrefix("103.4.96.0/22"),
	netip.MustParsePrefix("129.134.0.0/16"),
	netip.MustParsePrefix("157.240.0.0/16"),
	netip.MustParsePrefix("163.70.128.0/17"),
	netip.MustParsePrefix("163.77.128.0/17"),
	netip.MustParsePrefix("173.252.64.0/18"),
	netip.MustParsePrefix("179.60.192.0/22"),
	netip.MustParsePrefix("185.60.216.0/22"),
	netip.MustParsePrefix("185.89.216.0/22"),
	netip.MustParsePrefix("2a03:2880::/32"),
	netip.MustParsePrefix("2620:0:1c00::/40"),
}

func rpMetaAddress(addr netip.Addr) bool {
	for _, prefix := range rpMetaNets {
		if prefix.Contains(addr) {
			return true
		}
	}
	return false
}

func rpTurnCredential(value string) bool {
	if len(value) == 0 || len(value) > 512 {
		return false
	}
	for i := range len(value) {
		if value[i] < 0x21 || value[i] > 0x7e {
			return false
		}
	}
	return true
}

func rpRelays(user, password string, ipv4, ipv6 netip.Addr, udp, tcp, tls int64) []webrtc.ICEServer {
	if !rpTurnCredential(user) || !rpTurnCredential(password) {
		return nil
	}
	var urls []string
	for i, ip := range [...]netip.Addr{ipv4, ipv6} {
		if !rpMetaAddress(ip) || (i == 0) != ip.Is4() {
			continue
		}
		add := func(scheme string, port int64, transport string) {
			if port > 65535 || port < 1024 && port != 443 && !(port == 80 && transport == "tcp") {
				return
			}
			address := net.JoinHostPort(ip.String(), strconv.FormatInt(port, 10))
			urls = append(urls, scheme+":"+address+"?transport="+transport)
		}
		add("turn", udp, "udp")
		add("turn", tcp, "tcp")
		add("turns", tls, "tcp")
	}
	if len(urls) == 0 {
		return nil
	}
	return []webrtc.ICEServer{{URLs: urls, Username: user, Credential: password, CredentialType: webrtc.ICECredentialTypePassword}}
}

func rpServers(ring *rpSignal) []webrtc.ICEServer {
	servers := []webrtc.ICEServer{{URLs: []string{rpSTUN}}}
	if ring == nil || ring.op != 8 {
		return servers
	}
	relay := ring.body.fields(20)
	items, _ := relay[1].([]any)
	user, password := relay.text(3), relay.text(4)
	for _, item := range items {
		fields, _ := item.(rpFields)
		ipv4, _ := netip.AddrFromSlice(fields.binary(1))
		ipv6, _ := netip.AddrFromSlice(fields.binary(2))
		if turn := rpRelays(user, password, ipv4, ipv6, fields.number(3), fields.number(5), fields.number(7)); len(turn) > 0 {
			return append(servers, turn...)
		}
	}
	return servers
}

// EGK signs in as Messenger Lite iOS. Messagix uses the same Facebook
// web origin for that session and the browser client.
func rpTurnOriginAllowed(platform types.Platform, origin string) bool {
	return origin == rpMetaOrigin && (platform == types.Facebook || platform == types.MessengerLiteIOS)
}

// Called only during explicit dial/answer, if the selected invitation did
// not already supply a valid relay. Credentials never cross logins or calls.
func (c *Core) discoverRPServers(ctx context.Context) []webrtc.ICEServer {
	c.mu.Lock()
	cli, login := c.cli, c.connCtx
	c.mu.Unlock()
	if ctx.Err() != nil || login == nil || login.Err() != nil || cli == nil ||
		!rpTurnOriginAllowed(cli.GetPlatform(), cli.GetEndpoint("base_url")) || !cli.IsAuthenticatedAndLoaded() || !c.Online() {
		return nil
	}
	owner := c.Owner()
	sameLogin := func() bool {
		ck := cli.GetCookies()
		return ck != nil && !c.invalidated.Load() && c.client() == cli && c.Owner() == owner && id64(ck.GetUserID()) == owner
	}
	h := cli.GetHTTP()
	if !callNumericID(owner) || !sameLogin() || h == nil || h.HTTP == nil {
		return nil
	}
	form := h.NewHTTPQuery()
	if form.User != owner || form.FbDtsg == "" {
		return nil
	}
	values, err := query.Values(form)
	if err != nil {
		return nil
	}
	reqCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	defer cancel()
	stop := context.AfterFunc(login, cancel)
	defer stop()
	turn := rpRequestRelays(reqCtx, h.HTTP, h.BuildHeaders(true, false), values.Encode())
	if reqCtx.Err() != nil || login.Err() != nil || !sameLogin() {
		return nil
	}
	return turn
}

func rpRequestRelays(ctx context.Context, base *http.Client, headers http.Header, form string) []webrtc.ICEServer {
	if ctx.Err() != nil || base == nil || base.Transport == nil || headers.Get("Cookie") == "" || form == "" {
		return nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, rpTurnURL, strings.NewReader(form))
	if err != nil {
		return nil
	}
	req.Header = headers.Clone()
	req.Header.Set("Content-Type", string(types.FORM))
	req.Header.Set("Origin", rpMetaOrigin)
	req.Header.Set("Referer", rpMetaOrigin+"/")
	client := *base
	client.Jar = nil
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	res, err := client.Do(req)
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK || res.ContentLength > rpTurnMaxResponse {
		return nil
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, rpTurnMaxResponse+1))
	defer clear(body)
	if err != nil || len(body) > rpTurnMaxResponse || ctx.Err() != nil {
		return nil
	}
	var response struct {
		Payload struct {
			IP       string          `json:"ip"`
			IP6      string          `json:"ip_6"`
			UDP      json.RawMessage `json:"udp_port"`
			TCP      json.RawMessage `json:"tcp_port"`
			TLS      json.RawMessage `json:"tls_port"`
			Username string          `json:"username"`
			Password string          `json:"password"`
		} `json:"payload"`
	}
	if json.Unmarshal(bytes.TrimPrefix(body, httpclient.AntiJSPrefix), &response) != nil {
		return nil
	}
	p := response.Payload
	v4, _ := netip.ParseAddr(p.IP)
	v6, _ := netip.ParseAddr(p.IP6)
	// Each transport is optional. A missing or empty port for one of them
	// should not invalidate the other transports.
	port := func(raw json.RawMessage) int64 {
		var number json.Number
		if json.Unmarshal(raw, &number) != nil {
			return 0
		}
		n, _ := number.Int64()
		return n
	}
	return rpRelays(p.Username, p.Password, v4, v6, port(p.UDP), port(p.TCP), port(p.TLS))
}
