// Package messagetext bounds messages, captions and their JSON representation
// on the two Meta bridges. Attachment data has a separate budget.
package messagetext

import (
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

const (
	WhatsApp        = 65_536
	Messenger       = 20_000
	WhatsAppCaption = 1_024
)

// Fits counts UTF-16 code units, not UTF-8 bytes. Empty text is valid on a
// forwarded attachment. The caller checks whether text is required.
func Fits(text string, limit int) bool {
	if len(text) > 3*limit || !utf8.ValidString(text) || strings.ContainsRune(text, 0) {
		return false
	}
	for _, r := range text {
		limit -= utf16.RuneLen(r)
		if limit < 0 {
			return false
		}
	}
	return true
}

func FrameLimit(op string, limit int) int {
	const envelope = 64 << 10
	switch op {
	case "send", "edit", "start_chat", "forward":
		// JSON can escape each UTF-16 unit as six ASCII bytes.
		return envelope + limit*6
	}
	return envelope
}

// An omitted caption uses the original, smaller control frame. Callers add
// the separate base64 budget only for documents with inline data.
func AttachmentFrameLimit(op string, hasText bool, limit int) int {
	if hasText && (op == "document" || op == "album") {
		return FrameLimit("send", limit)
	}
	return FrameLimit(op, limit)
}

func ValidCaption(text string, limit int) bool {
	return text == "" || Fits(text, limit) && strings.TrimSpace(text) != ""
}
