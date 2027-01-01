// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"errors"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestVoiceAcknowledgementDoesNotCreateAnEmptyTextMessage(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	for _, chat := range []int64{20, 30} {
		out := newOutgoing()
		mid := (&methods.MetaMessageID{ChatType: 'g', ChatID: chat, Time: time.Now().Truncate(time.Millisecond), TxnID: out.otid}).String()
		out.confirmed = make(chan string, 1)
		c.addPending(out, "20")
		c.handleTable(&table.LSTable{LSReplaceOptimsiticMessage: []*table.LSReplaceOptimsiticMessage{{OfflineThreadingId: out.otidStr, MessageId: mid}}})
		got, err := c.confirmOutgoing(t.Context(), c.store.GetThread("20"), "10", 20, out, nil, nil, nil)
		if chat == 20 && (err != nil || got != mid) || chat == 30 && (err == nil || got != "") {
			t.Fatal("voice acknowledgement not scoped to the destination")
		}
		if c.store.GetMessage(mid) != nil || len(c.pending) > 0 {
			t.Fatal("invented a local text row or kept a pending transaction")
		}
	}
}

func TestEGKGroupAcknowledgedWithoutEcho(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	out := newOutgoing()
	when := time.Now().Truncate(time.Millisecond)
	mid := (&methods.MetaMessageID{ChatType: 'g', ChatID: 20, Time: when, TxnID: out.otid}).String()
	c.emitEcho("20", out, "OK", nil, nil, nil)
	out.confirmed = make(chan string, 1)
	c.addPending(out, "20")
	c.handleTable(&table.LSTable{LSReplaceOptimsiticMessage: []*table.LSReplaceOptimsiticMessage{{OfflineThreadingId: out.otidStr, MessageId: mid}}})
	got, err := c.confirmText(t.Context(), c.store.GetThread("20"), "10", 20, out, "OK", nil, nil)
	if err != nil || got != mid || len(c.pending) > 0 {
		t.Fatal("missing confirmation", err)
	}
	rows, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) != 3 || rows[2]["id"] != mid || rows[2]["text"] != "OK" || rows[2]["mine"] != true {
		t.Fatalf("confirmed text missing from group history, rows=%d, err=%v", len(rows), err)
	}
	chats, _ := c.RowList(40)
	if chats[0]["preview"] != mid || chats[0]["last_mine"] != true || chats[0]["time"] != when.Unix() {
		t.Fatal("confirmed text missing from inbox")
	}
}

