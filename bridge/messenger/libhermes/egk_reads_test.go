// EGK adaptation of LibHermes, GNU AGPL v3.
package libhermes

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"
)

func (c *Core) readThrough(ctx context.Context, id, mid string, whole bool, publish func(context.Context, *threadRow, readPlan) error) (int, error) {
	n, _, err := c.readDetailed(ctx, c.selfID(), id, mid, whole, publish)
	return n, err
}

func putReadMessage(t *testing.T, c *Core, id, sender string, ts int64) {
	t.Helper()
	thread := c.store.GetThread("20")
	m := &messageRow{ID: id, ThreadID: thread.ID, SenderID: sender, Timestamp: ts, Text: "message"}
	if thread.Type.IsWhatsApp() {
		m.WAChat = thread.chatJID().String()
		m.WASender = waTypes.NewJID(sender, waTypes.MessengerServer).String()
	}
	if err := c.store.PutMessage(m); err != nil {
		t.Fatal(err)
	}
	c.store.BumpThread(thread.ID, ts, m.Text, sender)
}

func TestEGKLatestRetractionOnlyClearsTheActivityEstimate(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	check := func(want int, lastRead int64) {
		t.Helper()
		rows, _ := c.RowList(40)
		if len(rows) != 1 || rows[0]["unread"] != want || c.store.GetThread("20").LastRead != lastRead {
			t.Fatalf("expected %d unread and watermark %d, got %v", want, lastRead, rows)
		}
	}
	check(1, 5000)
	c.handleTable(&table.LSTable{LSDeleteThenInsertMessage: []*table.LSDeleteThenInsertMessage{
		{ThreadKey: 20, MessageId: "two", IsUnsent: true},
	}})
	check(0, 5000)
	c.store.Set(kvUnread+"20", "10100")
	check(1, 5000)
	c.store.Delete(kvUnread + "20")
	c.store.SetThreadHasMoreBefore("20", true)
	check(1, 5000)
	c.store.SetThreadLastRead("20", 8000)
	check(0, 8000)
	putReadMessage(t, c, "prior", "20", 9000)
	check(1, 8000)
	c.store.UnsendMessage("prior")
	putReadMessage(t, c, "a", "20", 10000)
	c.store.SetThreadSnippet("20", "", "20")
	check(1, 8000)
	c.store.UnsendMessage("a")
	check(0, 8000)
	c.store.SetThreadSnippet("20", "", "30")
	check(1, 8000)
	c.store.BumpThread("20", 11000, "", "20")
	check(1, 8000)
}

func TestEGKRetractionAsWholeChatReadBoundary(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	putReadMessage(t, c, "earlier", "20", 11000)
	putReadMessage(t, c, "last", "20", 12000)
	c.store.UnsendMessage("last")
	if _, _, err := c.ReadWithReason(t.Context(), c.Owner(), "20", "last", false); !errors.Is(err, ErrAccount) {
		t.Fatal("retraction triggered a read on focus")
	}
	sent := false
	n, err := c.readThrough(t.Context(), "20", "last", true, func(_ context.Context, _ *threadRow, p readPlan) error {
		sent = true
		if p.mark != 12000 || len(p.seen) != 1 || p.seen["earlier"] != 11000 || !slices.Equal(p.groups[waTypes.NewJID("20", waTypes.MessengerServer)], []string{"earlier"}) {
			t.Fatal("receipt included the retraction or missed prior messages")
		}
		return nil
	})
	if err != nil || n != 0 || !sent {
		t.Fatal("could not mark earlier messages read", err)
	}
}

