// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"errors"
	"sync"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

var errRecentUnavailable = errors.New("recent messages unavailable")

type recentPage struct {
	sync.Mutex
	kind  table.ThreadType
	next  time.Time
	retry bool
}

func plainRecent(kind table.ThreadType) bool {
	return kind == table.GROUP_THREAD || kind == table.ONE_TO_ONE
}

// RefreshRecent repairs a missed live update. Backfill starts at the
// oldest cached row, so it cannot recover a missing message at the newest end.
// The existing session supplies both the socket and its mailbox cursor.
func (c *Core) RefreshRecent(ctx context.Context, id string, force, opening bool) (string, error) {
	return c.refreshRecent(ctx, id, force, opening, c.fetchSecureHistory, func(ctx context.Context, task *socket.FetchMessagesTask) (*table.LSTable, error) {
		c.mu.Lock()
		cli, lifetime := c.cli, c.connCtx
		c.mu.Unlock()
		if cli == nil || lifetime == nil || lifetime.Err() != nil || c.invalidated.Load() {
			return nil, errNotConnected
		}
		request, cancel := context.WithCancel(ctx)
		defer cancel()
		stop := context.AfterFunc(lifetime, cancel)
		defer stop()
		task.Cursor = cli.GetCursor(syncGroupMain)
		resp, err := cli.ExecuteTasks(request, task)
		if lifetime.Err() != nil || c.client() != cli || c.invalidated.Load() {
			return nil, errNotConnected
		}
		return resp, err
	})
}

func (c *Core) refreshRecent(ctx context.Context, id string, force, opening bool,
	secure func(context.Context, string, int64, int) (apiHistoryPage, error),
	fetch func(context.Context, *socket.FetchMessagesTask) (*table.LSTable, error)) (string, error) {
	if err := ctx.Err(); err != nil {
		return "cached", err
	}
	t := c.store.GetThread(id)
	owner := c.Owner()
	if !c.embedded || owner == "" || t == nil || !t.Visible() || t.IsRequest() {
		return "cached", ErrAccount
	}
	encrypted := t.Type == table.ENCRYPTED_OVER_WA_ONE_TO_ONE || t.Type == table.ENCRYPTED_OVER_WA_GROUP
	if !encrypted && !plainRecent(t.Type) {
		return "local", nil
	}
	if encrypted && !c.HistoryReady() {
		return "pin", nil
	}
	// Most calls are local polls. A failed request can retry after a pause.
	// After success only reopen, missing activity or manual refresh need I/O.
	value, _ := c.recentPages.LoadOrStore(id, &recentPage{})
	state := value.(*recentPage)
	if !state.TryLock() {
		return "cached", errRecentUnavailable
	}
	defer state.Unlock()
	if !force && !state.next.IsZero() && t.Type == state.kind {
		if time.Now().Before(state.next) {
			return "local", nil
		}
		if !opening && !state.retry {
			last := c.store.ListMessages(id, 0, 1)
			if t.LastActivity <= 0 || len(last) > 0 && last[0].Timestamp >= t.LastActivity {
				return "local", nil
			}
		}
	}
	state.kind, state.retry = t.Type, true
	defer func() { state.next = time.Now().Add(30 * time.Second) }()
	timeout := 5 * time.Second
	if force {
		timeout = 12 * time.Second
	}
	request, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	if encrypted {
		// Always ask for the head, even when a previous run reached the end
		// of the archive. Never use LightSpeed to recover encrypted rows.
		_, err := secure(request, id, 0, 40)
		current := c.store.GetThread(id)
		if owner != c.Owner() || current == nil || !current.Visible() || current.IsRequest() || current.Type != t.Type {
			return "cached", ErrAccount
		}
		if !c.HistoryReady() {
			return "pin", err
		}
		if err != nil {
			return "cached", err
		}
		if err := request.Err(); err != nil {
			return "cached", err
		}
		rows := c.store.ListMessages(id, 0, 1)
		if len(rows) == 0 || rows[0].Timestamp/1000 < current.LastActivity/1000 {
			return "cached", errRecentUnavailable
		}
		if last := rows[0]; last.Timestamp > current.LastActivity {
			snippet := ""
			if !last.IsSystem && !last.IsUnsent {
				snippet = snippetFor(last.Text, len(last.Attachments) > 0)
			}
			c.store.BumpThread(id, last.Timestamp, snippet, last.SenderID)
		}
	} else if err := c.refreshPlain(request, id, owner, t.Type, fetch); err != nil {
		return "cached", err
	}
	state.retry = false
	return "fresh", nil
}

