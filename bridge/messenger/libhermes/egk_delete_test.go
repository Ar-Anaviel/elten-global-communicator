// SPDX-License-Identifier: AGPL-3.0-only
package libhermes

import (
	"context"
	"errors"
	"reflect"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func deleteFixture(t *testing.T, kind table.ThreadType, mid, sender string) (*Core, *messageRow) {
	t.Helper()
	c := rowFixture(t)
	c.cli = &messagix.Client{}
	c.store.SetThreadType("20", kind)
	m := &messageRow{ID: mid, SenderID: sender, ThreadID: "20", Timestamp: 12000, Text: "before"}
	if kind.IsWhatsApp() {
		m.WAChat = c.store.GetThread("20").chatJID().String()
		m.WASender = waTypes.NewJID(sender, waTypes.MessengerServer).String()
	}
	if err := c.store.PutMessage(m); err != nil {
		t.Fatal(err)
	}
	return c, m
}

func checkDeleteOptions(t *testing.T, c *Core, mid string, me, everyone bool) string {
	t.Helper()
	row, _, _, err := c.MessageDetails("20", mid)
	if err != nil || row["can_delete_me"] != me || row["can_delete_everyone"] != everyone {
		t.Fatal("unexpected permissions", err, row["can_delete_me"], row["can_delete_everyone"])
	}
	rev, exists := row["delete_revision"].(string)
	if exists != (me || everyone) || exists && len(rev) != 32 {
		t.Fatal("invalid revision")
	}
	page, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range page {
		if f["id"] == mid && f["can_delete_me"] == me && f["can_delete_everyone"] == everyone &&
			f["delete_revision"] == row["delete_revision"] {
			return rev
		}
	}
	t.Fatal("history differs from info")
	return ""
}

func TestEGKDeleteLightSpeed(t *testing.T) {
	for _, test := range []struct {
		kind          table.ThreadType
		sender, scope string
	}{
		{table.ONE_TO_ONE, "10", "me"}, {table.GROUP_THREAD, "20", "me"},
		{table.GROUP_THREAD, "10", "everyone"}, {table.ENCRYPTED_OVER_WA_ONE_TO_ONE, "10", "me"},
	} {
		c, m := deleteFixture(t, test.kind, "mid.123", test.sender)
		m.WAChat, m.WASender = "", "" // Including plain history before cutover.
		if err := c.store.PutMessage(m); err != nil {
			t.Fatal(err)
		}
		rev := checkDeleteOptions(t, c, m.ID, true, test.sender == "10")
		attempts := 0
		err := c.deleteMessage(t.Context(), "10", "20", m.ID, test.scope, rev,
			func(_ context.Context, task socket.Task) (*table.LSTable, error) {
				attempts++
				if test.scope == "me" {
					d, ok := task.(*socket.DeleteMessageMeOnlyTask)
					if !ok || d.ThreadKey != 20 || d.MessageId != m.ID || d.GetLabel() != "155" {
						t.Fatal("wrong task for local removal")
					}
					return &table.LSTable{LSDeleteMessage: []*table.LSDeleteMessage{{ThreadKey: 20, MessageId: m.ID}}}, nil
				}
				d, ok := task.(*socket.DeleteMessageTask)
				if !ok || d.MessageId != m.ID || d.GetLabel() != "33" {
					t.Fatal("wrong unsend task")
				}
				return &table.LSTable{LSDeleteThenInsertMessage: []*table.LSDeleteThenInsertMessage{{ThreadKey: 20, MessageId: m.ID, IsUnsent: true}}}, nil
			}, nil)
		stored := c.store.GetMessage(m.ID)
		if err != nil || attempts != 1 || (test.scope == "me") != (stored == nil) ||
			stored != nil && (!stored.IsUnsent || stored.Text != "") || c.store.GetMessage("two") == nil {
			t.Fatal("incorrect removal", test.scope, err)
		}
		info, _, _, err := c.MessageDetails("20", m.ID)
		if test.scope == "me" {
			if !errors.Is(err, ErrAccount) || info != nil {
				t.Fatal("local removal left a placeholder")
			}
		} else if err != nil || !reflect.DeepEqual(info, Fields{"id": m.ID, "mine": true, "time": int64(12), "sender": "Ewa", "deleted": true}) {
			t.Fatal("missing or unsafe outgoing placeholder")
		}
	}
}

func TestEGKRetractedRows(t *testing.T) {
	for _, kind := range []table.ThreadType{table.GROUP_THREAD, table.ENCRYPTED_OVER_WA_GROUP} {
		c, m := deleteFixture(t, kind, "900", "20")
		c.store.BumpThread("20", m.Timestamp, "before", "20")
		c.store.SetReaction(m.ID, "10", "👍", 12345)
		if kind.IsWhatsApp() {
			target := changeTarget{thread: c.store.GetThread("20"), message: m}
			evt := &events.FBMessage{Message: target.revoke("20")}
			setLinkInfo(evt, "revoke", 18000)
			evt.Info.Chat = target.thread.chatJID()
			evt.Info.Sender = waTypes.NewJID("20", waTypes.MessengerServer)
			c.storeFBMessageEvent(evt, false)
			encryptedReadMessage(c, m.ID, "20", m.Timestamp)
			if c.store.GetThread("20").Snippet != "" {
				t.Fatal("duplicate restored a retracted preview")
			}
		} else {
			c.handleTable(&table.LSTable{LSDeleteThenInsertMessage: []*table.LSDeleteThenInsertMessage{
				{ThreadKey: 20, MessageId: m.ID, IsUnsent: true},
			}})
		}
		want := Fields{"id": m.ID, "mine": false, "sender": "Anna", "time": int64(12), "deleted": true}
		info, receipts, index, err := c.MessageDetails("20", m.ID)
		if err != nil || !reflect.DeepEqual(want, info) || !reflect.DeepEqual(receipts, MessageReceipts{}) || index != -1 || c.HasMessage("20", m.ID) {
			t.Fatal("invalid incoming placeholder", err)
		}
		page, _, err := c.HistoryRows(t.Context(), "20", 0)
		if err != nil || len(page) != 3 || !reflect.DeepEqual(want, page[2]) {
			t.Fatal("history and info disagree", err)
		}
		if err := c.React(t.Context(), "20", m.ID, "👍"); !errors.Is(err, ErrAccount) {
			t.Fatal("could react to a retraction")
		}
		for i := int64(1); i <= 45; i++ {
			putReadMessage(t, c, id64(i), "20", 20000+i)
		}
		c.store.UnsendMessage("other")
		rows, _, err := c.Snapshot(40, "10", "20")
		if err != nil || len(rows) != 1 || !reflect.DeepEqual(rows[0]["removed_messages"], []Fields{want}) || rows[0]["states"] != nil {
			t.Fatal("missing or unscoped retraction outside newest page", err)
		}
		rows, _ = c.RowList(40)
		if rows[0]["removed_messages"] != nil {
			t.Fatal("inactive chat received retraction history")
		}
	}
}

func TestEGKDeleteEncrypted(t *testing.T) {
	for _, kind := range []table.ThreadType{table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP} {
		c, m := deleteFixture(t, kind, "900", "10")
		rev := checkDeleteOptions(t, c, m.ID, false, true)
		if err := c.deleteMessage(t.Context(), "10", "20", m.ID, "me", rev, nil, nil); !errors.Is(err, ErrDeleteUnsupported) {
			t.Fatal("encrypted removal for me was not refused")
		}
		for _, fail := range []bool{true, false} {
			attempts := 0
			err := c.deleteMessage(t.Context(), "10", "20", m.ID, "everyone", rev, nil,
				func(_ context.Context, target changeTarget, msg *waConsumerApplication.ConsumerApplication) error {
					attempts++
					key := msg.GetPayload().GetApplicationData().GetRevoke().GetKey()
					if !target.encrypted() || !key.GetFromMe() || key.GetID() != m.ID || key.GetRemoteJID() != m.WAChat ||
						(kind == table.ENCRYPTED_OVER_WA_GROUP) != (key.GetParticipant() == m.WASender) {
						t.Fatal("incorrect encrypted revoke")
					}
					if fail {
						return context.DeadlineExceeded
					}
					return nil
				})
			if attempts != 1 || fail != errors.Is(err, errDeleteUnconfirmed) || c.HasMessage("20", m.ID) != fail {
				t.Fatal("incorrect encrypted outcome", err)
			}
		}
		c, m = deleteFixture(t, kind, "901", "20")
		checkDeleteOptions(t, c, m.ID, false, false)
		m.SenderID = "10" // A stale sender address must not authorise a revoke.
		if err := c.store.PutMessage(m); err != nil {
			t.Fatal(err)
		}
		checkDeleteOptions(t, c, m.ID, false, false)
		m.WAChat, m.WASender = "", ""
		if err := c.store.PutMessage(m); err != nil {
			t.Fatal(err)
		}
		checkDeleteOptions(t, c, m.ID, false, false)
	}
}

func TestEGKDeleteRevalidatesContentAndRights(t *testing.T) {
	c, m := deleteFixture(t, table.GROUP_THREAD, "chosen", "10")
	rev := checkDeleteOptions(t, c, m.ID, true, true)
	reject := func(owner, chat, scope, revision string) {
		t.Helper()
		if err := c.deleteMessage(t.Context(), owner, chat, m.ID, scope, revision, nil, nil); err == nil {
			t.Fatal("stale or forbidden selection")
		}
	}
	reject("11", "20", "everyone", rev)
	reject("10", "90", "me", rev)
	reject("10", "20", "unknown", rev)
	reject("10", "20", "everyone", "")
	if err := c.deleteMessage(t.Context(), "10", "20", "two", "everyone",
		checkDeleteOptions(t, c, "two", true, false), nil, nil); !errors.Is(err, ErrDeleteUnsupported) {
		t.Fatal("foreign message could be revoked")
	}
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	reject("10", "20", "me", rev)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	page := &table.LSTable{LSUpsertMessage: []*table.LSUpsertMessage{{ThreadKey: 20, MessageId: m.ID, SenderId: 10, CannotUnsendReason: table.DENY_BLOB_ATTACHMENT}}}
	c.wrapMessages(page)
	checkDeleteOptions(t, c, m.ID, true, false)
	checkDeleteOptions(t, c, "one", true, true)
	reject("10", "20", "everyone", rev)
	page.LSUpsertMessage[0].CannotUnsendReason = table.CAN_UNSEND
	c.wrapMessages(page)
	checkDeleteOptions(t, c, m.ID, true, true)
	c.updateUnsendLimits(&table.LSTable{LSDeleteThenInsertThread: []*table.LSDeleteThenInsertThread{{ThreadKey: 20, CannotUnsendReason: 1}}})
	c.updateUnsendLimits(&table.LSTable{LSUpdateOrInsertThread: []*table.LSUpdateOrInsertThread{{ThreadKey: 20}}})
	checkDeleteOptions(t, c, m.ID, true, false)
	reject("10", "20", "everyone", rev)
	c.updateUnsendLimits(&table.LSTable{LSSetThreadCannotUnsendReason: []*table.LSSetThreadCannotUnsendReason{{ThreadKey: 20}}})
	checkDeleteOptions(t, c, m.ID, true, true)
	c.updateUnsendLimits(&table.LSTable{LSUpdateOrInsertThread: []*table.LSUpdateOrInsertThread{{ThreadKey: 20, UnsendLimitMs: 2000}}})
	reject("10", "20", "everyone", rev)
	c.store.SetReaction(m.ID, "20", "👍", 12345)
	if checkDeleteOptions(t, c, m.ID, true, false) != rev {
		t.Fatal("reaction invalidated selection")
	}
	m.Text, m.IsEdited = "after", true
	if err := c.store.PutMessage(m); err != nil {
		t.Fatal(err)
	}
	reject("10", "20", "me", rev)
	m.Attachments = []storedAttachment{{apiAttachment: apiAttachment{Kind: kindImage}, Album: &albumPart{ID: "group", Size: 2}}}
	if err := c.store.PutMessage(m); err != nil {
		t.Fatal(err)
	}
	checkDeleteOptions(t, c, m.ID, false, false)
}

func TestEGKDeleteRequiresMatchingAcknowledgement(t *testing.T) {
	c, m := deleteFixture(t, table.ONE_TO_ONE, "chosen", "10")
	rev := checkDeleteOptions(t, c, m.ID, true, true)
	removed := []*table.LSDeleteMessage{{ThreadKey: 20, MessageId: m.ID}}
	unsent := []*table.LSDeleteThenInsertMessage{{ThreadKey: 20, MessageId: m.ID, IsUnsent: true}}
	if confirmedDelete(&table.LSTable{LSDeleteThenInsertMessage: unsent}, 20, m.ID, "me") {
		t.Fatal("a revoke cannot acknowledge a local removal")
	}
	for _, ack := range []*table.LSTable{nil, {}, {LSDeleteMessage: removed}, {LSDeleteMessage: removed, LSDeleteThenInsertMessage: unsent},
		{LSDeleteThenInsertMessage: unsent, LSHandleFailedTask: []*table.LSHandleFailedTask{{}}},
		{LSDeleteThenInsertMessage: []*table.LSDeleteThenInsertMessage{{ThreadKey: 21, MessageId: m.ID, IsUnsent: true}}},
		{LSDeleteThenInsertMessage: []*table.LSDeleteThenInsertMessage{{ThreadKey: 20, MessageId: "other", IsUnsent: true}}}} {
		err := c.deleteMessage(t.Context(), "10", "20", m.ID, "everyone", rev,
			func(context.Context, socket.Task) (*table.LSTable, error) { return ack, nil }, nil)
		if !errors.Is(err, errDeleteUnconfirmed) || !c.HasMessage("20", m.ID) {
			t.Fatal("unconfirmed deletion modified the local message")
		}
	}
}
