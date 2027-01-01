// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func embeddedFixture(t *testing.T) *Core {
	t.Helper()
	open := func() *sql.DB {
		db, err := sql.Open("sqlite", "file::memory:?_pragma=foreign_keys(1)&_pragma=temp_store(2)&_pragma=trusted_schema(0)")
		if err != nil {
			t.Fatal(err)
		}
		db.SetMaxOpenConns(1)
		t.Cleanup(func() { db.Close() })
		return db
	}
	c, err := Embedded(t.Context(), open(), open())
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestEGKOwnSnippetPrefix(t *testing.T) {
	c := embeddedFixture(t)
	thread := &threadRow{ID: "100", Type: table.GROUP_THREAD, SnippetSenderID: "101", Snippet: "Ty: test: test"}
	if c.store.Conversation(thread, "101").Snippet != "test: test" {
		t.Fatal("own regular preview repeated the sender prefix")
	}
	if c.store.Conversation(thread, "102").Snippet != "Ty: test: test" {
		t.Fatal("another sender's preview was altered")
	}
	thread.Type = table.ENCRYPTED_OVER_WA_GROUP
	if c.store.Conversation(thread, "101").Snippet != "Ty: test: test" {
		t.Fatal("encrypted preview was altered")
	}
	if trimOwnSnippetPrefix("Vous\u00a0: test") != "test" || trimOwnSnippetPrefix("Ty:test") != "Ty:test" {
		t.Fatal("unexpected preview separator handling")
	}
}

func TestEGKEmbeddedSendDoesNotRead(t *testing.T) {
	task := &socket.SendMessageTask{ThreadId: 111}
	c := &Core{embedded: true}
	if tasks := c.sendTasks(task); len(tasks) != 1 || tasks[0] != task {
		t.Fatal("embedded send must not include a read receipt")
	}
	c.embedded = false
	tasks := c.sendTasks(task)
	if len(tasks) != 2 || tasks[0] != task {
		t.Fatal("standalone send changed")
	}
	if read, ok := tasks[1].(*socket.ThreadMarkReadTask); !ok || read.ThreadId != task.ThreadId {
		t.Fatal("standalone read receipt missing")
	}
}

func TestEGKEmbeddedBackfillBudget(t *testing.T) {
	c := embeddedFixture(t)
	for i := 1; i < maxEmbeddedThreads; i++ {
		c.store.PutThread(&threadRow{ID: strconv.Itoa(i), Type: table.GROUP_THREAD, LastActivity: int64(i), Folder: folderInbox})
	}
	for i, folder := range []string{folderRequests, folderFilteredRequests, folderArchived} {
		c.store.PutThread(&threadRow{ID: strconv.Itoa(i + 1000), Type: table.GROUP_THREAD, LastActivity: 500, Folder: folder})
	}
	if !c.canFetchThreadPage(1) || c.canFetchThreadPage(maxEmbeddedThreads/5) {
		t.Fatal("requests, spam or stalled scrolling affected the page limit")
	}
	c.store.PutThread(&threadRow{ID: "500", Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, LastActivity: 500, Folder: folderE2EECutover})
	if c.canFetchThreadPage(1) {
		t.Fatal("continued to fetch after reaching the inbox limit")
	}
	c.store.PutThread(&threadRow{ID: "501", Type: table.GROUP_THREAD, LastActivity: 501, Folder: folderInbox})
	if !c.Visible("501") {
		t.Fatal("new activity must stay visible after initial backfill")
	}
	c.embedded = false
	if !c.canFetchThreadPage(50) {
		t.Fatal("changed the standalone client")
	}
}

func TestEGKEmbeddedNeverUsesStandaloneFiles(t *testing.T) {
	c := embeddedFixture(t)
	c.dataDir = t.TempDir()
	path := filepath.Join(c.dataDir, "browser-session.json")
	if err := os.WriteFile(path, []byte("sentinel"), 0600); err != nil {
		t.Fatal(err)
	}
	ready := make(chan struct{})
	c.Start(ready)
	<-ready
	if err := c.Login(t.Context(), nil); !errors.Is(err, ErrAccount) {
		t.Fatal("browser login was accepted")
	}
	c.connectWithRetry()
	c.forgetAccount()
	c.Logout(t.Context())
	c.HandleRequest([]byte(`{"method":"messages.sendMedia"}`))
	c.noteTheme("1", 23, "")
	if c.store.Get(kvThemeID+"1") != "" {
		t.Fatal("unexpected theme data")
	}
	if files, err := os.ReadDir(c.dataDir); err != nil || len(files) != 1 || files[0].Name() != filepath.Base(path) {
		t.Fatal("standalone data directory modified")
	}
}

func TestEGKEmbeddedHistoryDoesNotRemoveFiles(t *testing.T) {
	c := embeddedFixture(t)
	const id = "7517717245200442839"
	path := filepath.Join(t.TempDir(), id+"-web0.jpg")
	if err := os.WriteFile(path, []byte("sentinel"), 0600); err != nil {
		t.Fatal(err)
	}
	msg := &messageRow{ID: id, ThreadID: "1", SenderID: "2", Timestamp: 7517717245200442839 >> 22,
		Attachments: []storedAttachment{{apiAttachment: apiAttachment{ID: "web0", Kind: kindImage, LocalPath: path}}}}
	if err := c.store.PutMessage(msg); err != nil {
		t.Fatal(err)
	}
	msg.Attachments = nil
	msg.Text = "restored"
	if err := c.store.putMessageWithMedia(msg, true, !c.embedded); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); err != nil || c.store.GetMessage(id).Text != "restored" {
		t.Fatal("the import should update only the private database")
	}
}
