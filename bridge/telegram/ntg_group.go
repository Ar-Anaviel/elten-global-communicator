//go:build ((windows || linux) && (amd64 || arm64)) || (darwin && arm64)

package main

import (
	"encoding/hex"
	"encoding/json"
	"strconv"
	"strings"
	"unsafe"
)

func (d *ntgDriver) PrepareGroup(peer int64, emit func(mediaEvent)) (string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed || d.handle != 0 || peer >= 0 || emit == nil {
		return "", errNTG
	}
	if !d.create(peer, emit) {
		return "", errNTG
	}
	var args ntgArgs
	defer args.release()
	var offer *byte
	if !ntgOK(d.call("create_call", d.handle, uintptr(peer), ntgPin(&args, &offer))) {
		d.closeLocked()
		return "", errNTG
	}
	d.created = true
	if offer != nil {
		defer d.call("string_free", uintptr(unsafe.Pointer(offer)))
	}
	payload := ntgString(offer, 64<<10)
	if payload == "" || !d.configure(ntgPlayback) || !d.configure(ntgCapture) {
		d.closeLocked()
		return "", errNTG
	}
	return payload, nil
}

func (d *ntgDriver) ConnectGroup(payload string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	stream := isBroadcast(payload)
	if d.closed || !d.created || d.peer >= 0 || !stream && !groupTransport(payload) {
		return errNTG
	}
	if stream {
		if !ntgOK(d.call("on_request_broadcast_part_callback", d.handle, ntgBroadcastCallback(), d.events.token)) {
			return errNTG
		}
		// The stream path is receive-only and needs no remote endpoints.
		payload = `{"stream":true}`
	}
	var args ntgArgs
	defer args.release()
	if !ntgOK(d.call("connect", d.handle, uintptr(d.peer), ntgPin(&args, args.text(payload)), 0)) {
		return errNTG
	}
	d.broadcast = stream
	return nil
}

// ntg_segment_part_request is a by-value C structure. NTgCalls emits a
// single audio part per segment. Additional parts are for video only.
type ntgSegmentRequest struct {
	Segment       int64
	Part, Limit   int32
	Timestamp     int64
	QualityUpdate uint8
	Channel       int32
	Quality       uint32
}

func ntgPart(handle, peer uintptr, req ntgSegmentRequest, token uintptr) uintptr {
	e := ntgListener(handle, peer, token)
	if e == nil || e.peer >= 0 {
		return 0
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if !e.closed {
		if req.Part != 0 || req.Channel != 0 || req.QualityUpdate != 0 || req.Quality != 0 || req.Limit != broadcastBytes {
			e.emit(mediaEvent{State: "failed"})
		} else {
			e.emit(mediaEvent{State: "broadcast_part", Part: &broadcastPart{segment: req.Segment, timestamp: req.Timestamp}})
		}
	}
	return 0
}

func (d *ntgDriver) BroadcastAudio(part broadcastPart, data []byte) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed || !d.created || !d.broadcast || d.peer >= 0 || len(data) > broadcastBytes {
		return errNTG
	}
	var args ntgArgs
	defer args.release()
	var status, addr uintptr // NTG_MEDIA_SEGMENT_PART_NOT_READY
	if len(data) > 0 {
		status, addr = 3, ntgPin(&args, &data[0]) // success
	}
	if !ntgOK(d.call("send_broadcast_part", d.handle, uintptr(d.peer), uintptr(part.segment), 0,
		status, 0, addr, uintptr(len(data)))) {
		return errNTG
	}
	return nil
}

// Require a DTLS fingerprint and public numeric endpoints from Telegram.
// RTMP and segmented broadcasts have no bidirectional voice transport.
func groupTransport(payload string) bool {
	if len(payload) == 0 || len(payload) > 256<<10 {
		return false
	}
	var answer struct {
		RTMP      json.RawMessage `json:"rtmp"`
		Stream    json.RawMessage `json:"stream"`
		Transport struct {
			Username     string                               `json:"ufrag"`
			Password     string                               `json:"pwd"`
			Candidates   []struct{ IP, Port string }          `json:"candidates"`
			Fingerprints []struct{ Hash, Fingerprint string } `json:"fingerprints"`
		} `json:"transport"`
	}
	if json.Unmarshal([]byte(payload), &answer) != nil || answer.RTMP != nil || answer.Stream != nil {
		return false
	}
	t := answer.Transport
	if t.Username == "" || t.Password == "" || len(t.Candidates) == 0 || len(t.Candidates) > 128 || len(t.Fingerprints) == 0 {
		return false
	}
	f := t.Fingerprints[0]
	if f.Hash != "sha-256" || len(f.Fingerprint) != 95 {
		return false
	}
	for i := 2; i < len(f.Fingerprint); i += 3 {
		if f.Fingerprint[i] != ':' {
			return false
		}
	}
	digest, err := hex.DecodeString(strings.ReplaceAll(f.Fingerprint, ":", ""))
	if err != nil || len(digest) != 32 {
		return false
	}
	for _, candidate := range t.Candidates {
		port, err := strconv.ParseUint(candidate.Port, 10, 16)
		if err != nil || port == 0 || ntgPublicIP(candidate.IP, !strings.Contains(candidate.IP, ":")) == "" {
			return false
		}
	}
	return true
}