func TestEGKReadThroughOwnLastAndEarlierPages(t *testing.T) {
	c := rowFixture(t)
	// A manual flag must survive an inferred read. Visiting messages
	// explicitly can still advance through that prefix.
	c.store.Set(kvUnread+"20", "10002")
	for i := 1; i <= 45; i++ {
		putReadMessage(t, c, fmt.Sprint(i), "20", 10000+int64(i))
	}
	putReadMessage(t, c, "mine", "10", 12000)
	c.reconcileStoredMessage(c.store.GetMessage("mine"))
	chats, _ := c.RowList(40)
	if chats[0]["preview"] != "mine" || chats[0]["unread"] != 46 {
		t.Fatalf("outgoing message obscured the unread prefix: %v", chats)
	}
	var plan readPlan
	send := func(_ context.Context, thread *threadRow, p readPlan) error {
		if thread.ID != "20" || len(p.groups) > 0 {
			t.Fatal("wrong destination or transport")
		}
		plan = p
		return nil
	}
	n, err := c.readThrough(t.Context(), "20", "43", false, send)
	if err != nil || n != 2 || plan.mark != 10043 || len(plan.seen) != 44 || plan.seen["two"] == 0 {
		t.Fatalf("wrong partial read: %d %v %+v", n, err, plan)
	}
	n, err = c.readThrough(t.Context(), "20", "mine", false, send)
	if err != nil || n != 0 || plan.mark != 12000 || len(plan.seen) != 2 || plan.seen["mine"] != 0 {
		t.Fatalf("own message must delimit an incoming prefix: %d %v %+v", n, err, plan)
	}
	putReadMessage(t, c, "another", "10", 13000)
	if n, _, err := c.ReadWithReason(t.Context(), c.Owner(), "20", "another", false); err != nil || n != 0 {
		t.Fatal("own message without earlier unread attempted a receipt")
	}
}

func TestEGKConfirmedReplyOnlyCoversEarlierMessages(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	insert := func(id string, at int64, sender int64) {
		t.Helper()
		c.handleTable(&table.LSTable{LSInsertMessage: []*table.LSInsertMessage{
			{ThreadKey: 20, MessageId: id, Text: id, SenderId: sender, TimestampMs: at},
		}})
	}
	insert("reply", 12000, 10)
	chats, _ := c.RowList(40)
	if len(chats) != 1 || chats[0]["unread"] != 0 {
		t.Fatalf("own reply left old unread rows: %v", chats)
	}
	insert("tied", 12000, 20)
	insert("later", 13500, 20)
	insert("old-reply", 10500, 10)
	insert("earlier", 11000, 20)
	chats, _ = c.RowList(40)
	if len(chats) != 1 || chats[0]["unread"] != 2 {
		t.Fatalf("late arrivals changed the reply boundary: %v", chats)
	}
	for id, want := range map[string]bool{"two": false, "earlier": false, "tied": true, "later": true} {
		row, _, _, err := c.MessageDetails("20", id)
		if err != nil || row["unread"] != want {
			t.Fatalf("unexpected read state for %s: %v %v", id, row, err)
		}
	}
}

func TestEGKRestoreReadPositions(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	putReadMessage(t, c, "mine", "10", 12000)
	putReadMessage(t, c, "later", "20", 14000)
	for _, row := range []*messageRow{
		{ID: "pending", Status: statusPending},
		{ID: "system", IsSystem: true},
		{ID: "retracted", IsUnsent: true},
		{ID: "call", Attachments: []storedAttachment{{apiAttachment: apiAttachment{Kind: kindCall}}}},
	} {
		row.SenderID, row.ThreadID, row.Timestamp = "10", "20", 18000
		if err := c.store.PutMessage(row); err != nil {
			t.Fatal(err)
		}
	}
	c.store.SetReadWatermark("20", "20", 17000)
	check := func(want int64) {
		t.Helper()
		if err := c.restoreReadPositions(t.Context(), ""); err != nil {
			t.Fatal(err)
		}
		if got := c.store.GetThread("20").LastRead; got != want {
			t.Fatalf("restored read position %d, want %d", got, want)
		}
	}
	c.store.Set(kvUnread+"20", "1")
	check(5000)
	c.store.Delete(kvUnread + "20")
	check(11999)
	c.store.SetReadWatermark("20", "10", 14000)
	check(14000)
}

func TestEGKReadFromOwnParticipantRow(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	putReadMessage(t, c, "newer", "20", 12000)
	sync := func(member, through int64) {
		c.handleTable(&table.LSTable{LSAddParticipantIdToGroupThread: []*table.LSAddParticipantIdToGroupThread{
			{ThreadKey: 20, ContactId: member, ReadWatermarkTimestampMs: through, ReadActionTimestampMs: 18000},
		}})
	}
	sync(20, 14000)
	sync(10, 10000)
	sync(10, 9000)
	if thread := c.store.GetThread("20"); thread.LastRead != 10000 || c.unreadCount(thread) != 1 {
		t.Fatal("participant refresh counted another reader, an old update or the action clock")
	}
	c.store.Set(kvUnread+"20", "1")
	sync(10, 12000)
	rows, _ := c.RowList(40)
	if len(rows) != 1 || rows[0]["unread"] != 1 || c.store.Get(kvUnread+"20") != "1" {
		t.Fatal("roster refresh erased a manual unread flag")
	}
}