func TestEGKGroupConfirmedTextOrdering(t *testing.T) {
	for _, mode := range []string{"before", "after", "ack-only", "late", "rejected", "wrong-group", "wrong-otid", "wrong-owner", "removed", "changed", "cancel", "upsert-only", "duplicate"} {
		t.Run(mode, func(t *testing.T) {
			c := rowFixture(t)
			c.store.SetThreadType("20", table.GROUP_THREAD)
			target := c.store.GetThread("20")
			out := newOutgoing()
			out.confirmed = make(chan string, 1)
			c.addPending(out, "20")
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			msg := methods.MetaMessageID{ChatType: 'g', ChatID: 20, Time: time.Now(), TxnID: out.otid}
			if mode == "wrong-group" {
				msg.ChatID = 30
			}
			mid := msg.String()
			ack := &table.LSTable{LSReplaceOptimsiticMessage: []*table.LSReplaceOptimsiticMessage{{OfflineThreadingId: out.otidStr, MessageId: mid}}}
			echo := &table.LSTable{LSInsertMessage: []*table.LSInsertMessage{{MessageId: mid, ThreadKey: 20, SenderId: 10, TimestampMs: msg.Time.UnixMilli(), Text: "server", OfflineThreadingId: out.otidStr}}}
			ok := true
			switch mode {
			case "upsert-only":
				ack = &table.LSTable{LSUpsertMessage: []*table.LSUpsertMessage{{MessageId: mid, ThreadKey: 20, SenderId: 10, TimestampMs: msg.Time.UnixMilli(), Text: "server", OfflineThreadingId: out.otidStr}}}
			case "before":
				c.handleTable(echo)
			case "late":
				done := make(chan struct{})
				go func() {
					defer close(done)
					c.handleTable(ack)
				}()
				defer func() { <-done }()
			case "rejected":
				ack.LSMarkOptimisticMessageFailed = []*table.LSMarkOptimisticMessageFailed{{OTID: out.otidStr, Message: "failed"}}
				ok = false
			case "wrong-group":
				ok = false
			case "wrong-otid":
				ack.LSReplaceOptimsiticMessage[0].OfflineThreadingId = "0"
				ok = false
			case "wrong-owner":
				c.account = &apiAccount{ID: "30"}
				ok = false
			case "removed":
				ack.LSDeleteMessage = []*table.LSDeleteMessage{{MessageId: mid, ThreadKey: 20}}
				ok = false
			case "changed":
				c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
				ok = false
			case "cancel":
				cancel()
				ok = false
			}
			if mode != "late" && mode != "cancel" {
				c.handleTable(ack)
			}
			if mode == "duplicate" {
				c.handleTable(ack)
			}
			if mode == "wrong-otid" {
				if len(c.pending) != 1 {
					t.Fatal("unrelated response consumed confirmation")
				}
				cancel()
			}
			got, err := c.confirmText(ctx, target, "10", 20, out, "local", c.replyPreview("two"), nil)
			if len(c.pending) != 0 {
				t.Fatal("retained pending transaction")
			}
			if !ok {
				if !errors.Is(err, errTextUnconfirmed) || got != "" || c.store.GetMessage(mid) != nil {
					t.Fatal("unverified confirmation accepted", err)
				}
				return
			}
			if err != nil || got != mid {
				t.Fatal("unconfirmed", err)
			}
			if mode == "after" {
				c.handleTable(echo)
			}
			row := c.store.GetMessage(mid)
			if c.store.MessageCount("20") != 3 || row == nil || row.Timestamp != msg.Time.UnixMilli() {
				t.Fatal("missing or duplicate message")
			}
			switch mode {
			case "before", "after", "upsert-only":
				if row.Text != "server" {
					t.Fatal("server copy overwritten")
				}
			default:
				if row.Text != "local" || row.ReplyTo == nil || row.ReplyTo.MessageID != "two" {
					t.Fatal("lost reply")
				}
			}
		})
	}
}

func TestEGKGroupRecentSkipsRemoved(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	payload := &table.LSTable{
		LSUpsertMessage: []*table.LSUpsertMessage{
			{ThreadKey: 20, MessageId: "gone", TimestampMs: 18000, SenderId: 10, Text: "gone"},
			{ThreadKey: 20, MessageId: "visible", TimestampMs: 16000, SenderId: 10, Text: "visible"},
		},
		LSDeleteMessage: []*table.LSDeleteMessage{{MessageId: "gone", ThreadKey: 20}},
	}
	if err := c.mergeRecent("20", 20, payload); err != nil || c.store.GetMessage("gone") != nil ||
		c.store.GetMessage("visible") == nil || c.store.GetThread("20").LastActivity != 16000 {
		t.Fatal("recent page did not respect removal", err)
	}
}

func TestEGKDirectTextConfirmation(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	out := newOutgoing()
	out.confirmed = make(chan string, 1)
	c.addPending(out, "20")
	mid := (&methods.MetaMessageID{ChatType: 'c', ChatID: 10 ^ 20, Time: time.Now(), TxnID: out.otid}).String()
	c.resolvePending(out.otidStr, mid, "")
	got, err := c.confirmText(t.Context(), c.store.GetThread("20"), "10", 20, out, "OK", nil, nil)
	if err != nil || got != mid || !c.HasMessage("20", mid) {
		t.Fatal("direct text confirmation", err)
	}
}
