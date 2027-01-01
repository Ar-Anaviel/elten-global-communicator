// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func (c *Core) Inbox(limit int) (string, []apiConversation, bool) {
	return c.inbox(limit, "")
}

func (c *Core) RowList(limit int) ([]Fields, bool) {
	rows, more, _ := c.Snapshot(limit, "", "")
	return rows, more
}

func rowFixture(t *testing.T) *Core {
	t.Helper()
	c := embeddedFixture(t)
	c.account = &apiAccount{ID: "10", Name: "Ewa"}
	now := time.Now().UnixMilli()
	_, err := c.store.db.Exec(`
 INSERT INTO contacts(id,name) VALUES ('20','Anna'),('10','Ewa');
 INSERT INTO threads(id,name,last_activity,snippet_sender_id,last_read,has_more_before) VALUES('20','Anna',10000,'20',5000,0);
 INSERT INTO threads(id,name,last_activity,folder) VALUES('90','hidden',11000,'spam');
 INSERT INTO participants(thread_id,user_id,read_watermark) VALUES('20','20',9000);
 INSERT INTO messages(id,thread_id,sender_id,timestamp,text) VALUES ('one','20','10',7500,'first'), ('two','20','20',10000,'second');
 INSERT INTO messages(id,thread_id,sender_id,timestamp,text) VALUES('other','90','20',?,'hidden')`, now)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestEGKRowEncryptionBelongsToTheThread(t *testing.T) {
	c := rowFixture(t)
	for _, test := range []struct {
		kind  table.ThreadType
		group bool
		e2ee  bool
	}{
		{table.ENCRYPTED_OVER_WA_GROUP, true, true},
		{table.GROUP_THREAD, true, false},
		{table.ONE_TO_ONE, false, false},
		{table.ENCRYPTED_OVER_WA_ONE_TO_ONE, false, true},
	} {
		c.store.SetThreadType("20", test.kind)
		rows, _ := c.RowList(40)
		if len(rows) != 1 || rows[0]["e2ee"] != test.e2ee || rows[0]["group"] != test.group {
			t.Fatalf("wrong protection for %v: %v", test.kind, rows)
		}
	}
}

func TestEGKRowsAndWatermarks(t *testing.T) {
	c := rowFixture(t)
	list, more := c.RowList(40)
	if more || len(list) != 1 || list[0]["title"] != "Anna" || list[0]["last_sender"] != "Anna" || list[0]["preview"] != "two" || list[0]["unread"] != 1 {
		t.Fatalf("%v", list)
	}
	rows, cursor, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) != 2 || rows[0]["status"] != "READ" || rows[1]["unread"] != true || cursor != "" {
		t.Fatalf("%v %q %v", rows, cursor, err)
	}
	item, receipts, _, err := c.MessageDetails("20", "one")
	if err != nil || item["id"] != "one" || len(receipts.Readers) != 1 || receipts.Readers[0]["name"] != "Anna" || receipts.Readers[0]["time"] != nil {
		t.Fatal("readers not mapped")
	}
	if _, _, _, err = c.MessageDetails("20", "other"); !errors.Is(err, ErrAccount) {
		t.Fatal("foreign message")
	}
	if c.Visible("90") {
		t.Fatal("spam in inbox")
	}
	if _, err = c.Send(t.Context(), "20", "hello", "other"); !errors.Is(err, ErrAccount) {
		t.Fatal("wrong chat reply")
	}
	if err = c.Edit(t.Context(), "20", "two", "hello"); !errors.Is(err, ErrAccount) {
		t.Fatal("foreign sender")
	}
	if _, _, err = c.ReadWithReason(t.Context(), c.Owner(), "20", "one", true); !errors.Is(err, ErrAccount) {
		t.Fatal("stale mark read")
	}
	if n, _, err := c.ReadWithReason(t.Context(), c.Owner(), "20", "one", false); err != nil || n != 1 {
		t.Fatal("an own message with no earlier unread should be a no-op")
	}
}

func TestEGKHistoryCursorRequiresOlderContent(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	for i := 0; i < 38; i++ {
		putReadMessage(t, c, strconv.Itoa(i), "20", 11000+int64(i))
	}
	check := func(count int, cursor string) {
		t.Helper()
		rows, next, err := c.HistoryRows(t.Context(), "20", 0)
		if err != nil || len(rows) != count || next != cursor {
			t.Fatalf("got %d rows, cursor %q, err %v", len(rows), next, err)
		}
	}
	check(40, "")
	putReadMessage(t, c, "same-time", "20", 7500)
	check(41, "")
	c.store.SetThreadHasMoreBefore("20", true)
	check(41, "7500")
	c.store.SetThreadHasMoreBefore("20", false)
	putReadMessage(t, c, "older", "20", 7000)
	check(41, "7500")
	older, cursor, err := c.HistoryRows(t.Context(), "20", 7500)
	if err != nil || len(older) != 1 || older[0]["id"] != "older" || cursor != "" {
		t.Fatal("lost the older page", err)
	}
	c.store.UnsendMessage("older")
	check(41, "7500")
	older, cursor, err = c.HistoryRows(t.Context(), "20", 7500)
	if err != nil || len(older) != 1 || older[0]["id"] != "older" || older[0]["deleted"] != true || cursor != "" {
		t.Fatal("lost the retracted message on the last page")
	}
}

func TestEGKEditTimeWindow(t *testing.T) {
	now := time.UnixMilli(1_770_000_000_000)
	for _, test := range []struct {
		age  time.Duration
		want bool
	}{
		{-time.Millisecond, false},
		{0, true},
		{15*time.Minute - time.Millisecond, true},
		{15 * time.Minute, false},
	} {
		item := apiMessage{IsFromMe: true, Text: "hello", Timestamp: now.Add(-test.age).UnixMilli()}
		if item.canEdit(now) != test.want {
			t.Errorf("age %v: want eligibility %t", test.age, test.want)
		}
	}
}

