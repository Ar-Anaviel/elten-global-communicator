// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"net/url"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waArmadilloApplication"
	"go.mau.fi/whatsmeow/proto/waArmadilloXMA"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func TestEGKCardURL(t *testing.T) {
	const target = "https://example.test/guide?b=%20&a=2#part"
	const shim = "https://l.facebook.com/l.php?u="
	if got := cardURL(shim + url.QueryEscape("https://example.test/guide?b=%20&fbclid=metadata&a=2#part") + "&h=extra"); got != target {
		t.Fatal(got)
	}
	for _, invalid := range []string{
		"javascript:alert(1)", "file:///test", "//example.test/path", "data:text/html,test",
		"https://name:pw@example.test", "https:///empty", "https://example.test/a b", "https://example.test/\n",
		"https://example.test/\u202eurl", "https://www.facebook.com/messages/t/20",
		"https://photo.fbcdn.net/thumbnail?token=secret", "http://cdn.fbsbx.com/temporary",
		"https://media.cdninstagram.com/video", "https://mmg.whatsapp.net/files",
		shim + "javascript%3Aalert(1)", shim + url.QueryEscape(shim+target),
	} {
		if got := cardURL(invalid); got != "" {
			t.Errorf("unexpected destination %q", got)
		}
	}
}

func TestEGKCardTextPreservesBodyAndMedia(t *testing.T) {
	c := rowFixture(t)
	const first = "http://example.test/a"
	const second = "https://example.test/b"
	const body = "Zobacz (" + first + ")."
	row := &messageRow{ID: "cards", ThreadID: "20", SenderID: "10", Timestamp: time.Now().UnixMilli(),
		Text: body, ReplyTo: &apiReply{MessageID: "two"}, Attachments: []storedAttachment{
			{apiAttachment: apiAttachment{ID: "link", Kind: kindLink, URL: first}},
			{apiAttachment: apiAttachment{ID: "more", Kind: kindLink, URL: second}},
			{apiAttachment: apiAttachment{ID: "duplicate", Kind: kindLink, URL: second}},
			{apiAttachment: apiAttachment{ID: "photo", Kind: kindImage, URL: "https://cdn.fbsbx.com/photo"}},
		}}
	if err := c.store.PutMessage(row); err != nil {
		t.Fatal(err)
	}
	item, _, index, err := c.MessageDetails("20", row.ID)
	if err != nil || item["text"] != body+"\n"+second || item["reply_to"] != "two" || item["can_edit"] != false ||
		index != 3 || item["media"].(Fields)["kind"] != "photo" || item["downloadable"] != true {
		t.Fatal(item, index, err)
	}
	if c.store.GetMessage(row.ID).Text != body {
		t.Fatal("rewrote stored text")
	}
	c.store.EditMessage(row.ID, "edited")
	item, _, _, err = c.MessageDetails("20", row.ID)
	if err != nil || item["text"] != "edited" || item["downloadable"] != true {
		t.Fatal("stale card after edit", item, err)
	}
}

func TestEGKCardIsNotLostWhenAnotherAddressHasTheSamePrefix(t *testing.T) {
	url := "https://example.test/a"
	row := apiMessage{Text: url + "bc", Attachments: []apiAttachment{{Kind: kindLink, URL: url}}}
	if text, media := row.displayContent(); text != row.Text+"\n"+url || media {
		t.Fatal(text, media)
	}
	if got := cardURL("HTTPS://example.test/Case?token=AB"); got != "https://example.test/Case?token=AB" {
		t.Fatal(got)
	}
}

func TestEGKPlainXMALinkFromCTA(t *testing.T) {
	c := rowFixture(t)
	const target = "https://example.test/post"
	const thumbnail = "https://example.test/thumbnail"
	c.storeFBMessage(&table.WrappedMessage{
		LSInsertMessage: &table.LSInsertMessage{MessageId: "xma", ThreadKey: 20, SenderId: 20, TimestampMs: 20000},
		XMAAttachments: []*table.WrappedXMA{{
			LSInsertXmaAttachment: &table.LSInsertXmaAttachment{ActionUrl: thumbnail, PreviewUrl: thumbnail},
			CTA:                   &table.LSInsertAttachmentCta{ActionUrl: "fb://internal", NativeUrl: target},
		}},
	}, newChangeSet())
	assertCardProjection(t, c, "xma", target)
}

func TestEGKEncryptedCardHistoryAndLiveMessages(t *testing.T) {
	c := rowFixture(t)
	const target = "https://example.test/article"
	event := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_ExtendedTextMessage{
			ExtendedTextMessage: &waConsumerApplication.ConsumerApplication_ExtendedTextMessage{
				Text: &waCommon.MessageText{Text: proto.String("Tekst")}, CanonicalURL: proto.String(target),
			},
		},
	})
	setLinkInfo(event, "archived", 20000)
	c.storeFBMessageEvent(event, true)
	assertCardProjection(t, c, "archived", "Tekst\n"+target)

	x := &waArmadilloXMA.ExtendedContentMessage{MessageText: proto.String("Tekst"), Ctas: []*waArmadilloXMA.ExtendedContentMessage_CTA{
		{ActionURL: proto.String("fb://native")},
		{ActionURL: proto.String("https://cdn.fbsbx.com/temp"), NativeURL: proto.String(target)},
	}}
	live := &events.FBMessage{Message: &waArmadilloApplication.Armadillo{Payload: &waArmadilloApplication.Armadillo_Payload{
		Payload: &waArmadilloApplication.Armadillo_Payload_Content{Content: &waArmadilloApplication.Armadillo_Content{
			Content: &waArmadilloApplication.Armadillo_Content_ExtendedContentMessage{ExtendedContentMessage: x},
		}},
	}}}
	setLinkInfo(live, "live", 30000)
	c.handleWAEvent(live)
	assertCardProjection(t, c, "live", "Tekst\n"+target)
}

func setLinkInfo(evt *events.FBMessage, id string, ts int64) {
	evt.Info.ID = id
	evt.Info.Chat = waTypes.NewJID("20", waTypes.MessengerServer)
	evt.Info.Sender = evt.Info.Chat
	evt.Info.Timestamp = time.UnixMilli(ts)
}

func assertCardProjection(t *testing.T, c *Core, id, want string) {
	t.Helper()
	item, _, index, err := c.MessageDetails("20", id)
	if err != nil || item["text"] != want || item["attachment"] == true || item["downloadable"] == true || index != -1 {
		t.Fatal(item, index, err)
	}
	rows, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) == 0 || rows[len(rows)-1]["text"] != want {
		t.Fatal(rows, err)
	}
	chats, _ := c.RowList(40)
	if len(chats) != 1 || chats[0]["preview_text"] != want {
		t.Fatal(chats)
	}
}
