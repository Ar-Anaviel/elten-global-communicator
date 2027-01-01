// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"encoding/json"
	"errors"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

var errTextUnconfirmed = errors.New("messenger text not confirmed")

// A response can also carry a removal for an ID mentioned in its payload.
// Neither a pending draft nor a page imported from history may restore it.
func removedInTable(tbl *table.LSTable, mid string) bool {
	_, removed := messageRemovals(tbl, 0)[mid]
	return removed
}

// A zero thread key is used only for matching a send acknowledgement by ID.
// Refreshes are always scoped to one thread. A local deletion takes precedence
// over a retraction when the server reports both for the same message.
func messageRemovals(tbl *table.LSTable, key int64) map[string]bool {
	if len(tbl.LSDeleteThenInsertMessage) == 0 && len(tbl.LSDeleteMessage) == 0 {
		return nil
	}
	deleted := make(map[string]bool)
	for _, d := range tbl.LSDeleteThenInsertMessage {
		if d != nil && d.IsUnsent && d.MessageId != "" && (key == 0 || d.ThreadKey == key) {
			deleted[d.MessageId] = false
		}
	}
	for _, d := range tbl.LSDeleteMessage {
		if d != nil && d.MessageId != "" && (key == 0 || d.ThreadKey == key) {
			deleted[d.MessageId] = true
		}
	}
	return deleted
}

// The task response can contain just an OTID -> MID replacement. The full
// row, if sent at all, can also arrive on the subscriber before the reply.
// Only the sending goroutine owns the plain text, never the pending map.
func (c *Core) confirmText(ctx context.Context, thread *threadRow, owner string, key int64, out outgoing, text string, reply *apiReply, mentions []apiMention) (string, error) {
	return c.confirmOutgoing(ctx, thread, owner, key, out, &text, reply, mentions)
}

// A voice clip can be acknowledged before its attachment arrives. Validate
// the same sender, thread and transaction but never invent a blank text row.
func (c *Core) confirmOutgoing(ctx context.Context, thread *threadRow, owner string, key int64, out outgoing, text *string, reply *apiReply, mentions []apiMention) (string, error) {
	timer := time.NewTimer(3 * time.Second)
	defer timer.Stop()
	defer func() {
		c.pendingLock.Lock()
		if p, ok := c.pending[out.otidStr]; ok && p.confirmed == out.confirmed {
			delete(c.pending, out.otidStr)
		}
		c.pendingLock.Unlock()
	}()
	var mid string
	select {
	case mid = <-out.confirmed:
	case <-ctx.Done():
		return "", errTextUnconfirmed
	case <-timer.C:
		return "", errTextUnconfirmed
	}
	current := c.store.GetThread(thread.ID)
	if mid == "" || ctx.Err() != nil || owner == "" || owner != c.Owner() || current == nil || !current.Visible() || current.IsRequest() ||
		current.Type != thread.Type || c.fbThreadKey(thread.ID) != key || c.threadID(key) != thread.ID {
		return "", errTextUnconfirmed
	}
	row := c.store.GetMessage(mid)
	if row == nil {
		parsed, err := methods.ParseMessageIDFull(mid)
		if err != nil || parsed.TxnID != out.otid || time.Since(parsed.Time).Abs() > time.Hour {
			return "", errTextUnconfirmed
		}
		switch current.Type {
		case table.GROUP_THREAD:
			if parsed.ChatType != 'g' || parsed.ChatID != key {
				return "", errTextUnconfirmed
			}
		case table.ONE_TO_ONE:
			self, err := strconv.ParseInt(owner, 10, 64)
			if err != nil || parsed.ChatType != 'c' || parsed.ChatID != (key^self) {
				return "", errTextUnconfirmed
			}
		default:
			return "", errTextUnconfirmed
		}
		if text == nil {
			return mid, nil
		}
		var quoted []byte
		if reply != nil {
			if !c.HasMessage(thread.ID, reply.MessageID) {
				return "", errTextUnconfirmed
			}
			quoted, _ = json.Marshal(reply)
		}
		tags, _ := json.Marshal(mentions)
		// Never replace a concurrently arrived server row (edits, attachments,
		// redactions or receipt state) with a less complete local copy.
		_, err = c.store.db.ExecContext(ctx, `INSERT INTO messages
    (id,thread_id,sender_id,timestamp,text,reply_to,mentions,status,otid)
    VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO NOTHING`, mid, thread.ID, owner, parsed.Time.UnixMilli(), *text, string(quoted), string(tags), statusSent, out.otidStr)
		if err != nil {
			return "", ErrLocal
		}
		row = c.store.GetMessage(mid)
	}
	if row == nil || row.ThreadID != thread.ID || row.SenderID != owner || row.IsUnsent || row.IsSystem || (row.OTID != "" && row.OTID != out.otidStr) {
		return "", errTextUnconfirmed
	}
	c.store.BumpThread(thread.ID, row.Timestamp, snippetFor(row.Text, len(row.Attachments) > 0), owner)
	c.reconcileStoredMessage(row)
	return mid, nil
}

// Messagix WrapMessages attaches upserts only to a matching history range.
// The live stream can send a single plain message without such a range.
// Let the same wrapper collect its media and reactions, without inventing
// a pagination boundary or changing the table used by the socket.
func (c *Core) wrapMessages(tbl *table.LSTable) (map[int64]*table.UpsertMessages, []*table.WrappedMessage) {
	if c.embedded {
		c.updateMessageUnsendLimits(tbl)
	}
	if !c.embedded || len(tbl.LSUpsertMessage) == 0 {
		return tbl.WrapMessages()
	}
	present := make(map[int64]bool)
	for _, r := range tbl.LSInsertNewMessageRange {
		present[r.ThreadKey] = true
	}
	var missing []int64
	for _, m := range tbl.LSUpsertMessage {
		if present[m.ThreadKey] {
			continue
		}
		present[m.ThreadKey] = true
		t := c.store.GetThread(c.threadID(m.ThreadKey))
		if t != nil && plainRecent(t.Type) && t.Visible() && !t.IsRequest() {
			missing = append(missing, m.ThreadKey)
		}
	}
	if len(missing) == 0 {
		return tbl.WrapMessages()
	}
	copied := *tbl
	copied.LSInsertNewMessageRange = append([]*table.LSInsertNewMessageRange(nil), tbl.LSInsertNewMessageRange...)
	for _, key := range missing {
		copied.LSInsertNewMessageRange = append(copied.LSInsertNewMessageRange, &table.LSInsertNewMessageRange{ThreadKey: key})
	}
	upserts, inserts := copied.WrapMessages()
	for _, key := range missing {
		upserts[key].Range = nil
	}
	return upserts, inserts
}