func TestEGKEditMatchesProjectionAndRechecksEligibility(t *testing.T) {
	c := rowFixture(t)
	now := time.Now()
	for _, test := range []struct {
		name string
		edit func(*messageRow)
		want error
	}{
		{"own text", func(m *messageRow) {}, errNotConnected},
		{"attachment", func(m *messageRow) { m.Attachments = []storedAttachment{{}} }, ErrAccount},
		{"empty", func(m *messageRow) { m.Text = "" }, ErrAccount},
		{"system", func(m *messageRow) { m.IsSystem = true }, ErrAccount},
		{"unsent", func(m *messageRow) { m.IsUnsent = true }, ErrAccount},
		{"other", func(m *messageRow) { m.SenderID = "20" }, ErrAccount},
		{"future", func(m *messageRow) { m.Timestamp = now.Add(time.Hour).UnixMilli() }, ErrAccount},
		{"expired", func(m *messageRow) { m.Timestamp = now.Add(-15 * time.Minute).UnixMilli() }, ErrAccount},
	} {
		m := &messageRow{ID: test.name, ThreadID: "20", SenderID: "10", Text: "saved", Timestamp: now.UnixMilli()}
		test.edit(m)
		if err := c.store.PutMessage(m); err != nil {
			t.Fatal(err)
		}
		row, _ := c.projectMessage(c.store.GetThread("20"), m.toAPI(c.selfID(), nil))
		canEdit, hasPermission := row["can_edit"].(bool)
		if hasPermission == m.IsUnsent || canEdit != (test.want == errNotConnected) {
			t.Errorf("wrong edit availability: %s", test.name)
		}
		if err := c.Edit(t.Context(), "20", m.ID, "changed"); err != test.want {
			t.Errorf("%s: got %v, want %v", test.name, err, test.want)
		}
		if stored := c.store.GetMessage(m.ID); stored.Text != m.Text || stored.IsEdited {
			t.Errorf("failed edit changed %s", test.name)
		}
	}
}

func TestEGKProjectionDoesNotExposeMediaSecrets(t *testing.T) {
	c := rowFixture(t)
	item := apiMessage{ID: "new", ThreadID: "20", SenderID: "20", Timestamp: 12000, ReplyTo: &apiReply{MessageID: "one"}, Attachments: []apiAttachment{{Kind: kindAudio, MimeType: "audio/ogg", URL: "private-url", LocalPath: "private-path"}}}
	f, _ := c.projectMessage(c.store.GetThread("20"), item)
	b, _ := json.Marshal(f)
	if strings.Contains(string(b), "private-") || f["voice"] != nil || f["media"].(Fields)["kind"] != "voice" ||
		f["reply_to"] != "one" || f["downloadable"] != false {
		t.Fatal("unsafe or incomplete attachment")
	}
	item.Attachments[0].selection = mediaSelection{message: item.ID, downloadable: true}
	f, _ = c.projectMessage(c.store.GetThread("20"), item)
	if f["voice"] != true || f["downloadable"] != true || f["media_token"] != nil {
		t.Fatal("playback missing for an available recording")
	}
	item.Attachments[0].selection.token = strings.Repeat("a", 32)
	item.ID = "pending:new"
	item.Attachments[0].selection.message = item.ID
	f, _ = c.projectMessage(c.store.GetThread("20"), item)
	if f["voice"] != true || f["forward_token"] != nil || f["media_token"] != item.Attachments[0].selection.token {
		t.Fatal("a voice message without forwarding needs its own media selector")
	}
	item.IsUnsent = true
	f, _ = c.projectMessage(c.store.GetThread("20"), item)
	if len(f) != 5 || f["deleted"] != true || f["downloadable"] != nil || f["media_token"] != nil || f["can_react"] != nil {
		t.Fatal("revoked message")
	}
}

func TestEGKSingleFileAvailabilityMatchesSelection(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	for _, test := range []struct {
		url  string
		want bool
	}{
		{"", false},
		{"https://example.test/unavailable", false},
		{"https://cdn.fbsbx.com/available", true},
	} {
		row := &messageRow{ID: "image", ThreadID: "20", SenderID: "20", Timestamp: 12000, Text: "caption",
			Attachments: []storedAttachment{{apiAttachment: apiAttachment{ID: "photo", Kind: kindImage, URL: test.url}}}}
		if err := c.store.PutMessage(row); err != nil {
			t.Fatal(err)
		}
		f, _, _, err := c.MessageDetails("20", row.ID)
		if err != nil || f["text"] != row.Text || f["attachment"] != true || f["media"].(Fields)["kind"] != "photo" ||
			f["downloadable"] != test.want || f["forwardable"] != true {
			t.Fatal("wrong caption, file availability or native forwarding", f, err)
		}
		if _, err := c.selectMedia("20", row.ID, ""); (err == nil) != test.want {
			t.Fatal("selection differs from message details", err)
		}
		if test.want && f["media_token"] != row.mediaSelection(0).token || !test.want && f["media_token"] != nil {
			t.Fatal("wrong media selector for a single file")
		}
	}
}

func TestEGKHistoryKeyStaysInMemory(t *testing.T) {
	c := rowFixture(t)
	if c.HistoryReady() {
		t.Fatal("history unexpectedly ready")
	}
	c.store.Set("egk.history", `{"user_id":11,"device":{"id":"a","backup_id":"test"}}`)
	if c.HistoryReady() {
		t.Fatal("foreign history")
	}
}
