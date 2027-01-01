// EGK adaptation of LibHermes, 2026-12-17. GNU AGPL v3.
package libhermes

import (
	"reflect"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func receiptFixture(t *testing.T) *Core {
	t.Helper()
	c := rowFixture(t)
	_, err := c.store.db.Exec(`
		UPDATE participants SET read_watermark=0;
		INSERT INTO messages(id,thread_id,sender_id,timestamp,text) VALUES ('three','20','10',12000,'last');
		UPDATE threads SET last_activity=12000,snippet_sender_id='10' WHERE id='20'`)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func encryptedAck(user string, kind waTypes.ReceiptType, ms int64, ids ...string) *events.Receipt {
	return &events.Receipt{
		MessageSource: waTypes.MessageSource{Chat: waTypes.NewJID("20", waTypes.GroupServer), Sender: waTypes.NewJID(user, waTypes.MessengerServer)},
		Type:          kind, Timestamp: time.UnixMilli(ms), MessageIDs: ids,
	}
}

func TestEGKEncryptedReceiptTimesArePerMessageAndRecipient(t *testing.T) {
	c := receiptFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	c.store.AddParticipant("20", "30", "Maja", 0)
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 15000, "one", "three"))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 16999, "one"))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 11999, "one"))
	c.handleWAEvent(encryptedAck("30", waTypes.ReceiptTypeDelivered, 13999, "one"))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeRead, 21000, "one"))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeRead, 22000, "one"))
	c.handleWAEvent(encryptedAck("30", waTypes.ReceiptTypeRead, 17000, "one"))
	c.handleWAEvent(encryptedAck("10", waTypes.ReceiptTypeRead, 23000, "three"))
	msg, r, _, err := c.MessageDetails("20", "one")
	want := MessageReceipts{
		Delivered: []string{"Anna", "Maja"}, DeliveredAt: []int64{11, 13},
		Readers: []Fields{{"name": "Anna", "time": int64(21)}, {"name": "Maja", "time": int64(17)}},
	}
	if err != nil || msg["status"] != "READ" || !reflect.DeepEqual(r, want) {
		t.Fatalf("group %v %+v %v", msg, r, err)
	}
	msg, r, _, err = c.MessageDetails("20", "three")
	if err != nil || msg["status"] != "DELIVERED" || len(r.Readers) != 0 || !reflect.DeepEqual(r.DeliveredAt, []int64{15}) {
		t.Fatal("read of one item leaked to a different message", msg, r, err)
	}
	rows, _ := c.RowList(40)
	history, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || rows[0]["last_status"] != "DELIVERED" || history[2]["status"] != "DELIVERED" {
		t.Fatal("receipt missing in previews", rows, history, err)
	}
}

func TestEGKReceiptMissingTimeAndUnrelatedEvents(t *testing.T) {
	c := receiptFixture(t)
	foreign := encryptedAck("20", waTypes.ReceiptTypeDelivered, 8000, "one")
	foreign.Chat = waTypes.NewJID("90", waTypes.GroupServer)
	c.handleWAEvent(foreign)
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeRead, 16000))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeRead, 17000, "two"))
	own := encryptedAck("20", waTypes.ReceiptTypeDelivered, 19000, "one")
	own.IsFromMe = true
	c.handleWAEvent(own)
	for _, id := range []string{"one", "two"} {
		_, r, _, err := c.MessageDetails("20", id)
		if err != nil || len(r.Readers)+len(r.Delivered) != 0 {
			t.Fatal("foreign receipt", id, r, err)
		}
	}
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 0, "one"))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeRead, 0, "one"))
	_, r, _, err := c.MessageDetails("20", "one")
	if err != nil || !reflect.DeepEqual(r.DeliveredAt, []int64{0}) || len(r.Readers) != 1 || r.Readers[0]["time"] != nil {
		t.Fatal("missing timestamp did not remain unknown", r, err)
	}
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 11000, "one"))
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 0, "one"))
	_, r, _, _ = c.MessageDetails("20", "one")
	if !reflect.DeepEqual(r.DeliveredAt, []int64{11}) {
		t.Fatal("missing timestamp replaced known time", r)
	}
}

