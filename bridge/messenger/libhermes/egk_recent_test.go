// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"errors"
	"strconv"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestRecentGroupRepairsLatestPageOnceAndOnDemand(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	c.store.AddParticipant("20", "10", "", 0)
	c.store.AddParticipant("20", "30", "", 0)
	fetches := 0
	fetch := func(ctx context.Context, task *socket.FetchMessagesTask) (*table.LSTable, error) {
		fetches++
		deadline, ok := ctx.Deadline()
		if !ok || time.Until(deadline) > 12*time.Second || task.ThreadKey != 20 || task.SyncGroup != 1 ||
			task.Direction != 0 || task.ReferenceMessageId != "" || task.ReferenceTimestampMs < 12000 {
			t.Fatal("expected a bounded newest-page request without an older message anchor")
		}
		return &table.LSTable{
			LSInsertNewMessageRange: []*table.LSInsertNewMessageRange{{ThreadKey: 20, MinTimestampMs: 12000, HasMoreBefore: true}},
			LSUpsertMessage: []*table.LSUpsertMessage{{ThreadKey: 20, MessageId: "third", SenderId: 10, TimestampMs: 12000,
				Text: "my message", ReplySourceId: "two"}},
			LSInsertMessage: []*table.LSInsertMessage{
				{ThreadKey: 90, MessageId: "foreign", Text: "unrelated", SenderId: 20, TimestampMs: 15000},
				{ThreadKey: 20, MessageId: "two", Text: "stale version", SenderId: 20, TimestampMs: 10000},
			},
			LSMarkThreadRead: []*table.LSMarkThreadRead{{ThreadKey: 20, LastReadWatermarkTimestampMs: 12000}},
		}, nil
	}
	for _, force := range []bool{false, false, false, true, false} {
		if _, err := c.refreshRecent(t.Context(), "20", force, false, nil, fetch); err != nil {
			t.Fatal(err)
		}
	}
	if fetches != 2 || c.store.GetMessage("foreign") != nil || c.store.GetMessage("two").Text != "second" {
		t.Fatal("retried automatically, accepted unrelated data or overwrote local history")
	}
	chat := c.store.GetThread("20")
	// Our confirmed reply covers earlier messages, not the unrelated
	// LSMarkThreadRead row included in the fetched page.
	if chat.HasMoreBefore || chat.LastActivity != 12000 || chat.LastRead != 11999 || chat.SnippetSenderID != "10" {
		t.Fatal("incorrect activity, read watermark or history cursor")
	}
	rows, cursor, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || cursor != "" || len(rows) != 3 || rows[2]["id"] != "third" || rows[2]["mine"] != true || rows[2]["reply_to"] != "two" {
		t.Fatal("missing or duplicate confirmed message", err)
	}
}

