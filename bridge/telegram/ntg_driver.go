//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"encoding/json"
	"errors"
	"net/netip"
	"runtime"
	"slices"
	"strings"
	"sync"
	"unsafe"
)

var errNTG = errors.New("Telegram call unavailable")

type ntgDriver struct {
	broadcast              bool
	mu                     sync.Mutex
	call                   ntgCall
	handle                 uintptr
	peer                   int64
	events                 *ntgEvents
	created, closed, muted bool
}

func (d *ntgDriver) Protocol() (mediaProtocol, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return mediaProtocol{}, errNTG
	}
	return d.protocol()
}

func (d *ntgDriver) protocol() (mediaProtocol, error) {
	var args ntgArgs
	defer args.release()
	var proto ntgProtocol
	out := ntgPin(&args, &proto)
	if !ntgOK(d.call("get_protocol", out)) {
		return mediaProtocol{}, errNTG
	}
	defer d.call("protocol_free", out)
	if !proto.reflector || proto.min < 1 || proto.max < proto.min ||
		proto.versions == nil || proto.count == 0 || proto.count > 32 {
		return mediaProtocol{}, errNTG
	}
	// Never advertise direct UDP to the remote participant.
	result := mediaProtocol{MinLayer: int(proto.min), MaxLayer: int(proto.max), Reflector: true}
	for _, entry := range unsafe.Slice(proto.versions, proto.count) {
		v := ntgString(entry, 64)
		if v == "" {
			return mediaProtocol{}, errNTG
		}
		result.Versions = append(result.Versions, v)
	}
	return result, nil
}

func ntgPublicIP(ip string, ipv4 bool) string {
	addr, err := netip.ParseAddr(ip)
	if err != nil || addr.Is4() != ipv4 || addr.Is4In6() || addr.Zone() != "" ||
		!addr.IsGlobalUnicast() || addr.IsPrivate() {
		return ""
	}
	return addr.String()
}

// Only Telegram reflectors and authenticated TURN endpoints from TDLib.
// In particular, do not fall back to STUN or direct connections on failure.
func (a *ntgArgs) relays(servers []mediaServer) []ntgServer {
	var result []ntgServer
	for _, s := range servers {
		v4, v6 := ntgPublicIP(s.IPv4, true), ntgPublicIP(s.IPv6, false)
		if v4 == "" && v6 == "" || s.Port < 1 || s.Port > 65535 {
			continue
		}
		r := ntgServer{id: uint64(s.ID), port: uint16(s.Port)}
		switch {
		case len(s.PeerTag) == 16:
			r.tag, r.tagLen, r.tcp = &s.PeerTag[0], uintptr(len(s.PeerTag)), s.TCP
			a.pins.Pin(r.tag)
		case len(s.PeerTag) == 0 && s.TURN && len(s.Username) > 0 && len(s.Username) <= 1024 &&
			len(s.Password) > 0 && len(s.Password) <= 1024 &&
			!strings.ContainsRune(s.Username, 0) && !strings.ContainsRune(s.Password, 0):
			r.turn, r.user, r.password = true, a.text(s.Username), a.text(s.Password)
		default:
			continue
		}
		r.ipv4, r.ipv6 = a.text(v4), a.text(v6)
		result = append(result, r)
	}
	return result
}

func (d *ntgDriver) create(peer int64, emit func(mediaEvent)) bool {
	d.handle = d.call("instance_create")
	if d.handle == 0 {
		return false
	}
	d.peer = peer
	d.events = newNTGEvents(d.handle, peer, emit)
	if !d.events.register(d.call) {
		d.closeLocked()
		return false
	}
	return true
}

