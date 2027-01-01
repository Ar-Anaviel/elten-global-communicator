// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"slices"
	"strconv"
	"strings"

	"github.com/pion/sdp/v3"
	"github.com/pion/webrtc/v4"
)

const rpMaxAudio = 8

type rpRTCPeer interface {
	SignalingState() webrtc.SignalingState
	SetRemoteDescription(webrtc.SessionDescription) error
	CreateAnswer(*webrtc.AnswerOptions) (webrtc.SessionDescription, error)
	SetLocalDescription(webrtc.SessionDescription) error
	AddICECandidate(webrtc.ICECandidateInit) error
}

// All calls run on the signalling goroutine. Pion validates the SFU certificate;
// the end-to-end media layer separately authenticates the other participant.
type rpNegotiation struct {
	base       []byte
	mids       []string
	ufrag      string
	pending    []webrtc.ICECandidateInit
	candidates int
	version    int64
	versioned  bool
}

func (n *rpNegotiation) close() {
	clear(n.base)
	clear(n.pending)
	*n = rpNegotiation{}
}

func (n *rpNegotiation) apply(pc *webrtc.PeerConnection, s *rpSignal) error {
	if pc == nil || s == nil {
		return errRPFrame
	}
	return n.handle(pc, s)
}

func (n *rpNegotiation) handle(pc rpRTCPeer, s *rpSignal) error {
	b := s.body
	var answer, offer []byte
	switch s.op {
	case 2:
		if len(n.base) > 0 || (b[13] != nil && b.number(13) != 1) || !rpSDPFields(b, 1, 11) {
			return errRPFrame
		}
		answer, offer = b.fields(1).binary(1), b.fields(11).binary(1)
	case 3:
		if b[15] != nil && b.number(15) != 1 || !rpSDPFields(b, 4, 6, 9, 14) {
			return errRPFrame
		}
		vers := b.number(2)
		if vers < 0 {
			return errRPFrame
		}
		if n.versioned && vers <= n.version {
			return nil
		}
		if n.versioned && b[16] != nil && b[1] != nil && b.number(1) != n.version {
			return errRPFrame
		}
		answer, offer = b.fields(6).binary(1), b.fields(4).binary(1)
		if extra := b.fields(14).binary(1); len(extra) > 0 {
			if len(offer) > 0 {
				return errRPFrame
			}
			offer = extra
		}
		if provisional := b.fields(9).binary(1); len(provisional) > 0 && len(answer) == 0 && len(offer) == 0 {
			if err := n.accept(pc, provisional, webrtc.SDPTypePranswer); err != nil {
				return err
			}
		}
	case 6:
		return n.addICE(pc, b)
	default:
		return nil
	}

	if len(answer) > 0 {
		if err := n.accept(pc, answer, webrtc.SDPTypeAnswer); err != nil {
			return err
		}
	}
	if len(offer) > 0 {
		// A deferred join may supply its first description in the offer slot.
		kind := webrtc.SDPTypeOffer
		if pc.SignalingState() == webrtc.SignalingStateHaveLocalOffer {
			kind = webrtc.SDPTypeAnswer
		}
		if err := n.accept(pc, offer, kind); err != nil {
			return err
		}
	}
	if s.op == 3 {
		if b[16] != nil && len(offer) == 0 {
			updates, ok := b.fields(16)[1].(rpMap)
			if !ok {
				return errRPFrame
			}
			if len(updates) > 0 {
				delta, err := n.merge(updates)
				if err != nil {
					return err
				}
				defer clear(delta)
				if err = n.accept(pc, delta, webrtc.SDPTypeOffer); err != nil {
					return err
				}
			}
		}
		n.version, n.versioned = b.number(2), true
	}
	return nil
}

func rpSDPFields(b rpFields, ids ...int16) bool {
	for _, id := range ids {
		if b[id] == nil {
			continue
		}
		f, ok := b[id].(rpFields)
		if !ok {
			return false
		}
		if _, ok = f[1].([]byte); f[1] != nil && !ok {
			return false
		}
	}
	return true
}

func (n *rpNegotiation) accept(pc rpRTCPeer, raw []byte, kind webrtc.SDPType) error {
	state := pc.SignalingState()
	if (kind == webrtc.SDPTypeOffer && state != webrtc.SignalingStateStable) ||
		(kind == webrtc.SDPTypeAnswer && state != webrtc.SignalingStateHaveLocalOffer && state != webrtc.SignalingStateHaveRemotePranswer) ||
		(kind == webrtc.SDPTypePranswer && state != webrtc.SignalingStateHaveLocalOffer) {
		return errRPFrame
	}
	remote, mids, ufrag, err := n.description(raw, kind == webrtc.SDPTypeOffer)
	if err != nil {
		return errRPFrame
	}
	defer func() { clear(remote) }()
	if !slices.Equal(remote, n.base) || state == webrtc.SignalingStateHaveRemotePranswer {
		if pc.SetRemoteDescription(webrtc.SessionDescription{Type: kind, SDP: string(remote)}) != nil {
			return errRPFrame
		}
		if kind == webrtc.SDPTypeOffer {
			local, err := pc.CreateAnswer(nil)
			if err != nil || pc.SetLocalDescription(local) != nil {
				return errRPFrame
			}
		}
	}
	clear(n.base)
	n.base, n.mids, n.ufrag = remote, mids, ufrag
	remote = nil
	return n.flushICE(pc)
}

// Only replace a complete m-section with the same MID. A new MID is added to
// the BUNDLE after the old media lines, preserving their ICE line numbers.
func (n *rpNegotiation) merge(updates rpMap) ([]byte, error) {
	var d sdp.SessionDescription
	if len(n.base) == 0 || len(updates) > rpMaxAudio || d.Unmarshal(n.base) != nil {
		return nil, errRPFrame
	}
	mids := slices.Clone(n.mids)
	var added []int
	replacements := make(map[string]*sdp.MediaDescription)
	for id, v := range updates {
		index, err := strconv.ParseInt(id, 10, 32)
		fields, ok := v.(rpFields)
		body := fields.binary(1)
		if !ok || err != nil || index < 0 || strconv.FormatInt(index, 10) != id || len(body) > 32768 || !bytes.HasPrefix(body, []byte("m=audio ")) {
			return nil, errRPFrame
		}
		prefix := []byte("v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=-\r\nt=0 0\r\n")
		raw := append(prefix, body...)
		var section sdp.SessionDescription
		err = section.Unmarshal(raw)
		clear(raw)
		if err != nil || len(section.MediaDescriptions) != 1 {
			return nil, errRPFrame
		}
		media := section.MediaDescriptions[0]
		mid, _ := media.Attribute("mid")
		if mid != id {
			return nil, errRPFrame
		}
		if i := slices.Index(mids, id); i >= 0 {
			d.MediaDescriptions[i] = media
		} else {
			added = append(added, int(index))
			replacements[id] = media
		}
	}
	if len(added) > 0 {
		slices.Sort(added)
		for _, i := range added {
			id := strconv.Itoa(i)
			mids = append(mids, id)
			d.MediaDescriptions = append(d.MediaDescriptions, replacements[id])
		}
		d.Attributes = slices.DeleteFunc(d.Attributes, func(a sdp.Attribute) bool { return a.Key == "group" })
		d.Attributes = append(d.Attributes, sdp.Attribute{Key: "group", Value: "BUNDLE " + strings.Join(mids, " ")})
	}
	return d.Marshal()
}
