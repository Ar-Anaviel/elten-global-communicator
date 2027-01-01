// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"errors"
	"fmt"
	"reflect"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestEGKLocalRecipients(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	for id, name := range map[string]string{
		"30": "Łucja", "40": "Grupa", "50": "Prośba", "60": "Unknown", "70": "127001234",
		"80": "Inna grupa", "90": "Anna", "001": "Niepoprawny", "100": "Bot",
	} {
		c.store.UpsertContact(id, name, "")
	}
	c.store.EnsureThread("40", table.ENCRYPTED_OVER_WA_GROUP, folderInbox)
	c.store.EnsureThread("50", table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderRequests)
	c.store.EnsureThread("80", table.GROUP_THREAD, folderInbox)
	c.store.EnsureThread("100", table.AI_BOT, folderInbox)
	people, err := c.Recipients(t.Context(), "")
	if err != nil || len(people) != 2 || people[0].ID != "20" || people[0].ambiguous || people[1].ID != "30" {
		t.Fatalf("local search: %+v %v", people, err)
	}
	people, err = c.Recipients(t.Context(), "łu")
	if err != nil || len(people) != 1 || people[0].Name != "Łucja" || c.store.GetThread("30") != nil {
		t.Fatal("local search failed without network or created a thread")
	}
	for i := 0; i < 50; i++ {
		c.store.UpsertContact(fmt.Sprint(300+i), fmt.Sprintf("Kontakt %d", i), "")
	}
	if people, err = c.Recipients(t.Context(), ""); err != nil || len(people) != 30 {
		t.Fatal("unexpected recipient limit")
	}
}

func TestEGKExistingChatMatchesInbox(t *testing.T) {
	for _, kind := range []table.ThreadType{table.ONE_TO_ONE, table.ENCRYPTED_OVER_WA_ONE_TO_ONE} {
		c := rowFixture(t)
		c.store.SetThreadType("20", kind)
		find := func() (string, bool) {
			t.Helper()
			people, err := c.Recipients(t.Context(), "")
			if err != nil || len(people) == 0 {
				t.Fatal("person missing")
			}
			return people[0].ExistingChat()
		}
		rows, _ := c.RowList(40)
		if chat, ok := find(); !ok || chat == "" || len(rows) != 1 || rows[0]["id"] != chat {
			t.Fatal("existing conversation not mapped to inbox")
		}
		c.store.UpsertContact("21", "aNNa", "")
		if chat, ok := find(); ok || chat != "" {
			t.Fatal("namesakes must not offer a chat")
		}
		c.store.UpsertContact("21", "Zofia", "")
		if _, err := c.store.db.Exec("UPDATE threads SET last_activity=0 WHERE id='20'"); err != nil {
			t.Fatal(err)
		}
		if chat, ok := find(); ok || chat != "" {
			t.Fatal("thread outside the inbox treated as new or available")
		}
	}
}

func TestEGKSnapshotWithDirectChatOutsidePage(t *testing.T) {
	c := rowFixture(t)
	want, more := c.RowList(200)
	if len(want) != 1 || more {
		t.Fatal("wrong fixture")
	}
	for i := 1; i <= 200; i++ {
		c.store.PutThread(&threadRow{ID: fmt.Sprint(300 + i), Type: table.GROUP_THREAD, LastActivity: 11000 + int64(i), Folder: folderInbox})
	}
	base, more := c.RowList(200)
	if len(base) != 200 || !more {
		t.Fatal("normal page changed")
	}
	rows, more, err := c.Snapshot(200, "10", "20")
	if err != nil || len(rows) != 201 || more || !reflect.DeepEqual(rows[:200], base) || !reflect.DeepEqual(rows[200], want[0]) {
		t.Fatal("pinned direct chat replaced another chat, lost metadata or left a false next page")
	}
	c.store.PutThread(&threadRow{ID: "600", Type: table.ONE_TO_ONE, LastActivity: 8000, Folder: folderInbox})
	rows, more, err = c.Snapshot(200, "10", "20")
	if err != nil || len(rows) != 201 || !more || rows[200]["id"] != "20" {
		t.Fatal("lost remaining page")
	}
	for _, args := range [][2]string{{"", "20"}, {"10", ""}, {"99", "20"}} {
		if got, _, err := c.Snapshot(1, args[0], args[1]); !errors.Is(err, ErrAccount) || len(got) > 0 {
			t.Fatal("accepted incomplete or foreign account")
		}
	}
}