func (d *ntgDriver) Start(c mediaConfig, emit func(mediaEvent)) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed || d.handle != 0 || c.Peer <= 0 || emit == nil || len(c.Key) != 256 ||
		len(c.Servers) > 128 || len(c.Versions) > 64 ||
		len(c.Custom) > 64<<10 || c.Custom != "" && !json.Valid([]byte(c.Custom)) {
		return errNTG
	}
	var args ntgArgs
	defer args.release()
	relays := args.relays(c.Servers)
	if len(relays) == 0 {
		return errNTG
	}
	proto, err := d.protocol()
	if err != nil {
		return err
	}
	var versions []*byte
	for _, v := range proto.Versions {
		if slices.Contains(c.Versions, v) {
			versions = append(versions, args.text(v))
		}
	}
	if len(versions) == 0 {
		return errNTG
	}
	var custom uintptr
	if c.Custom != "" {
		custom = ntgPin(&args, args.text(c.Custom))
	}
	if !d.create(c.Peer, emit) {
		return errNTG
	}
	started := false
	defer func() {
		if !started {
			d.closeLocked()
		}
	}()
	if !ntgOK(d.call("create_p2p_call", d.handle, uintptr(d.peer))) {
		return errNTG
	}
	d.created = true
	var outgoing uintptr
	if c.Outgoing {
		outgoing = 1
	}
	if !ntgOK(d.call("skip_exchange", d.handle, uintptr(d.peer),
		ntgPin(&args, &c.Key[0]), uintptr(len(c.Key)), outgoing)) {
		return errNTG
	}
	if !d.configure(ntgPlayback) || !d.configure(ntgCapture) {
		return errNTG
	}
	// P2P stays disabled even if the other endpoint allows it.
	if !ntgOK(d.call("connect_p2p", d.handle, uintptr(d.peer), ntgPin(&args, &relays[0]),
		uintptr(len(relays)), ntgPin(&args, &versions[0]), uintptr(len(versions)), 0, custom)) {
		return errNTG
	}
	started = true
	return nil
}

func (d *ntgDriver) configure(mode uintptr) bool {
	var args ntgArgs
	defer args.release()
	// Both streams use the microphone slot. Elten owns both audio devices.
	audio := &ntgAudio{source: ntgExternal, rate: 48000, channels: 1, keepOpen: true, input: args.text("")}
	args.pins.Pin(audio)
	// System V passes a 32-byte value on the stack. Fill the three
	// remaining integer registers before the four contiguous stack words.
	if runtime.GOOS == "linux" && runtime.GOARCH == "amd64" {
		return ntgOK(d.call("set_stream_sources", d.handle, uintptr(d.peer), mode,
			0, 0, 0, ntgPin(&args, audio), 0, 0, 0))
	}
	// Microsoft x64 and AAPCS64 both use an indirect copy.
	var tmp [48]byte
	addr := ntgPin(&args, &tmp[0])
	offset := -addr & 15
	*(*ntgMedia)(unsafe.Pointer(&tmp[offset])) = ntgMedia{mic: audio}
	return ntgOK(d.call("set_stream_sources", d.handle, uintptr(d.peer), mode, addr+offset))
}

func (d *ntgDriver) Signal(data []byte) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.created || len(data) == 0 || len(data) > ntgMaxSignal {
		return errNTG
	}
	var args ntgArgs
	defer args.release()
	if !ntgOK(d.call("send_signaling_data", d.handle, uintptr(d.peer), ntgPin(&args, &data[0]), uintptr(len(data)))) {
		return errNTG
	}
	return nil
}

func (d *ntgDriver) Mute(muted bool) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.created {
		return errNTG
	}
	if d.muted == muted {
		return nil
	}
	var args ntgArgs
	defer args.release()
	command := "mute"
	if !muted {
		command = "unmute"
	}
	var changed bool
	if !ntgOK(d.call(command, d.handle, uintptr(d.peer), ntgPin(&args, &changed))) || !changed {
		return errNTG
	}
	d.muted = muted
	return nil
}

func (d *ntgDriver) Close() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.closeLocked()
}

func (d *ntgDriver) closeLocked() {
	d.closed = true
	if d.events != nil {
		d.events.detach()
		d.events = nil
	}
	if d.created {
		d.call("stop", d.handle, uintptr(d.peer))
		d.created = false
	}
	if d.handle != 0 {
		d.call("instance_destroy", d.handle)
		d.handle = 0
	}
}
