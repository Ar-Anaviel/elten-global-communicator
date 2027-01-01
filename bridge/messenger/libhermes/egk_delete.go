// SPDX-License-Identifier: AGPL-3.0-only
package libhermes

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	waTypes "go.mau.fi/whatsmeow/types"
)

var ErrDeleteUnsupported = errors.New("unsupported deletion scope")
var errDeleteUnconfirmed = errors.New("deletion not confirmed")

type unsendLimit struct {
	denied bool
	ms     int64
}

// A partial row can omit either field. Clear a restriction only on a full
// refresh or an explicit change from the server.
func (c *Core) updateUnsendLimits(tbl *table.LSTable) {
	c.mu.Lock()
	defer c.mu.Unlock()
	record := func(key int64, rule unsendLimit) {
		if rule == (unsendLimit{}) {
			delete(c.unsendLimits, key)
			return
		}
		if c.unsendLimits == nil {
			c.unsendLimits = make(map[int64]unsendLimit)
		}
		c.unsendLimits[key] = rule
	}
	for _, row := range tbl.LSDeleteThenInsertThread {
		record(row.ThreadKey, unsendLimit{row.CannotUnsendReason != 0, row.UnsendLimitMs})
	}
	for _, row := range tbl.LSUpdateOrInsertThread {
		rule := c.unsendLimits[row.ThreadKey]
		rule.denied = rule.denied || row.CannotUnsendReason != 0
		if row.UnsendLimitMs != 0 {
			rule.ms = row.UnsendLimitMs
		}
		record(row.ThreadKey, rule)
	}
	for _, row := range tbl.LSApplyNewGroupThread {
		if row.CannotUnsendReason != 0 {
			rule := c.unsendLimits[row.ThreadKey]
			rule.denied = true
			record(row.ThreadKey, rule)
		}
	}
	for _, row := range tbl.LSSetThreadCannotUnsendReason {
		rule := c.unsendLimits[row.ThreadKey]
		rule.denied = row.CannotUnsendReason != 0
		record(row.ThreadKey, rule)
	}
}

type deleteOptions struct {
	me, everyone bool
	key          int64
	revision     string
}

// Both live updates and a resynchronised page can restrict an existing
// message even when no new copy of its text needs to be stored.
func (c *Core) updateMessageUnsendLimits(tbl *table.LSTable) {
	owner := c.Owner()
	c.mu.Lock()
	defer c.mu.Unlock()
	record := func(id string, sender int64, reason table.MessageUnsendabilityStatus) {
		if id == "" || id64(sender) != owner {
			return
		}
		if reason == table.CAN_UNSEND {
			delete(c.unsendDenied, id)
			return
		}
		if c.unsendDenied == nil {
			c.unsendDenied = make(map[string]bool)
		}
		c.unsendDenied[id] = true
	}
	for _, row := range tbl.LSInsertMessage {
		record(row.MessageId, row.SenderId, row.CannotUnsendReason)
	}
	for _, row := range tbl.LSUpsertMessage {
		record(row.MessageId, row.SenderId, row.CannotUnsendReason)
	}
	for _, row := range tbl.LSDeleteThenInsertMessage {
		if row != nil {
			record(row.MessageId, row.SenderId, row.CannotUnsendReason)
		}
	}
	for _, row := range tbl.LSDeleteMessage {
		if row != nil {
			delete(c.unsendDenied, row.MessageId)
		}
	}
}

func (c *Core) deleteOptions(t *threadRow, m apiMessage, owner string) deleteOptions {
	if !c.embedded || t == nil || !callNumericID(owner) || !callNumericID(m.SenderID) || !forwardThread(t, t.Type.IsWhatsApp()) ||
		m.ThreadID != t.ID || m.ID == "" || m.Timestamp <= 0 || m.IsUnsent || m.IsSystem || m.Status != statusSent ||
		strings.HasPrefix(m.ID, "pending:") || m.albumPart() != nil {
		return deleteOptions{}
	}
	for _, a := range m.Attachments {
		if a.Kind == kindCall || a.Kind == kindPoll && (a.Poll == nil || a.Poll.ID == "" || c.store.Get(kvPollCard+a.Poll.ID) != m.ID) {
			return deleteOptions{}
		}
	}
	key, err := strconv.ParseInt(firstNonEmpty(t.FBKey, t.ID), 10, 64)
	if err != nil || key <= 0 {
		return deleteOptions{}
	}
	encrypted := m.waChat != "" || m.waSender != ""
	if encrypted {
		sender, err := waTypes.ParseJID(m.waSender)
		if !t.Type.IsWhatsApp() || m.waChat != t.chatJID().String() || err != nil || sender.User != m.SenderID ||
			(sender.Server != waTypes.MessengerServer && sender.Server != waTypes.DefaultUserServer) {
			return deleteOptions{}
		}
	} else if t.Type.IsWhatsApp() && !strings.HasPrefix(m.ID, "mid.") {
		// In a cutover chat a numeric ID with missing addresses can also
		// belong to an incomplete encrypted archive entry.
		return deleteOptions{}
	}
	c.mu.Lock()
	rule := c.unsendLimits[key]
	denied := c.unsendDenied[m.ID]
	c.mu.Unlock()
	age := time.Now().UnixMilli() - m.Timestamp
	// Armadillo defines a sync action, but SendFBMessage cannot send a
	// peer-only request. Never send a revoke in place of that action.
	d := deleteOptions{key: key, me: !encrypted, everyone: m.SenderID == owner && !denied && !rule.denied &&
		(rule.ms == 0 || age >= 0 && age < rule.ms)}
	if !d.me && !d.everyone {
		return deleteOptions{}
	}
	h := sha256.New()
	fmt.Fprintf(h, "%q:%q:%d:%d:%q:%q:%q:%q:%d:%t:%q", owner, t.ID, key, t.Type, m.ID, m.SenderID,
		m.waChat, m.waSender, m.Timestamp, m.IsEdited, m.Text)
	for _, a := range m.Attachments {
		fmt.Fprintf(h, ":%q:%q:%q", a.Kind, a.ID, a.selection.token)
	}
	d.revision = hex.EncodeToString(h.Sum(nil)[:16])
	return d
}

