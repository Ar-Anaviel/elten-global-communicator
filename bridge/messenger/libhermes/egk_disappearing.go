// EGK adaptation of LibHermes, GNU AGPL v3.
package libhermes

import "go.mau.fi/mautrix-meta/pkg/messagix/table"

const disappearingLabel = "Disappearing media, open it in the Messenger app"

func disappearingType(kind table.AttachmentType) bool {
	return kind == table.AttachmentTypeEphemeralImage || kind == table.AttachmentTypeEphemeralVideo
}

// LightSpeed can describe the same file as a blob and an attachment. Collect
// restrictions before deduplication so an ordinary-looking copy cannot win.
// ViewOnce is also the zero value on ordinary rows with no view-mode column.
func redactDisappearing(m *table.WrappedMessage, old *messageRow) (*table.WrappedMessage, bool) {
	whole := m.EphemeralDurationInSec > 0 || m.EphemeralExpirationTs > 0 || m.IsUnsent
	replay := old != nil && old.IsSystem && old.Text == disappearingLabel
	blocked := make(map[string]bool)
	block := func(id, url, preview string) {
		if id == "" {
			whole = true
		}
		blocked[id], blocked[url], blocked[preview] = true, true, true
	}
	for _, a := range m.BlobAttachments {
		if disappearingType(a.AttachmentType) {
			block(a.AttachmentFbid, a.PlayableUrl, a.PreviewUrl)
		}
	}
	for _, a := range m.Attachments {
		if disappearingType(a.AttachmentType) || a.EphemeralMediaState != table.EphemeralMediaStatePermanent ||
			a.EphemeralMediaViewMode == table.EphemeralMediaReplayable {
			block(a.AttachmentFbid, a.PlayableUrl, a.PreviewUrl)
		}
	}
	for _, a := range m.XMAAttachments {
		if disappearingType(a.AttachmentType) {
			block(a.AttachmentFbid, a.PlayableUrl, a.PreviewUrl)
		}
	}
	if !whole && !replay && len(blocked) == 0 {
		return m, false
	}

	// No caption, card, quote, URL or media key from the restricted part.
	// Native LightSpeed forwarding operates on the whole message, so even
	// a mixed album must not receive a forwarding token.
	safe := &table.WrappedMessage{LSInsertMessage: &table.LSInsertMessage{
		MessageId: m.MessageId, ThreadKey: m.ThreadKey, SenderId: m.SenderId,
		TimestampMs: m.TimestampMs, IsUnsent: m.IsUnsent, IsAdminMessage: true,
		Text: disappearingLabel,
	}}
	if whole {
		if m.IsUnsent {
			safe.Text = ""
		}
		return safe, true
	}
	delete(blocked, "")
	// Later history pages can omit restrictions. Only restore previously
	// accepted siblings of the same message when a redacted row exists.
	allowed := func(id, url, preview string) bool {
		return id != "" && !blocked[id] && !blocked[url] && !blocked[preview] &&
			(!replay || old.attachment(id) != nil)
	}
	for _, a := range m.BlobAttachments {
		if allowed(a.AttachmentFbid, a.PlayableUrl, a.PreviewUrl) {
			safe.BlobAttachments = append(safe.BlobAttachments, a)
		}
	}
	for _, a := range m.Attachments {
		if allowed(a.AttachmentFbid, a.PlayableUrl, a.PreviewUrl) {
			safe.Attachments = append(safe.Attachments, a)
		}
	}
	return safe, true
}
