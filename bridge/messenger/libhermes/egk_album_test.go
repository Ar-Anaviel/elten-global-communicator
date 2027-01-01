// EGK adaptation of LibHermes encrypted albums (gklka/Hermes 7c5e419), GNU AGPL v3.
package libhermes

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMediaTransport"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func albumEvent(t *testing.T, id string, ts int64, group string, index uint32) *events.FBMessage {
	t.Helper()
	transport, err := proto.Marshal(&waMediaTransport.ImageTransport{
		Integral: &waMediaTransport.ImageTransport_Integral{Transport: &waMediaTransport.WAMediaTransport{
			Integral: &waMediaTransport.WAMediaTransport_Integral{
				DirectPath: proto.String("/private-path/" + id), MediaKey: bytes.Repeat([]byte{7}, 32),
				FileSHA256: bytes.Repeat([]byte{byte(index)}, 32), FileEncSHA256: bytes.Repeat([]byte{9}, 32),
			},
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	image := &waConsumerApplication.ConsumerApplication_ImageMessage{
		Image: &waCommon.SubProtocol{Payload: transport, Version: proto.Int32(1)},
	}
	if index == 0 {
		image.Caption = &waCommon.MessageText{Text: proto.String("Album caption")}
	}
	evt := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_ImageMessage{ImageMessage: image},
	})
	setLinkInfo(evt, id, ts)
	evt.FBApplication = &waMsgApplication.MessageApplication{Metadata: &waMsgApplication.MessageApplication_Metadata{
		GroupID: proto.String(group), GroupSize: proto.Uint32(3), GroupIndex: proto.Uint32(index),
	}}
	return evt
}

func TestEGKEncryptedAlbumProjection(t *testing.T) {
	c := rowFixture(t)
	c.storeFBMessageEvent(albumEvent(t, "a", 22000, "private-group", 1), false)
	msg, _, _, err := c.MessageDetails("20", "a")
	if err != nil || msg["album"] != true || msg["album_size"] != 3 || len(msg["attachments"].([]Fields)) != 1 || msg["forward_token"] != nil {
		t.Fatalf("partial album: %v %v", msg, err)
	}
	token := msg["attachments"].([]Fields)[0]["token"].(string)
	c.storeFBMessageEvent(albumEvent(t, "b", 12000, "private-group", 0), true)
	c.storeFBMessageEvent(albumEvent(t, "c", 22000, "private-group", 2), false)
	c.storeFBMessageEvent(albumEvent(t, "a", 22000, "private-group", 1), true)
	if err := c.store.PutMessage(&messageRow{ID: "between", ThreadID: "20", SenderID: "10", Timestamp: 13000, Text: "unrelated"}); err != nil {
		t.Fatal(err)
	}
	rows, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) != 4 || rows[2]["id"] != "between" || rows[3]["id"] != "c" || rows[3]["text"] != "Album caption" {
		t.Fatalf("wrong chronology or caption: %v %v", rows, err)
	}
	msg, _, _, err = c.MessageDetails("20", "c")
	if err != nil || msg["forward_token"] != nil || msg["album"] != true || msg["unread"] != true {
		t.Fatalf("invalid album controls: %v %v", msg, err)
	}
	data, _ := json.Marshal(msg)
	if bytes.Contains(data, []byte("private-")) {
		t.Fatal("leaked internal metadata")
	}
	files := msg["attachments"].([]Fields)
	if len(files) != 3 || files[1]["token"] != token {
		t.Fatal("duplicates or changed media identity")
	}
	expected := []string{"b", "a", "c"}
	for i, file := range files {
		choice, err := c.selectMedia("20", "c", file["token"].(string))
		if err != nil || choice.message != expected[i] || len(choice.token) != 32 || file["kind"] != "photo" || file["downloadable"] != true {
			t.Fatalf("wrong attachment %d: %v %v", i, choice, err)
		}
	}
	thread := c.store.GetThread("20")
	items, err := c.unreadItems(thread)
	if err != nil {
		t.Fatal(err)
	}
	plan, err := planRead(thread, readPosition{"c", 22000}, items)
	if err != nil || !slices.Equal(plan.groups[waTypes.EmptyJID], []string{"c", "a", "b"}) {
		t.Fatalf("read selection: %v %v", plan.groups, err)
	}
	inbox, _ := c.RowList(40)
	if len(inbox) != 1 || inbox[0]["preview"] != "c" || inbox[0]["preview_kind"] != "photo" || inbox[0]["preview_count"] != 3 ||
		inbox[0]["preview_text"] != "Album caption" || inbox[0]["unread"] != 1 {
		t.Fatalf("wrong preview: %v", inbox)
	}
	if _, _, err := c.DownloadSelected(t.Context(), "20", "c", "", nil); !errors.Is(err, ErrAccount) {
		t.Fatal("accepted implicit first file")
	}
	c.store.UnsendMessage("a")
	if _, err := c.selectMedia("20", "c", token); !errors.Is(err, ErrAccount) {
		t.Fatal("revoked file could be selected")
	}
	remaining, _, _, _ := c.MessageDetails("20", "c")
	if len(remaining["attachments"].([]Fields)) != 2 || remaining["album_size"] != 3 {
		t.Fatal("revoking a part deleted other files")
	}
	c.store.UnsendMessage("c")
	inbox, _ = c.RowList(40)
	if inbox[0]["preview"] != "c" || inbox[0]["preview_kind"] != "deleted" || inbox[0]["preview_text"] != nil || inbox[0]["preview_count"] != nil {
		t.Fatal("revoked anchor left stale preview", inbox)
	}
	rows, _, err = c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) != 6 || rows[2]["id"] != "b" || rows[2]["text"] != "Album caption" ||
		rows[4]["id"] != "a" || rows[4]["deleted"] != true || rows[5]["id"] != "c" || rows[5]["deleted"] != true {
		t.Fatal("remaining album was lost", rows, err)
	}
}