func (c *Core) Delete(ctx context.Context, owner, chat, mid, scope, revision string) error {
	return c.deleteMessage(ctx, owner, chat, mid, scope, revision,
		func(ctx context.Context, task socket.Task) (*table.LSTable, error) {
			client, err := c.requireClient()
			if err != nil {
				return nil, err
			}
			return client.ExecuteTasks(ctx, task)
		}, c.sendE2EEChange)
}

func (c *Core) deleteMessage(ctx context.Context, owner, chat, mid, scope, revision string,
	plain func(context.Context, socket.Task) (*table.LSTable, error),
	encrypted func(context.Context, changeTarget, *waConsumerApplication.ConsumerApplication) error) error {
	if ctx.Err() != nil || c.Ended() || owner == "" || c.Owner() != owner || revision == "" {
		return ErrAccount
	}
	t, m := c.store.GetThread(chat), c.store.GetMessage(mid)
	if t == nil || m == nil || m.ThreadID != chat {
		return ErrAccount
	}
	d := c.deleteOptions(t, c.store.APIMessages([]*messageRow{m}, owner)[0], owner)
	if !((scope == "me" && d.me) || (scope == "everyone" && d.everyone)) {
		return ErrDeleteUnsupported
	}
	if d.revision != revision || ctx.Err() != nil || c.Ended() || c.Owner() != owner {
		return ErrAccount
	}
	target := changeTarget{thread: t, message: m}
	if target.encrypted() {
		if err := encrypted(ctx, target, target.revoke(owner)); err != nil {
			return errDeleteUnconfirmed
		}
	} else {
		if c.fbThreadKey(chat) != d.key || c.threadID(d.key) != chat {
			return ErrAccount
		}
		var task socket.Task
		if scope == "me" {
			task = &socket.DeleteMessageMeOnlyTask{ThreadKey: d.key, MessageId: mid}
		} else {
			task = &socket.DeleteMessageTask{MessageId: mid}
		}
		ack, err := plain(ctx, task)
		if err != nil || !confirmedDelete(ack, d.key, mid, scope) {
			return errDeleteUnconfirmed
		}
	}
	if ctx.Err() != nil || c.Ended() || c.Owner() != owner {
		return errDeleteUnconfirmed
	}
	// The socket may have applied the same removal ahead of the task reply.
	current := c.store.GetMessage(mid)
	if current == nil {
		return nil
	}
	if current.ThreadID != chat || current.SenderID != m.SenderID || current.Timestamp != m.Timestamp {
		return errDeleteUnconfirmed
	}
	c.store.UnsendMessage(mid)
	if scope == "me" {
		c.store.DeleteMessage(mid)
	}
	remaining := c.store.GetMessage(mid)
	if remaining != nil && (scope == "me" || !remaining.IsUnsent) {
		return errDeleteUnconfirmed
	}
	return nil
}

func confirmedDelete(ack *table.LSTable, key int64, mid, scope string) bool {
	if ack == nil || len(ack.LSHandleFailedTask) != 0 || len(ack.LSIssueNewError) != 0 {
		return false
	}
	var removed, unsent bool
	for _, row := range ack.LSDeleteMessage {
		if row != nil && row.ThreadKey == key && row.MessageId == mid {
			removed = true
		}
	}
	for _, row := range ack.LSDeleteThenInsertMessage {
		if row != nil && row.ThreadKey == key && row.MessageId == mid && row.IsUnsent {
			unsent = true
		}
	}
	return removed != unsent && (scope == "me" && removed || scope == "everyone" && unsent)
}