func encryptedReadMessage(c *Core, id, sender string, ts int64) {
	event := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{
			MessageText: &waCommon.MessageText{Text: proto.String(id)},
		},
	})
	setLinkInfo(event, id, ts)
	event.Info.Chat = waTypes.NewJID("20", waTypes.GroupServer)
	event.Info.Sender = waTypes.NewJID(sender, waTypes.MessengerServer)
	c.storeFBMessageEvent(event, false)
}

func TestEGKOwnEncryptedReplyDoesNotReadItsWholeSecond(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	encryptedReadMessage(c, "before", "20", 11000)
	encryptedReadMessage(c, "same-second", "30", 12000)
	encryptedReadMessage(c, "reply", "10", 12500)
	encryptedReadMessage(c, "newer", "20", 13000)
	if thread := c.store.GetThread("20"); thread.LastRead != 11999 || c.unreadCount(thread) != 2 {
		t.Fatalf("encrypted reply has an unsafe read boundary: %+v", thread)
	}
	if err := c.restoreReadPositions(t.Context(), ""); err != nil {
		t.Fatal(err)
	}
	if thread := c.store.GetThread("20"); thread.LastRead != 11999 || c.unreadCount(thread) != 2 {
		t.Fatal("startup changed a same-second boundary")
	}
}

func TestEGKEncryptedReadBeforeMessage(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	event := encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90000, "late", "wrong-sender", "other")
	event.MessageSender = waTypes.NewJID("20", waTypes.MessengerServer)
	c.handleReceipt(event)
	c.handleReceipt(event)
	if len(c.earlyReads) != 2 {
		t.Fatal("duplicate receipts or a known message in another chat were retained")
	}
	c.store.Set(kvUnread+"20", "1")
	encryptedReadMessage(c, "newer", "20", 15000)
	encryptedReadMessage(c, "wrong-sender", "30", 14000)
	encryptedReadMessage(c, "late", "20", 12000)
	if thread := c.store.GetThread("20"); thread.LastRead != 12000 || c.unreadCount(thread) != 2 {
		t.Fatal("early receipt used the wrong sender, time or message")
	}
	if len(c.earlyReads) != 0 || c.store.Get(kvUnread+"20") == "" {
		t.Fatal("a stale receipt remains or a manual flag was lost")
	}
}

func TestEGKExpiredOrDeletedEarlyRead(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	c.handleReceipt(encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90000, "expired"))
	if len(c.earlyReads) != 1 {
		t.Fatal("missing queued receipt")
	}
	c.earlyReads[0].received = time.Now().Add(-earlyReadLifetime)
	encryptedReadMessage(c, "expired", "20", 12000)
	if thread := c.store.GetThread("20"); thread.LastRead != 5000 || c.unreadCount(thread) != 1 {
		t.Fatal("expired receipt was applied")
	}
	c.handleReceipt(encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90000, "removed"))
	c.removeThread("20")
	if len(c.earlyReads) != 0 {
		t.Fatal("a pending receipt outlived its chat")
	}
}

