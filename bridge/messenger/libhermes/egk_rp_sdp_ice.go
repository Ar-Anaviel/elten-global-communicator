// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/pion/ice/v4"
	"github.com/pion/webrtc/v4"
)

// IsGlobalUnicast also accepts private, documentation and reserved ranges.
// Only a public SFU is expected. Never ask a resolver about a remote name.
var rpSpecialUse = [...]netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"), netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"), netip.MustParsePrefix("2001::/23"),
	netip.MustParsePrefix("2001:db8::/32"), netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("3fff::/20"),
}

func rpPublicIP(ip net.IP) bool {
	addr, ok := netip.AddrFromSlice(ip)
	return ok && rpPublicAddr(addr.Unmap())
}

func rpPublicAddr(addr netip.Addr) bool {
	if !addr.IsGlobalUnicast() || addr.IsPrivate() || addr.Zone() != "" ||
		(addr.Is6() && addr.As16()[0]>>5 != 1) {
		return false
	}
	for _, prefix := range rpSpecialUse {
		if prefix.Contains(addr) {
			return false
		}
	}
	return true
}

func rpSDPAddr(value string, placeholder bool) bool {
	addr, err := netip.ParseAddr(value)
	return err == nil && addr.Zone() == "" && (placeholder && addr.IsUnspecified() || rpPublicAddr(addr.Unmap()))
}

func rpCandidate(value string) (webrtc.ICECandidateInit, error) {
	var out webrtc.ICECandidateInit
	value = strings.TrimSuffix(strings.TrimPrefix(value, "a="), "\r\n")
	if value == "" || value == "end-of-candidates" {
		return out, nil
	}
	if len(value) > 1024 || strings.ContainsAny(value, "\x00\r\n\t%") {
		return out, errRPFrame
	}
	fields := strings.Fields(value)
	if len(fields) < 8 || !rpSDPAddr(fields[4], false) {
		return out, errRPFrame
	}
	// Pion emits both RTP (1) and RTCP (2) even for a multiplexed call.
	c, err := ice.UnmarshalCandidate(value)
	if err != nil || c.Port() < 1 || c.Port() > 65535 ||
		c.Component() < 1 || c.Component() > 2 ||
		!rpSDPAddr(c.Address(), false) {
		return out, errRPFrame
	}
	if r := c.RelatedAddress(); r != nil && !rpSDPAddr(r.Address, r.Port == 0) {
		return out, errRPFrame
	}
	out.Candidate = "candidate:" + strings.TrimPrefix(value, "candidate:")
	for _, uf := range c.Extensions() {
		if uf.Key != "ufrag" {
			continue
		}
		if out.UsernameFragment != nil || !rpICEChars.MatchString(uf.Value) {
			return out, errRPFrame
		}
		out.UsernameFragment = &uf.Value
	}
	return out, nil
}

func (n *rpNegotiation) addICE(pc rpRTCPeer, body rpFields) error {
	list, ok := body[1].([]any)
	if !ok || len(list) > 64 || len(list)+n.candidates > 128 {
		return errRPFrame
	}
	pending := make([]webrtc.ICECandidateInit, 0, len(list))
	for _, v := range list {
		f, ok := v.(rpFields)
		if !ok {
			return errRPFrame
		}
		if _, ok := f[1].([]byte); f[1] != nil && !ok {
			return errRPFrame
		}
		candidate, err := rpCandidate(f.text(1))
		if err != nil {
			return errRPFrame
		}
		if f[2] != nil {
			index := f.number(2)
			if raw, ok := f[2].([]byte); ok {
				index, err = strconv.ParseInt(string(raw), 10, 16)
			}
			if err != nil || index < 0 || index >= rpMaxAudio {
				return errRPFrame
			}
			i := uint16(index)
			candidate.SDPMLineIndex = &i
		}
		if f[3] != nil {
			mid, ok := f[3].([]byte)
			if !ok || len(mid) > 32 {
				return errRPFrame
			}
			if len(mid) > 0 {
				m := string(mid)
				candidate.SDPMid = &m
			}
		}
		pending = append(pending, candidate)
	}
	n.candidates += len(pending)
	n.pending = append(n.pending, pending...)
	return n.flushICE(pc)
}

func (n *rpNegotiation) flushICE(pc rpRTCPeer) error {
	if len(n.mids) == 0 {
		return nil
	}
	for _, candidate := range n.pending {
		if candidate.UsernameFragment != nil && *candidate.UsernameFragment != n.ufrag {
			return errRPFrame
		}
		i := candidate.SDPMLineIndex
		if i != nil && int(*i) >= len(n.mids) {
			return errRPFrame
		}
		if mid := candidate.SDPMid; mid != nil {
			if i != nil && n.mids[*i] != *mid {
				return errRPFrame
			}
			if i == nil && !slices.Contains(n.mids, *mid) {
				return errRPFrame
			}
		}
	}
	for _, candidate := range n.pending {
		if pc.AddICECandidate(candidate) != nil {
			return errRPFrame
		}
	}
	clear(n.pending)
	n.pending = nil
	return nil
}
