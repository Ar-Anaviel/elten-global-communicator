// EGK adaptation of LibHermes, 2026-12-17. GNU AGPL v3.
package libhermes

import (
	"net/url"
	"strings"
	"unicode"
)

func cardURL(raw string) string {
	for depth := 0; depth < 2; depth++ {
		if raw == "" || len(raw) > 16384 || strings.ContainsAny(raw, "\\<>\"") ||
			strings.IndexFunc(raw, func(r rune) bool {
				return unicode.IsSpace(r) || unicode.IsControl(r) || unicode.Is(unicode.Cf, r)
			}) >= 0 {
			return ""
		}
		u, err := url.Parse(raw)
		if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.User != nil || u.Hostname() == "" {
			return ""
		}
		host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
		if host == "" || strings.HasPrefix(host, ".") || strings.Contains(host, "..") || metaMediaHost(host) {
			return ""
		}
		// Messenger supplies a Meta link shim around some external targets.
		facebook := host == "facebook.com" || strings.HasSuffix(host, ".facebook.com")
		if (facebook || host == "messenger.com" || strings.HasSuffix(host, ".messenger.com")) && u.Path == "/l.php" ||
			host == "l.instagram.com" && (u.Path == "/" || u.Path == "") {
			raw = u.Query().Get("u")
			continue
		}
		// Earlier versions stored a synthetic conversation link for native actions.
		if facebook && (strings.HasPrefix(u.Path, "/messages/t/") || strings.HasPrefix(u.Path, "/messaging/lightspeed/media_fallback/")) {
			return ""
		}
		if strings.Contains(u.RawQuery, "fbclid") {
			// Leave the order and encoding of other parameters intact.
			parts := strings.Split(u.RawQuery, "&")
			keep := parts[:0]
			for _, part := range parts {
				key, _, _ := strings.Cut(part, "=")
				if key != "fbclid" {
					keep = append(keep, part)
				}
			}
			if len(keep) != len(parts) {
				u.RawQuery = strings.Join(keep, "&")
				return u.String()
			}
		}
		return u.Scheme + raw[strings.IndexByte(raw, ':'):]
	}
	return ""
}

func firstCardURL(candidates ...string) string {
	for _, raw := range candidates {
		if target := cardURL(raw); target != "" {
			return target
		}
	}
	return ""
}

func containsCardURL(text, link, original string) bool {
	for _, field := range strings.Fields(text) {
		field = strings.TrimLeft(field, "([{<\"„‘")
		for _, candidate := range []string{link, original} {
			if suffix, found := strings.CutPrefix(field, candidate); found && strings.Trim(suffix, ")]}>\"”’.,!?:;") == "" {
				return true
			}
		}
	}
	return false
}

func (m apiMessage) displayContent() (text string, attachment bool) {
	if m.IsUnsent {
		return "", false
	}
	text = m.Text
	for _, a := range m.Attachments {
		if a.Kind != kindLink || m.IsSystem {
			attachment = true
			continue
		}
		// A text-only edit leaves the previous card in the local store.
		if m.IsEdited {
			continue
		}
		link := cardURL(a.URL)
		if link == "" || a.URL == a.PreviewURL || link == a.PreviewURL {
			attachment = true
			continue
		}
		if containsCardURL(text, link, a.URL) {
			continue
		}
		if text != "" && !strings.HasSuffix(text, "\n") {
			text += "\n"
		}
		text += link
	}
	return text, attachment
}

func (m *messageRow) previewText() string {
	if len(m.Attachments) == 0 {
		return truncateRunes(m.Text, 240)
	}
	item := m.toAPI("", nil)
	classifyLocationAttachments(item.Attachments)
	text, _ := item.displayContent()
	return truncateRunes(text, 240)
}