func TestEGKReadGroupTiesAndConcurrentArrival(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	if f, _, _, err := c.MessageDetails("20", "two"); err != nil || f["unread"] != false {
		t.Fatal("old plain history surfaced as unread in an encrypted thread")
	}
	putReadMessage(t, c, "a", "20", 12000)
	putReadMessage(t, c, "b", "30", 13000)
	putReadMessage(t, c, "c", "20", 13000)
	var plan readPlan
	send := func(_ context.Context, _ *threadRow, p readPlan) error {
		plan = p
		return nil
	}
	n, err := c.readThrough(t.Context(), "20", "b", false, send)
	if err != nil || n != 1 || plan.mark != 12999 || len(plan.groups) != 2 ||
		!slices.Equal(plan.groups[waTypes.NewJID("20", waTypes.MessengerServer)], []string{"a"}) ||
		!slices.Equal(plan.groups[waTypes.NewJID("30", waTypes.MessengerServer)], []string{"b"}) {
		t.Fatalf("wrong grouped receipts: %d %v %+v", n, err, plan)
	}
	n, err = c.readThrough(t.Context(), "20", "c", true, func(_ context.Context, _ *threadRow, p readPlan) error {
		if len(p.seen) != 1 || p.seen["c"] == 0 || p.mark != 13000 {
			t.Fatalf("receipt widened past the original target: %+v", p)
		}
		putReadMessage(t, c, "z", "30", 13000)
		putReadMessage(t, c, "next", "30", 14000)
		return nil
	})
	if err != nil || n != 2 {
		t.Fatalf("concurrent arrivals lost: %d %v", n, err)
	}
	for _, id := range []string{"a", "b", "c", "z", "next"} {
		f, _, _, err := c.MessageDetails("20", id)
		if err != nil || f["unread"] != (id == "z" || id == "next") {
			t.Fatalf("wrong read state for %s: %v %v", id, f, err)
		}
	}
	if n, err = c.readThrough(t.Context(), "20", "next", false, send); err != nil || n != 0 || len(plan.seen) != 2 {
		t.Fatalf("last message left unread: %d %v %+v", n, err, plan)
	}
	putReadMessage(t, c, "zz", "20", 14000)
	chats, _ := c.RowList(40)
	if chats[0]["unread"] != 1 {
		t.Fatalf("same-second arrival after the receipt lost: %v", chats)
	}
}

func TestEGKReadAlbumAsDisplayed(t *testing.T) {
	c := rowFixture(t)
	c.storeFBMessageEvent(albumEvent(t, "a", 22000, "album", 1), false)
	c.storeFBMessageEvent(albumEvent(t, "b", 12000, "album", 0), true)
	c.storeFBMessageEvent(albumEvent(t, "c", 22000, "album", 2), false)
	putReadMessage(t, c, "between", "20", 13000)
	var plan readPlan
	send := func(_ context.Context, _ *threadRow, p readPlan) error {
		plan = p
		return nil
	}
	n, err := c.readThrough(t.Context(), "20", "between", false, send)
	if err != nil || n != 1 || plan.mark != 11999 || len(plan.seen) != 1 || plan.seen["between"] == 0 {
		t.Fatalf("later album partially read: %d %v %+v", n, err, plan)
	}
	if _, err := c.readThrough(t.Context(), "20", "b", false, send); !errors.Is(err, ErrAccount) {
		t.Fatal("accepted an obsolete album anchor")
	}
	n, err = c.readThrough(t.Context(), "20", "c", false, send)
	if err != nil || n != 0 || plan.mark != 22000 || !slices.Equal(plan.groups[waTypes.EmptyJID], []string{"c", "a", "b"}) {
		t.Fatalf("album not acknowledged exactly once: %d %v %+v", n, err, plan)
	}
}

func TestEGKReadFailureKeepsLocalState(t *testing.T) {
	c := rowFixture(t)
	block := func(_ context.Context, _ *threadRow, _ readPlan) error {
		t.Fatal("invalid destination reached the transport")
		return nil
	}
	for _, dest := range [][2]string{{"20", ""}, {"20", "other"}, {"90", "other"}, {"20", "one"}} {
		if _, err := c.readThrough(t.Context(), dest[0], dest[1], true, block); !errors.Is(err, ErrAccount) {
			t.Fatalf("invalid destination accepted: %v", dest)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := c.readThrough(ctx, "20", "two", false, block); !errors.Is(err, context.Canceled) {
		t.Fatal("cancelled request accepted")
	}
	if _, err := c.readThrough(t.Context(), "20", "two", false, func(context.Context, *threadRow, readPlan) error {
		return context.DeadlineExceeded
	}); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("receipt failure ignored")
	}
	if thread := c.store.GetThread("20"); thread.LastRead != 5000 || c.unreadCount(thread) != 1 {
		t.Fatal("failed request advanced the watermark")
	}
}

func TestEGKReadSelfUsesMessageTime(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	putReadMessage(t, c, "a", "20", 12000)
	putReadMessage(t, c, "b", "30", 14000)
	c.handleReceipt(encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90000, "unknown", "other"))
	if c.store.GetThread("20").LastRead != 5000 {
		t.Fatal("unknown receipt affected a different thread")
	}
	c.handleReceipt(encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90000, "a"))
	if thread := c.store.GetThread("20"); thread.LastRead != 12000 || c.unreadCount(thread) != 1 {
		t.Fatal("receipt time overwrote a newer message")
	}
}

