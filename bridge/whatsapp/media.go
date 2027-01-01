package main

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types/events"
)

// This is an allowlist of display fields. Never expose a transport message,
// MIME headers, thumbnail, URL, cryptographic keys or the sender's file path.
type mediaInfo struct {
	Kind    string `json:"kind"`
	Name    string `json:"name,omitempty"`
	Bytes   uint64 `json:"bytes,omitempty"`
	Seconds uint32 `json:"seconds,omitempty"`
}

func mediaDetails(kind string, size uint64, seconds uint32) *mediaInfo {
	m := &mediaInfo{Kind: kind}
	if size < 1<<53 {
		m.Bytes = size
	}
	if seconds <= transfer.MaxMediaSeconds {
		m.Seconds = seconds
	}
	return m
}

func (entry *item) contentSize() int {
	size := len(entry.Text) + len(entry.mentions)*mentionCost
	if entry.Media != nil {
		size += len(entry.Media.Name) + len(entry.Media.Kind)
	}
	if entry.download != nil {
		size += len(entry.download.path) + len(entry.download.mime) + 3*32
	}
	return size
}

func documentName(raw string) string {
	if len(raw) > 4096 || !utf8.ValidString(raw) || strings.Contains(raw, "://") {
		return ""
	}
	name := raw[strings.LastIndexAny(raw, "/\\")+1:]
	name = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp) {
			return -1
		}
		return r
	}, name))
	if len(name) > 240 || strings.Trim(name, ". ") == "" || strings.ContainsAny(name, ":?#=@%") || strings.HasPrefix(strings.ToLower(name), "www.") {
		return ""
	}
	return strings.Clone(name)
}

func protectedContent(m *waE2E.Message) bool {
	return m.GetViewOnceMessage() != nil || m.GetViewOnceMessageV2() != nil || m.GetViewOnceMessageV2Extension() != nil ||
		m.GetEphemeralMessage() != nil || m.GetExtendedTextMessage().GetViewOnce() || m.GetImageMessage().GetViewOnce() ||
		m.GetVideoMessage().GetViewOnce() || m.GetPtvMessage().GetViewOnce() || m.GetAudioMessage().GetViewOnce()
}

func protectedEvent(e *events.Message) bool {
	w := e.SourceWebMsg
	if e.IsViewOnce || e.IsViewOnceV2 || e.IsViewOnceV2Extension || e.IsEphemeral || w.GetEphemeralStartTimestamp() != 0 ||
		w.GetEphemeralDuration() != 0 || w.GetEphemeralExpirationTimestamp() != 0 || w.GetEphemeralOutOfSync() {
		return true
	}
	for _, outer := range []*waE2E.Message{e.RawMessage, w.GetMessage()} {
		if protectedContent(outer) || protectedContent(outer.GetDeviceSentMessage().GetMessage()) {
			return true
		}
	}
	return false
}
