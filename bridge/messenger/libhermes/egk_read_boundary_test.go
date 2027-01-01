// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"errors"
	"slices"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	waTypes "go.mau.fi/whatsmeow/types"
)

func TestEGKReadSameSecondEncryptedBoundary(t *testing.T) {
	for _, kind := range []table.ThreadType{table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP} {
		c := rowFixture(t)
		c.store.SetThreadType("20", kind)
		sender, peer := "20", waTypes.EmptyJID
		if !kind.IsOneToOne() {
			sender = "30"
			peer = waTypes.NewJID(sender, waTypes.MessengerServer)
		}
		putReadMessage(t, c, "last", sender, 12000)
		c.store.BumpThread("20", 12999, "", sender)
		check := func(want int) {
			t.Helper()
			rows, _ := c.RowList(40)
			if len(rows) != 1 || rows[0]["unread"] != want || rows[0]["preview"] != nil {
				t.Fatal("unexpected preview or restored unread count", rows)
			}
		}
		check(1)
		sent := 0
		n, reason, err := c.readDetailed(t.Context(), "10", "20", "last", true, func(_ context.Context, _ *threadRow, p readPlan) error {
			sent++
			if p.mark != 12000 || len(p.seen) != 1 || p.seen["last"] != 12000 ||
				len(p.groups) != 1 || !slices.Equal(p.groups[peer], []string{"last"}) {
				t.Fatal("receipt exceeded the selected row", p)
			}
			return nil
		})
		if err != nil || reason != "same_second" || n != 0 || sent != 1 {
			t.Fatal(n, reason, err, sent)
		}
		check(0)
		if thread := c.store.GetThread("20"); thread.LastRead != 12000 || thread.LastActivity != 12999 {
			t.Fatal("the activity timestamp must not become the read watermark")
		}
		n, reason, err = c.ReadWithReason(t.Context(), "10", "20", "last", true)
		if err != nil || n != 0 || reason != "same_second" {
			t.Fatal("a second Ctrl+W retried or lost the boundary", n, reason, err)
		}
		check(0)
		putReadMessage(t, c, "arrived-after", sender, 12000)
		check(1)
		putReadMessage(t, c, "last-ms", sender, 12413)
		check(2)
		if _, reason, err = c.ReadWithReason(t.Context(), "10", "20", "last", true); reason != "last_changed" || !errors.Is(err, ErrAccount) {
			t.Fatal("stale selection accepted", reason, err)
		}
		check(2)
	}
}

func TestEGKReadSameSecondArrivalsDuringPublish(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	putReadMessage(t, c, "last", "20", 12000)
	c.store.BumpThread("20", 12444, "", "20")
	n, reason, err := c.readDetailed(t.Context(), "10", "20", "last", true, func(_ context.Context, _ *threadRow, p readPlan) error {
		putReadMessage(t, c, "a", "20", 12000)
		putReadMessage(t, c, "b", "20", 12001)
		return nil
	})
	rows, _ := c.RowList(40)
	if err != nil || reason != "same_second" || n != 2 || rows[0]["unread"] != n || c.store.GetThread("20").LastRead > 12000 {
		t.Fatal(n, reason, err, rows)
	}
	for _, id := range []string{"last", "a", "b"} {
		msg, _, _, err := c.MessageDetails("20", id)
		if err != nil || msg["unread"] != (id != "last") {
			t.Fatal(id, msg, err)
		}
	}
}

func TestEGKReadRejectedBoundaries(t *testing.T) {
	c := rowFixture(t)
	reject := func(owner, chat, mid string, whole bool, want string) {
		t.Helper()
		_, reason, err := c.readDetailed(t.Context(), owner, chat, mid, whole, func(context.Context, *threadRow, readPlan) error {
			t.Fatal("rejected boundary reached the transport")
			return nil
		})
		if !errors.Is(err, ErrAccount) || reason != want || c.store.GetThread("20").LastRead != 5000 {
			t.Fatal(mid, reason, want, err)
		}
	}
	reject("11", "20", "two", true, "account_changed")
	reject("10", "90", "other", true, "thread_unavailable")
	reject("10", "20", "other", false, "wrong_thread")
	reject("10", "20", "missing", false, "message_missing")
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	c.store.BumpThread("20", 10001, "", "20")
	reject("10", "20", "two", true, "newer_activity")
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	reject("10", "20", "two", true, "receipt_peer")
	putReadMessage(t, c, "different-sender", "30", 12000)
	c.store.BumpThread("20", 12001, "", "30")
	reject("10", "20", "different-sender", true, "receipt_peer")
	putReadMessage(t, c, "prior-second", "20", 12999)
	c.store.BumpThread("20", 13000, "", "20")
	reject("10", "20", "prior-second", true, "newer_activity")
}