func TestEGKExplicitGroupsOnly(t *testing.T) {
	c := rowFixture(t)
	for _, event := range []*events.FBMessage{
		albumEvent(t, "first", 12000, "", 1), albumEvent(t, "second", 12000, "", 2),
		albumEvent(t, "third", 12001, "group", 1), albumEvent(t, "fourth", 12002, "group", 1),
		albumEvent(t, "fifth", 12003, "group", 2),
	} {
		if event.Info.ID == "fifth" {
			event.Info.Sender = waTypes.NewJID("99", waTypes.MessengerServer)
		}
		c.storeFBMessageEvent(event, false)
	}
	rows, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) != 7 || rows[2]["album"] == true || rows[3]["album"] == true {
		t.Fatalf("merged unrelated photos: %v %v", rows, err)
	}
	if count := c.unreadCount(c.store.GetThread("20")); count != 5 {
		t.Fatalf("conflicting group positions collapsed into %d unread", count)
	}
	// Replaying metadata can join older stored photos without rewriting them.
	for i, id := range []string{"first", "second"} {
		old := c.store.GetMessage(id)
		c.store.restoreAlbumPart(old, albumEvent(t, id, 12000, "real", uint32(i)))
	}
	restored, _, _, err := c.MessageDetails("20", "second")
	if err != nil || len(restored["attachments"].([]Fields)) != 2 {
		t.Fatalf("missing restored album: %v %v", restored, err)
	}
}

func TestEGKAlbumAcrossPages(t *testing.T) {
	c := rowFixture(t)
	c.storeFBMessageEvent(albumEvent(t, "early", 13000, "g", 1), true)
	for i := 0; i < 40; i++ {
		if err := c.store.PutMessage(&messageRow{ID: fmt.Sprintf("text-%d", i), ThreadID: "20", SenderID: "20", Timestamp: 14000 + int64(i), Text: "after"}); err != nil {
			t.Fatal(err)
		}
	}
	c.storeFBMessageEvent(albumEvent(t, "late", 15000, "g", 2), false)
	page, cursor, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || cursor != "14001" || len(page) != 40 || len(page[39]["attachments"].([]Fields)) != 2 {
		t.Fatalf("first page: %d %q %v", len(page), cursor, err)
	}
	older, _, err := c.HistoryRows(t.Context(), "20", 14001)
	if err != nil || len(older) != 3 || older[2]["id"] != "text-0" {
		t.Fatalf("duplicate album: %v %v", older, err)
	}
}

func TestEGKPlainMediaOrderAndIdentity(t *testing.T) {
	c := rowFixture(t)
	c.storeFBMessage(&table.WrappedMessage{
		LSInsertMessage: &table.LSInsertMessage{MessageId: "multi", ThreadKey: 20, SenderId: 20, TimestampMs: 15000},
		BlobAttachments: []*table.LSInsertBlobAttachment{{AttachmentFbid: "b", AttachmentType: table.AttachmentTypeImage, AttachmentIndex: 1, PlayableUrl: "https://cdn.fbsbx.com/b", Filename: "same.jpg"}},
		Attachments:     []*table.LSInsertAttachment{{AttachmentFbid: "a", AttachmentType: table.AttachmentTypeImage, AttachmentIndex: 0, PlayableUrl: "https://cdn.fbsbx.com/a", Filename: "same.jpg"}},
	}, newChangeSet())
	msg, _, _, err := c.MessageDetails("20", "multi")
	if err != nil || msg["album"] != nil || msg["forwardable"] != true {
		t.Fatalf("missing native forward: %v %v", msg, err)
	}
	files := msg["attachments"].([]Fields)
	if len(files) != 2 || files[0]["token"] == files[1]["token"] || c.store.GetMessage("multi").Attachments[0].ID != "a" {
		t.Fatal("wrong media order or duplicate token")
	}
	tok := files[1]["token"].(string)
	selection, err := c.selectMedia("20", "multi", tok)
	if err != nil || selection.index != 1 {
		t.Fatal("wrong file", err)
	}
	for _, test := range [][3]string{{"20", "two", tok}, {"90", "multi", tok}, {"20", "multi", ""}, {"20", "multi", "wrong"}} {
		if _, err := c.selectMedia(test[0], test[1], test[2]); !errors.Is(err, ErrAccount) {
			t.Fatal("invalid selection accepted")
		}
	}
	stored := c.store.GetMessage("multi")
	stored.Attachments[1].URL = "https://cdn.fbsbx.com/changed"
	if err = c.store.PutMessage(stored); err != nil {
		t.Fatal(err)
	}
	if _, err = c.selectMedia("20", "multi", tok); !errors.Is(err, ErrAccount) {
		t.Fatal("replaced media selected")
	}
	updated, _, _, _ := c.MessageDetails("20", "multi")
	if updated["forward_token"] == msg["forward_token"] || updated["attachments"].([]Fields)[0]["token"] != files[0]["token"] {
		t.Fatal("incorrect revision binding")
	}
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	encrypted, _, _, _ := c.MessageDetails("20", "multi")
	if encrypted["forward_token"] != nil {
		t.Fatal("encrypted multi offered truncated forwarding")
	}
}