func TestEGKSnapshotExtraMustBeVisibleAndDirect(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	c.store.PutThread(&threadRow{ID: "21", Type: table.ONE_TO_ONE, LastActivity: 9000, Folder: folderInbox})
	c.store.PutThread(&threadRow{ID: "22", Type: table.GROUP_THREAD, LastActivity: 8000, Folder: folderInbox})
	c.store.PutThread(&threadRow{ID: "23", Type: table.ONE_TO_ONE, LastActivity: 7000, Folder: folderRequests})
	c.store.PutThread(&threadRow{ID: "24", Type: table.ONE_TO_ONE, LastActivity: 6000, Folder: folderArchived})
	base, _ := c.RowList(1)
	for _, id := range []string{"20", "22", "23", "24", "90", "999", "invalid"} {
		rows, more, err := c.Snapshot(1, "10", id)
		if err != nil || !more || !reflect.DeepEqual(rows, base) {
			t.Fatalf("unavailable or duplicate chat disrupted snapshot: %s", id)
		}
	}
	c.store.SetThreadType("21", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	rows, more, err := c.Snapshot(1, "10", "21")
	if err != nil || len(rows) != 2 || !more || rows[1]["e2ee"] != true {
		t.Fatal("missing encrypted direct chat")
	}
	c.store.EnsureParticipant("21", "99")
	if rows, _, err = c.Snapshot(1, "10", "21"); err != nil || !reflect.DeepEqual(rows, base) {
		t.Fatal("ambiguous participant added to snapshot")
	}
}

func TestEGKRemoteRecipients(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	c.store.UpsertContact("35", "Anna N.", "")
	c.store.UpsertContact("36", "Anna B.", "")
	person := func(id int64) *table.LSInsertSearchResult {
		return &table.LSInsertSearchResult{
			OtherUserId: id, Query: "anna", Type_: table.SearchTypeContact, DisplayName: "Anna",
			ContextLine: "Kraków", CanViewerMessage: true, ThreadType: table.ONE_TO_ONE,
		}
	}
	restricted, blocked, page, group, stale := person(35), person(36), person(37), person(38), person(39)
	restricted.IsRestrictedByViewer, blocked.CanViewerMessage = true, false
	page.Type_, group.ThreadType, stale.Query = table.SearchTypePage, table.ENCRYPTED_OVER_WA_GROUP, "old"
	remote := person(40)
	remote.Type_, remote.ContextLine = table.SearchTypeNonContact, "Gdańsk\n\u202ePolska"
	people := c.recipientResults("10", "Anna", []*table.LSInsertSearchResult{
		nil, person(10), person(20), person(20), restricted, blocked, page, group, stale, remote,
	})
	if len(people) != 2 || people[0].ID != "20" || people[0].Detail != "Kraków" ||
		people[1].ID != "40" || people[1].Detail != "Gdańsk Polska" {
		t.Fatalf("unsafe or duplicate people: %+v", people)
	}
	if c.store.ContactName("40") != "" || c.store.GetThread("40") != nil {
		t.Fatal("search persisted an unselected person")
	}
	if row, err := c.checkRecipient("10", people[1]); row != nil || err != nil {
		t.Fatal("new person is not eligible")
	}
}

func TestEGKRecipientMustStillBePrivate(t *testing.T) {
	for _, change := range []string{"group", "plain", "other", "request", "removed", "renamed", "sender", "duplicate"} {
		c := rowFixture(t)
		c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
		if change == "duplicate" {
			c.store.UpsertContact("21", "aNNa", "")
		}
		people, err := c.Recipients(t.Context(), "")
		if err != nil || len(people) == 0 {
			t.Fatal("missing local person")
		}
		p := people[0]
		if change != "duplicate" {
			if row, err := c.checkRecipient("10", p); err != nil || row == nil || row.ID != "20" {
				t.Fatal("existing private chat not resolved")
			}
		}
		want := ErrAccount
		switch change {
		case "group":
			c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
		case "plain":
			c.store.SetThreadType("20", table.ONE_TO_ONE)
			want = ErrEncryption
		case "other":
			c.store.EnsureParticipant("20", "35")
		case "request":
			c.store.SetThreadFolder("20", folderRequests)
		case "removed":
			c.store.DeleteThread("20")
		case "renamed":
			c.store.UpsertContact("20", "Ktoś inny", "")
		case "sender":
			c.account.ID = "11"
		}
		if _, err := c.checkRecipient("10", p); !errors.Is(err, want) {
			t.Fatalf("%s: got %v, want %v", change, err, want)
		}
	}
}