func TestEGKMarkReadKeepsAnExistingWatermark(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadLastRead("20", 10000)
	if n, _, err := c.ReadWithReason(t.Context(), c.Owner(), "20", "two", true); err != nil || n != 0 {
		t.Fatalf("repeated Ctrl+W made a read message unread: %d %v", n, err)
	}
}

func TestEGKReadSelfMergesTiedReceipts(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	for _, id := range []string{"a", "b", "c"} {
		putReadMessage(t, c, id, "20", 12000)
	}
	putReadMessage(t, c, "d", "30", 12000)
	check := func(unread ...string) {
		t.Helper()
		if got := c.unreadCount(c.store.GetThread("20")); got != len(unread) {
			t.Fatalf("expected unread %v, got %d", unread, got)
		}
		for _, id := range []string{"a", "b", "c", "d"} {
			row, _, _, err := c.MessageDetails("20", id)
			if err != nil || row["unread"] != slices.Contains(unread, id) {
				t.Fatalf("wrong state for %s: %v %v", id, row, err)
			}
		}
	}
	event := encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90000, "b", "a", "d")
	event.MessageSender = waTypes.NewJID("20", waTypes.MessengerServer)
	c.handleReceipt(event)
	check("c", "d")
	event.MessageIDs = []string{"a", "b", "c"}
	c.handleReceipt(event)
	check("d")
	c.handleReceipt(encryptedAck("10", waTypes.ReceiptTypeReadSelf, 90001, "d"))
	check()
	putReadMessage(t, c, "e", "30", 12000)
	check("e")
}

func TestEGKReadSelfDuringLocalRead(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	for _, id := range []string{"a", "b", "c", "d"} {
		putReadMessage(t, c, id, "20", 12000)
	}
	n, err := c.readThrough(t.Context(), "20", "b", false, func(_ context.Context, _ *threadRow, p readPlan) error {
		if !slices.Equal(p.groups[waTypes.NewJID("20", waTypes.MessengerServer)], []string{"b", "a"}) {
			t.Fatal("sender's latest ID must lead a batch")
		}
		c.handleReceipt(encryptedAck("10", waTypes.ReceiptTypeReadSelf, 13000, "c"))
		return nil
	})
	if err != nil || n != 1 || !c.messageUnread(c.store.GetThread("20"), "d", 12000) {
		t.Fatalf("concurrent read receipts failed to merge: %d %v", n, err)
	}
}

func TestEGKInboxReadCountsAtPageLimit(t *testing.T) {
	c := embeddedFixture(t)
	c.account = &apiAccount{ID: "10"}
	_, err := c.store.db.Exec(`
		WITH RECURSIVE seq(i) AS (SELECT 21 UNION ALL SELECT i+1 FROM seq WHERE i<220)
		INSERT INTO threads(id,name,last_activity,snippet_sender_id,last_read,thread_type)
		SELECT CAST(i AS TEXT),'chat',12000,'10',5000,? FROM seq;
		WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<10)
		INSERT INTO messages(id,thread_id,sender_id,timestamp,text,wa_sender,attachments)
		SELECT t.id||'-'||i,t.id,CASE WHEN i=10 THEN '10' ELSE t.id END, 6000+i,'sample',t.id||'@msgr',
			CASE WHEN i<=3 THEN '[{"egkAlbum":{"size":3,"index":'||(i-1)||',"id":"album"}}]' ELSE '[]' END
			FROM threads t CROSS JOIN seq`, table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	if err != nil {
		t.Fatal(err)
	}
	_, chats, _ := c.Inbox(200)
	start := time.Now()
	counts := c.inboxUnread(chats)
	elapsed := time.Since(start)
	if len(counts) != 200 {
		t.Fatalf("missing threads: %d", len(counts))
	}
	start = time.Now()
	rows, _ := c.RowList(200)
	t.Logf("200 threads, 2,000 messages, 200 albums: counts %v, full refresh %v", elapsed, time.Since(start))
	for _, row := range rows {
		if row["unread"] != 7 {
			t.Fatalf("imprecise album count: %v", row["unread"])
		}
	}
}
