// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/pion/sdp/v3"
)

var (
	rpCertPattern = regexp.MustCompile("(?i)^sha-256 ([0-9a-f]{2}:){31}[0-9a-f]{2}$")
	rpMIDPattern  = regexp.MustCompile("^[A-Za-z0-9_.-]{1,32}$")
	rpICEChars    = regexp.MustCompile("^[a-zA-Z0-9+/]{4,256}$")
)

func rpConnection(c *sdp.ConnectionInformation) bool {
	if c == nil {
		return true
	}
	return c.NetworkType == "IN" && (c.AddressType == "IP4" || c.AddressType == "IP6") &&
		c.Address != nil && c.Address.Range == nil && c.Address.TTL == nil && rpSDPAddr(c.Address.Address, true)
}

func rpAudioSection(m *sdp.MediaDescription) bool {
	name := m.MediaName
	if name.Media != "audio" || strings.Join(name.Protos, "/") != "UDP/TLS/RTP/SAVPF" || name.Port.Range != nil ||
		name.Port.Value < 0 || name.Port.Value > 65535 || m.EncryptionKey != nil || !rpConnection(m.ConnectionInformation) {
		return false
	}
	if name.Port.Value == 0 {
		return true
	}
	if _, ok := m.Attribute("rtcp-mux"); !ok {
		return false
	}
	for _, a := range m.Attributes {
		if a.Key != "rtpmap" {
			continue
		}
		pt, codec, ok := strings.Cut(a.Value, " ")
		if ok && slices.Contains(name.Formats, pt) && strings.EqualFold(codec, "opus/48000/2") {
			return true
		}
	}
	return false
}

type rpTransport struct {
	fingerprint, ufrag, password, role string
	candidateUfrag                     string
	candidates                         int
}

func (t *rpTransport) read(attrs []sdp.Attribute) bool {
	seen := map[string]bool{}
	for _, a := range attrs {
		switch a.Key {
		case "fingerprint", "ice-ufrag", "ice-pwd", "setup", "mid", "group":
			if seen[a.Key] {
				return false
			}
			seen[a.Key] = true
		}
		switch a.Key {
		case "fingerprint":
			fp := strings.ToLower(a.Value)
			if !rpCertPattern.MatchString(fp) || (t.fingerprint != "" && fp != t.fingerprint) {
				return false
			}
			t.fingerprint = fp
		case "ice-ufrag":
			if !rpICEChars.MatchString(a.Value) || (t.ufrag != "" && a.Value != t.ufrag) {
				return false
			}
			t.ufrag = a.Value
		case "ice-pwd":
			if len(a.Value) < 22 || !rpICEChars.MatchString(a.Value) || (t.password != "" && a.Value != t.password) {
				return false
			}
			t.password = a.Value
		case "setup":
			if a.Value != "active" && a.Value != "passive" && a.Value != "actpass" || t.role != "" && a.Value != t.role {
				return false
			}
			t.role = a.Value
		case "candidate":
			c, err := rpCandidate(a.Value)
			t.candidates++
			if err != nil || c.Candidate == "" || t.candidates > 64 {
				return false
			}
			if uf := c.UsernameFragment; uf != nil {
				if t.candidateUfrag != "" && *uf != t.candidateUfrag {
					return false
				}
				t.candidateUfrag = *uf
			}
		case "rtcp":
			parts := strings.Fields(a.Value)
			if len(parts) != 1 && (len(parts) != 4 || parts[1] != "IN" || !rpSDPAddr(parts[3], true)) {
				return false
			}
			port, err := strconv.ParseUint(parts[0], 10, 16)
			if err != nil || port == 0 {
				return false
			}
		case "crypto", "ice-mismatch", "remote-candidates", "sctp-port":
			return false
		}
	}
	return t.candidateUfrag == "" || t.ufrag == "" || t.candidateUfrag == t.ufrag
}

func (t *rpTransport) valid(d *sdp.SessionDescription, offer bool) bool {
	if d.Version != 0 || len(d.MediaDescriptions) == 0 || len(d.MediaDescriptions) > rpMaxAudio ||
		d.EncryptionKey != nil || !rpConnection(d.ConnectionInformation) || !t.read(d.Attributes) {
		return false
	}
	for i, m := range d.MediaDescriptions {
		if !rpAudioSection(m) || !t.read(m.Attributes) {
			return false
		}
		if i == 0 && (m.MediaName.Port.Value == 0 || t.fingerprint == "" || t.ufrag == "" || t.password == "" ||
			t.role == "" || !offer && t.role == "actpass") {
			return false
		}
	}
	return true
}

func (n *rpNegotiation) description(raw []byte, offer bool) ([]byte, []string, string, error) {
	var d sdp.SessionDescription
	var t rpTransport
	if len(raw) > 65536 || !bytes.HasPrefix(raw, []byte("v=0")) || bytes.IndexByte(raw, 0) >= 0 ||
		d.Unmarshal(raw) != nil || !t.valid(&d, offer) {
		return nil, nil, "", errRPFrame
	}
	mids := make([]string, 0, len(d.MediaDescriptions))
	for _, m := range d.MediaDescriptions {
		id, _ := m.Attribute("mid")
		if !rpMIDPattern.MatchString(id) || slices.Contains(mids, id) {
			return nil, nil, "", errRPFrame
		}
		mids = append(mids, id)
	}
	if bundle, ok := d.Attribute("group"); (ok || len(mids) > 1) && bundle != "BUNDLE "+strings.Join(mids, " ") {
		return nil, nil, "", errRPFrame
	}
	if len(n.base) > 0 {
		var old sdp.SessionDescription
		var bound rpTransport
		if old.Unmarshal(n.base) != nil || !bound.valid(&old, true) || t.fingerprint != bound.fingerprint ||
			len(mids) < len(n.mids) || !slices.Equal(mids[:len(n.mids)], n.mids) ||
			(t.role != "actpass" && t.role != bound.role) {
			return nil, nil, "", errRPFrame
		}
		if t.ufrag != bound.ufrag || t.password != bound.password || t.role == "actpass" {
			// A bundled SFU re-offer can carry placeholder ICE credentials. It adds
			// remote audio tracks on the existing transport, never an ICE restart.
			if !offer || t.candidates != 0 && (t.ufrag != bound.ufrag || t.password != bound.password) {
				return nil, nil, "", errRPFrame
			}
			pin := func(attrs []sdp.Attribute) {
				for i, a := range attrs {
					switch a.Key {
					case "ice-ufrag":
						attrs[i].Value = bound.ufrag
					case "ice-pwd":
						attrs[i].Value = bound.password
					case "setup":
						attrs[i].Value = bound.role
					}
				}
			}
			pin(d.Attributes)
			for _, m := range d.MediaDescriptions {
				pin(m.Attributes)
			}
			t.ufrag = bound.ufrag
		}
	}
	clean, err := d.Marshal()
	if err != nil || len(clean) > 65536 {
		clear(clean)
		return nil, nil, "", errRPFrame
	}
	return clean, mids, t.ufrag, nil
}
