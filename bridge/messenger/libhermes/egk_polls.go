// SPDX-License-Identifier: AGPL-3.0-only
package libhermes

import (
	"context"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// Reject inputs that createPoll would silently shorten or merge. EGK uses
// the same 100-character answer limit across its supported services.
func ValidPoll(question string, options []string) bool {
	valid := func(text string, limit int) bool {
		if !utf8.ValidString(text) || utf8.RuneCountInString(text) > limit {
			return false
		}
		visible := false
		for _, r := range text {
			if unicode.IsControl(r) || r == utf8.RuneError || r == '\u2028' || r == '\u2029' {
				return false
			}
			visible = visible || unicode.IsGraphic(r) && !unicode.IsSpace(r)
		}
		return visible
	}
	if !valid(question, pollMaxQuestionLength) || len(options) < pollMinOptions || len(options) > pollMaxOptions {
		return false
	}
	for i, option := range options {
		if !valid(option, min(100, pollMaxOptionLength)) {
			return false
		}
		for _, other := range options[:i] {
			if strings.EqualFold(strings.TrimSpace(other), strings.TrimSpace(option)) {
				return false
			}
		}
	}
	return true
}

const kvPollDenied = "egk:poll-denied:"

// Keep just the denial flag. A partial update can omit CannotReplyReason,
// so only a new full row or viewer status can clear an existing restriction.
func (c *Core) updatePollPermissions(tbl *table.LSTable) {
	record := func(key int64, reason string, full bool) {
		id := id64(key)
		if reason != "" {
			c.store.Set(kvPollDenied+id, "1")
		} else if full {
			c.store.Delete(kvPollDenied + id)
		}
	}
	for _, row := range tbl.LSDeleteThenInsertThread {
		if row.ThreadType == table.GROUP_THREAD {
			record(row.ThreadKey, row.CannotReplyReason, true)
		}
	}
	for _, row := range tbl.LSUpdateOrInsertThread {
		if row.ThreadType == table.GROUP_THREAD {
			record(row.ThreadKey, row.CannotReplyReason, false)
		}
	}
	for _, row := range tbl.LSChangeViewerStatus {
		if t := c.store.GetThread(id64(row.ThreadKey)); t != nil && t.Type == table.GROUP_THREAD {
			record(row.ThreadKey, row.CannotReplyReason, true)
		}
	}
}

// A regular group must have a known membership and no encrypted cutover
// or hybrid alias. Messenger makes the final decision about group permissions.
func (c *Core) pollGroup(owner string, t *threadRow, members []apiParticipant) bool {
	if t == nil || t.Type != table.GROUP_THREAD || t.Folder != folderInbox || t.FBKey != "" ||
		t.ID == owner || !callNumericID(t.ID) || !callNumericID(owner) || c.Ended() || c.Owner() != owner {
		return false
	}
	self, other := false, false
	for _, p := range members {
		if p.ID == owner {
			self = true
		} else if p.ID != t.ID && callNumericID(p.ID) {
			other = true
		}
	}
	if !self || !other {
		return false
	}
	var blocked bool
	err := c.store.db.QueryRow("SELECT EXISTS(SELECT 1 FROM kv WHERE key IN (?, ?))",
		kvThreadMap+t.ID, kvPollDenied+t.ID).Scan(&blocked)
	return err == nil && !blocked
}

func pollTaskAccepted(resp *table.LSTable) bool {
	return resp != nil && len(resp.LSIssueNewError) == 0 && len(resp.LSHandleFailedTask) == 0 &&
		len(resp.LSMarkOptimisticMessageFailed) == 0
}

// Recheck after any wait for a connection. Never create a replacement
// group or change a thread's protection to make a poll possible.
func (c *Core) SendPoll(ctx context.Context, owner, chat, question string, options []string) error {
	return c.sendPoll(ctx, owner, chat, question, options, c.createPoll)
}

func (c *Core) sendPoll(ctx context.Context, owner, chat, question string, options []string,
	create func(context.Context, string, string, []string) error) error {
	if !ValidPoll(question, options) || owner == "" || owner != c.Owner() || ctx.Err() != nil {
		return ErrAccount
	}
	t := c.store.GetThread(chat)
	if t == nil || t.Type != table.GROUP_THREAD {
		return ErrAccount
	}
	conversation := c.store.Conversation(t, owner)
	if conversation.Name == "" || conversation.Name == "Unknown" || !c.pollGroup(owner, t, conversation.Participants) {
		return ErrAccount
	}
	return create(ctx, chat, question, options)
}