func (c *Core) refreshPlain(request context.Context, id, owner string, kind table.ThreadType, fetch func(context.Context, *socket.FetchMessagesTask) (*table.LSTable, error)) error {
	key := c.fbThreadKey(id)
	if key <= 0 || c.threadID(key) != id {
		return ErrAccount
	}
	res, err := fetch(request, &socket.FetchMessagesTask{
		ThreadKey: key, Direction: 0, ReferenceTimestampMs: time.Now().UnixMilli(), SyncGroup: syncGroupMain,
	})
	if err != nil {
		return err
	}
	if err = request.Err(); err != nil {
		return err
	}
	t := c.store.GetThread(id)
	if c.Owner() != owner || t == nil || !t.Visible() || t.IsRequest() || t.Type != kind ||
		c.fbThreadKey(id) != key || c.threadID(key) != id {
		return ErrAccount
	}
	if res == nil || len(res.LSHandleFailedTask) != 0 || len(res.LSIssueNewError) != 0 {
		return errRecentUnavailable
	}
	return c.mergeRecent(id, key, res)
}

// Only import the requested page. A late server row must not replace a
// newer edit, revive an unsent message or reset the older-page cursor.
func (c *Core) mergeRecent(id string, key int64, res *table.LSTable) error {
	upserts, inserts := c.wrapMessages(res)
	if page := upserts[key]; page != nil {
		inserts = append(inserts, page.Messages...)
	}
	cs := newChangeSet()
	found := false
	removed := messageRemovals(res, key)
	for mid, deleted := range removed {
		row := c.store.GetMessage(mid)
		if row == nil || row.ThreadID != id {
			continue
		}
		found = true
		// Clear the chat preview as well as the media and original text.
		// Keep the blank row for a retraction so old pages cannot restore it.
		c.applyUnsend(cs, mid)
		if deleted {
			c.store.DeleteMessage(mid)
			delete(cs.messages, mid)
		}
		if remaining := c.store.GetMessage(mid); remaining != nil && (deleted || !remaining.IsUnsent) {
			return ErrLocal
		}
	}
	for _, m := range inserts {
		if m == nil || m.LSInsertMessage == nil || m.ThreadKey != key || m.MessageId == "" || m.TimestampMs <= 0 {
			continue
		}
		if _, gone := removed[m.MessageId]; gone {
			continue
		}
		existing := c.store.GetMessage(m.MessageId)
		if existing != nil && existing.ThreadID != id {
			continue
		}
		found = true
		if _, restricted := redactDisappearing(m, existing); existing != nil && !restricted {
			continue
		}
		c.storeFBMessage(m, cs)
		row := c.store.GetMessage(m.MessageId)
		if row == nil || row.ThreadID != id {
			return ErrLocal
		}
		snippet := ""
		if !row.IsUnsent && !row.IsSystem {
			snippet = snippetFor(row.Text, len(row.Attachments) > 0)
		}
		c.store.BumpThread(id, row.Timestamp, snippet, row.SenderID)
	}
	if !found {
		// Messenger may deliver the actual page later on the live socket.
		// Until then report the local copy, even when the task was accepted.
		return errRecentUnavailable
	}
	c.flushWithPending(cs)
	return nil
}

// Asynchronous range updates can also describe the newest page. Only the
// page reaching our oldest row can tell us whether more history precedes it.
func (c *Core) acceptHistoryRange(r *table.LSInsertNewMessageRange) bool {
	if !c.embedded || r.MinTimestampMs <= 0 {
		return true
	}
	id := c.threadID(r.ThreadKey)
	if t := c.store.GetThread(id); t == nil || !plainRecent(t.Type) {
		return true
	}
	oldest, _ := c.store.OldestMessage(id)
	return oldest == 0 || r.MinTimestampMs <= oldest
}