func TestRecentGroupLimitsAndFailure(t *testing.T) {
	c := rowFixture(t)
	calls := 0
	fetch := func(ctx context.Context, task *socket.FetchMessagesTask) (*table.LSTable, error) {
		calls++
		return nil, context.DeadlineExceeded
	}
	for _, kind := range []table.ThreadType{table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP} {
		c.store.SetThreadType("20", kind)
		if status, err := c.refreshRecent(t.Context(), "20", true, false, nil, fetch); status != "pin" || err != nil || calls != 0 {
			t.Fatal("unexpected fetch for another transport")
		}
	}
	c.store.SetThreadType("20", table.GROUP_THREAD)
	if _, err := c.refreshRecent(t.Context(), "90", true, false, nil, fetch); !errors.Is(err, ErrAccount) || calls != 0 {
		t.Fatal("hidden chat fetched")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := c.refreshRecent(ctx, "20", false, false, nil, fetch); !errors.Is(err, context.Canceled) || calls != 0 {
		t.Fatal("cancelled request issued")
	}
	if status, err := c.refreshRecent(t.Context(), "20", false, false, nil, fetch); !errors.Is(err, context.DeadlineExceeded) || status != "cached" {
		t.Fatal("network error hidden", err)
	}
	if status, err := c.refreshRecent(t.Context(), "20", false, false, nil, fetch); err != nil || status != "local" || calls != 1 || c.store.MessageCount("20") != 2 {
		t.Fatal("failure lost history or triggered a retry")
	}
	if _, err := c.refreshRecent(t.Context(), "20", true, false, nil, fetch); !errors.Is(err, context.DeadlineExceeded) || calls != 2 {
		t.Fatal("manual retry blocked")
	}
	state, _ := c.recentPages.Load("20")
	state.(*recentPage).next = time.Now().Add(-time.Second)
	if _, err := c.refreshRecent(t.Context(), "20", false, false, nil, fetch); !errors.Is(err, context.DeadlineExceeded) || calls != 3 {
		t.Fatal("no retry after the cooldown")
	}
}

func TestRecentPrivateLightSpeedWithoutRange(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	fetch := func(ctx context.Context, task *socket.FetchMessagesTask) (*table.LSTable, error) {
		if task.ThreadKey != 20 || task.ReferenceMessageId != "" {
			t.Fatal("incorrect destination or cursor")
		}
		return &table.LSTable{LSUpsertMessage: []*table.LSUpsertMessage{
			{ThreadKey: 20, MessageId: "latest", SenderId: 20, TimestampMs: 12000, Text: "new"},
			{ThreadKey: 90, MessageId: "wrong", SenderId: 20, TimestampMs: 14000, Text: "other"},
		}}, nil
	}
	status, err := c.refreshRecent(t.Context(), "20", false, true, nil, fetch)
	if err != nil || status != "fresh" || c.store.GetMessage("latest") == nil || c.store.GetMessage("wrong") != nil {
		t.Fatal("private message without a range was lost or crossed threads", status, err)
	}
}

func TestRecentEncryptedFullCacheAndOldArchiveEnd(t *testing.T) {
	for _, kind := range []table.ThreadType{table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP} {
		c := rowFixture(t)
		c.store.SetThreadType("20", kind)
		c.store.Set("egk.history", `{"user_id":10,"device":{"id":"a","backup_id":"test"}}`)
		for i := 1; i <= 42; i++ {
			putReadMessage(t, c, "old"+strconv.Itoa(i), "20", int64(i))
		}
		if err := c.store.recordHistoryRange("20", 11000, 0, true); err != nil {
			t.Fatal(err)
		}
		calls := 0
		fetch := func(ctx context.Context, id string, before int64, limit int) (apiHistoryPage, error) {
			calls++
			if before != 0 || id != "20" || limit != 40 {
				t.Fatal("did not request the newest page")
			}
			if calls == 1 {
				putReadMessage(t, c, "latest", "20", 12000)
			}
			return apiHistoryPage{}, c.store.recordHistoryRange("20", 13000, 5000, false)
		}
		refresh := func(force, opening bool, expected string) {
			t.Helper()
			status, err := c.refreshRecent(t.Context(), "20", force, opening, fetch, nil)
			if err != nil || status != expected {
				t.Fatal(status, err)
			}
		}
		refresh(false, true, "fresh")
		refresh(false, true, "local")
		state, _ := c.recentPages.Load("20")
		state.(*recentPage).next = time.Now().Add(-time.Second)
		refresh(false, false, "local")
		refresh(false, true, "fresh")
		refresh(true, false, "fresh")
		items, cursor, err := c.HistoryRows(t.Context(), "20", 0)
		if err != nil || calls != 3 || len(items) != 40 || items[39]["id"] != "latest" ||
			c.store.GetThread("20").LastActivity != 12000 || cursor == "" || c.store.Get(historyEndKey+"20") == "" {
			t.Fatal("missed the new message, lost history or polled repeatedly", err)
		}
	}
}

func TestRecentEncryptedFailurePreservesLocalHistory(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	c.store.Set("egk.history", `{"user_id":10,"device":{"id":"a","backup_id":"test"}}`)
	fetch := func(context.Context, string, int64, int) (apiHistoryPage, error) {
		return apiHistoryPage{}, context.DeadlineExceeded
	}
	status, err := c.refreshRecent(t.Context(), "20", false, true, fetch, nil)
	if !errors.Is(err, context.DeadlineExceeded) || status != "cached" {
		t.Fatal(status, err)
	}
	items, cursor, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(items) != 2 || cursor != "" || c.store.Get(historyHeadKey+"20") != "" {
		t.Fatal("a failed refresh hid local messages or advanced the archive cursor", err)
	}
}

func TestRecentEncryptedMissingOrStaleHeadKeepsOlderCursor(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	c.store.Set("egk.history", `{"user_id":10,"device":{"id":"a","backup_id":"test"}}`)
	c.store.BumpThread("20", 15000, "", "20")
	if err := c.store.recordHistoryRange("20", 11000, 6000, false); err != nil {
		t.Fatal(err)
	}
	for _, received := range []int{0, 1} {
		fetch := func(context.Context, string, int64, int) (apiHistoryPage, error) {
			if received == 0 {
				// ErrArchiveThreadNotFound and empty newest pages share this path.
				return apiHistoryPage{}, c.recordArchivePage("20", true, 0, 16000, 0, true)
			}
			return apiHistoryPage{Received: 1}, c.recordArchivePage("20", true, 1, 16000, 7000, false)
		}
		status, err := c.refreshRecent(t.Context(), "20", true, false, fetch, nil)
		if status != "cached" || !errors.Is(err, errRecentUnavailable) ||
			c.store.Get(historyCursorKey+"20") != "6000" || c.store.Get(historyEndKey+"20") != "" {
			t.Fatal("an incomplete head claimed the newest message or discarded older coverage", status, err)
		}
		rows, cursor, err := c.HistoryRows(t.Context(), "20", 0)
		if err != nil || len(rows) != 2 || cursor != "7500" {
			t.Fatal("local rows or older cursor unavailable", cursor, err)
		}
	}
}

func TestRecentGroupDelayedPageAndOlderRange(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	c.store.SetThreadHasMoreBefore("20", true)
	if err := c.mergeRecent("20", 20, &table.LSTable{}); !errors.Is(err, errRecentUnavailable) {
		t.Fatal("empty acknowledgement was reported as a fresh page")
	}
	page := &table.LSTable{
		LSInsertNewMessageRange: []*table.LSInsertNewMessageRange{{ThreadKey: 20, MinTimestampMs: 15000}},
		LSUpsertMessage:         []*table.LSUpsertMessage{{ThreadKey: 20, MessageId: "late", TimestampMs: 15000, SenderId: 10, Text: "late"}},
	}
	c.handleTable(page)
	if !c.store.GetThread("20").HasMoreBefore || c.store.GetMessage("late") == nil {
		t.Fatal("newer range lost older pagination or arrived without the message")
	}
	page.LSInsertNewMessageRange[0].MinTimestampMs = 7000
	page.LSUpsertMessage[0] = &table.LSUpsertMessage{ThreadKey: 20, MessageId: "older", TimestampMs: 7000, SenderId: 20, Text: "older"}
	c.handleTable(page)
	if c.store.GetThread("20").HasMoreBefore || c.store.GetMessage("older") == nil {
		t.Fatal("genuine oldest page was blocked")
	}
}

func TestRecentGroupRechecksDestination(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	_, err := c.refreshRecent(t.Context(), "20", false, false, nil, func(context.Context, *socket.FetchMessagesTask) (*table.LSTable, error) {
		c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
		return &table.LSTable{LSInsertMessage: []*table.LSInsertMessage{{ThreadKey: 20, MessageId: "wrong", SenderId: 10, TimestampMs: 20000}}}, nil
	})
	if !errors.Is(err, ErrAccount) || c.store.GetMessage("wrong") != nil {
		t.Fatal("protection changed during fetch")
	}
}

func TestRecentGroupRemovesCachedContentInRequestedThreadOnly(t *testing.T) {
	for _, action := range []string{"delete", "retract"} {
		t.Run(action, func(t *testing.T) {
			c := rowFixture(t)
			c.store.SetThreadType("20", table.GROUP_THREAD)
			row := c.store.GetMessage("two")
			row.Attachments = []storedAttachment{{apiAttachment: apiAttachment{
				ID: "file", Kind: kindImage, URL: "https://cdn.fbsbx.com/available",
			}}}
			if err := c.store.PutMessage(row); err != nil {
				t.Fatal(err)
			}
			c.store.BumpThread("20", row.Timestamp, row.Text, row.SenderID)
			page := &table.LSTable{
				LSDeleteMessage: []*table.LSDeleteMessage{
					{ThreadKey: 90, MessageId: "one"}, {ThreadKey: 20, MessageId: "other"},
				},
				LSDeleteThenInsertMessage: []*table.LSDeleteThenInsertMessage{
					{ThreadKey: 20, MessageId: "one", IsUnsent: false},
					{ThreadKey: 20, MessageId: "other", IsUnsent: true},
					{ThreadKey: 90, MessageId: "one", IsUnsent: true},
				},
			}
			if action == "delete" {
				page.LSDeleteMessage = append(page.LSDeleteMessage, &table.LSDeleteMessage{ThreadKey: 20, MessageId: "two"})
			} else {
				page.LSDeleteThenInsertMessage = append(page.LSDeleteThenInsertMessage,
					&table.LSDeleteThenInsertMessage{ThreadKey: 20, MessageId: "two", IsUnsent: true})
			}
			if err := c.mergeRecent("20", 20, page); err != nil {
				t.Fatal("removal-only response was ignored", err)
			}
			if !c.HasMessage("20", "one") || !c.HasMessage("90", "other") || c.HasMessage("20", "two") ||
				c.store.GetThread("20").Snippet != "" {
				t.Fatal("removed unrelated content or kept a stale preview")
			}
			if _, err := c.selectMedia("20", "two", ""); err == nil {
				t.Fatal("removed file still available")
			}
			retained := c.store.GetMessage("two")
			if action == "delete" {
				if retained != nil {
					t.Fatal("deleted row retained")
				}
				return
			}
			if retained == nil || !retained.IsUnsent || retained.Text != "" || len(retained.Attachments) != 0 {
				t.Fatal("retracted content retained")
			}
			if rows, _ := c.RowList(40); len(rows) != 1 || rows[0]["unread"] != 0 {
				t.Fatal("retraction left a phantom unread in the group")
			}
			stale := &table.LSTable{LSInsertMessage: []*table.LSInsertMessage{
				{ThreadKey: 20, MessageId: "two", SenderId: 20, TimestampMs: row.Timestamp, Text: row.Text},
			}}
			if err := c.mergeRecent("20", 20, stale); err != nil || c.HasMessage("20", "two") {
				t.Fatal("stale page restored a retracted message", err)
			}
		})
	}
}