func TestEGKLightSpeedWatermarksAreNotEventTimes(t *testing.T) {
	c := receiptFixture(t)
	c.handleTable(&table.LSTable{
		LSUpdateDeliveryReceipt: []*table.LSUpdateDeliveryReceipt{
			{ThreadKey: 20, ContactId: 20, DeliveredWatermarkTimestampMs: 12000},
			{ThreadKey: 20, ContactId: 20, DeliveredWatermarkTimestampMs: 7500},
		},
		LSUpdateReadReceipt: []*table.LSUpdateReadReceipt{
			{ThreadKey: 20, ContactId: 20, ReadWatermarkTimestampMs: 12000, ReadActionTimestampMs: 21500},
		},
	})
	for _, id := range []string{"one", "three"} {
		msg, r, _, err := c.MessageDetails("20", id)
		if err != nil || msg["status"] != "READ" || len(r.Readers) != 1 || !reflect.DeepEqual(r.DeliveredAt, []int64{0}) {
			t.Fatal("watermark status missing", id, r, err)
		}
		if id == "one" && r.Readers[0]["time"] != nil || id == "three" && r.Readers[0]["time"] != int64(21) {
			t.Fatal("wrong time", id, r)
		}
	}
}

func TestEGKInitialParticipantReceiptAndCleanup(t *testing.T) {
	c := receiptFixture(t)
	c.handleTable(&table.LSTable{LSAddParticipantIdToGroupThread: []*table.LSAddParticipantIdToGroupThread{{
		ThreadKey: 20, ContactId: 30, Nickname: "Maja", ReadWatermarkTimestampMs: 7500,
		ReadActionTimestampMs: 11000, DeliveredWatermarkTimestampMs: 12000,
	}}})
	_, r, _, err := c.MessageDetails("20", "one")
	if err != nil || !reflect.DeepEqual(r.Readers, []Fields{{"name": "Maja", "time": int64(11)}}) {
		t.Fatal("initial read action", r, err)
	}
	msg, r, _, err := c.MessageDetails("20", "three")
	if err != nil || msg["status"] != "DELIVERED" || !reflect.DeepEqual(r.DeliveredAt, []int64{0}) {
		t.Fatal("initial delivery watermark", msg, r, err)
	}
	c.store.UnsendMessage("one")
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeRead, 15000, "three"))
	c.store.DeleteMessage("three")
	var count int
	if err := c.store.db.QueryRow("SELECT COUNT(*) FROM message_receipts").Scan(&count); err != nil || count != 0 {
		t.Fatal("retained receipt after deletion", count, err)
	}
}

func TestEGKExistingStoreReceiptMigration(t *testing.T) {
	c := rowFixture(t)
	db := c.store.db
	if _, err := db.Exec("DROP TABLE message_receipts; ALTER TABLE participants DROP COLUMN delivered_watermark"); err != nil {
		t.Fatal(err)
	}
	if err := initStoreSchema(t.Context(), db); err != nil {
		t.Fatal(err)
	}
	msg, r, _, err := c.MessageDetails("20", "one")
	if err != nil || msg["status"] != "READ" || len(r.Readers) != 1 || r.Readers[0]["time"] != nil || len(r.Delivered) != 0 {
		t.Fatal("upgrading an existing history changed old receipts", msg, r, err)
	}
	c.handleWAEvent(encryptedAck("20", waTypes.ReceiptTypeDelivered, 14000, "one"))
	if err := initStoreSchema(t.Context(), db); err != nil {
		t.Fatal(err)
	}
	_, r, _, err = c.MessageDetails("20", "one")
	if err != nil || !reflect.DeepEqual(r.DeliveredAt, []int64{14}) {
		t.Fatal("receipt lost after schema reopen", r, err)
	}
}

func TestEGKReadActionNeedsAnUnambiguousTarget(t *testing.T) {
	c := receiptFixture(t)
	if err := c.store.PutMessage(&messageRow{ID: "duplicate", ThreadID: "20", SenderID: "10", Timestamp: 12000}); err != nil {
		t.Fatal(err)
	}
	c.handleTable(&table.LSTable{LSUpdateReadReceipt: []*table.LSUpdateReadReceipt{
		{ThreadKey: 20, ContactId: 20, ReadWatermarkTimestampMs: 12000, ReadActionTimestampMs: 23000},
	}})
	for _, id := range []string{"three", "duplicate"} {
		msg, r, _, err := c.MessageDetails("20", id)
		if err != nil || msg["status"] != "READ" || len(r.Readers) != 1 || r.Readers[0]["time"] != nil {
			t.Fatal("ambiguous timestamp", id, r, err)
		}
	}
}
