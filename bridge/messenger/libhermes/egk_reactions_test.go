// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"reflect"
	"strings"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func messengerReaction(actor, emoji string, ts int64) *events.FBMessage {
	evt := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_ReactionMessage{
			ReactionMessage: &waConsumerApplication.ConsumerApplication_ReactionMessage{
				Key: &waCommon.MessageKey{ID: proto.String("one")}, Text: proto.String(emoji),
				SenderTimestampMS: proto.Int64(ts),
			},
		},
	})
	evt.Info.ID = "not-a-message"
	evt.Info.Chat = waTypes.NewJID("20", waTypes.GroupServer)
	evt.Info.Sender = waTypes.NewJID(actor, waTypes.MessengerServer)
	evt.Info.Timestamp = time.UnixMilli(ts).Truncate(time.Second)
	return evt
}

func TestEGKEncryptedReactionHistoryAndDetails(t *testing.T) {
	c := rowFixture(t)
	c.store.AddParticipant("20", "30", "Maja", 0)
	base := time.Now().UnixMilli()
	c.handleWAEvent(messengerReaction("20", "❤", base))
	if got := c.DrainReactions(); len(got) != 0 {
		t.Fatal("notification before baseline", got)
	}
	c.storeFBMessageEvent(messengerReaction("30", "😂", base+1), true)
	c.handleWAEvent(messengerReaction("10", "👍", base+2))
	c.handleWAEvent(messengerReaction("20", "❤️", base+3))
	if got := c.DrainReactions(); len(got) != 0 {
		t.Fatal("backfill, own reaction or echo notified", got)
	}
	rows, _, err := c.HistoryRows(t.Context(), "20", 0)
	if err != nil || len(rows) != 2 || rows[0]["reaction"] != "👍" {
		t.Fatalf("incorrect conversation %v, %v", rows, err)
	}
	info, _, _, err := c.MessageDetails("20", "one")
	want := []Fields{
		{"name": "Maja", "emoji": "😂", "mine": false},
		{"name": "Ewa", "emoji": "👍", "mine": true},
		{"name": "Anna", "emoji": "❤️", "mine": false},
	}
	if err != nil || !reflect.DeepEqual(info["reactions"], want) || !reflect.DeepEqual(rows[0]["reactions"], want) {
		t.Fatal("inconsistent reaction list", info, rows, err)
	}
	c.handleWAEvent(messengerReaction("20", "😢", base+4))
	c.handleWAEvent(messengerReaction("20", "😮", base+5))
	c.handleWAEvent(messengerReaction("20", "😮", base+5))
	c.handleWAEvent(messengerReaction("20", "👍", base+1))
	c.handleWAEvent(messengerReaction("10", "", base+6))
	want = []Fields{{"chat": "20", "id": "one", "name": "Anna", "emoji": "😮", "mine": true}}
	if got := c.DrainReactions(); !reflect.DeepEqual(got, want) || len(c.DrainReactions()) != 0 {
		t.Fatal("expected one notice for final reaction", got)
	}
	info, _, _, err = c.MessageDetails("20", "one")
	if err != nil || info["reaction"] != nil || len(info["reactions"].([]Fields)) != 2 {
		t.Fatal("wrong own reaction after removal", info, err)
	}
	c.handleWAEvent(messengerReaction("20", "👍", base+7))
	c.handleWAEvent(messengerReaction("20", "", base+8))
	c.storeFBMessageEvent(messengerReaction("20", "👍", base+7), true)
	if len(c.DrainReactions()) != 0 || c.store.Reaction("one", "20") != "" {
		t.Fatal("removed reaction restored or notified")
	}
}

func TestEGKLightSpeedReactionNotifications(t *testing.T) {
	c := rowFixture(t)
	c.DrainReactions()
	feed := func(target, emoji string, ts int64) *table.LSTable {
		return &table.LSTable{LSUpsertReaction: []*table.LSUpsertReaction{
			{ThreadKey: 20, MessageId: target, ActorId: 20, TimestampMs: ts, Reaction: emoji},
		}}
	}
	ts := time.Now().UnixMilli()
	c.handleTable(feed("one", "👍", ts))
	c.handleMetaEvent(t.Context(), feed("two", "🎉", ts-60000))
	if got := c.DrainReactions(); len(got) != 0 {
		t.Fatal("sync response notified", got)
	}
	c.handleMetaEvent(t.Context(), feed("two", "😂", ts))
	got := c.DrainReactions()
	if len(got) != 1 || got[0]["mine"] != false || got[0]["id"] != "two" || got[0]["text"] != nil {
		t.Fatal("wrong reaction target", got)
	}
	c.handleMetaEvent(t.Context(), feed("one", "❤", ts))
	c.handleMetaEvent(t.Context(), feed("one", "❤️", ts))
	got = c.DrainReactions()
	if len(got) != 1 || got[0]["emoji"] != "❤️" {
		t.Fatal("variant echo should not mask first reaction", got)
	}
	c.handleMetaEvent(t.Context(), feed("one", "😂", ts))
	c.handleMetaEvent(t.Context(), &table.LSTable{LSDeleteReaction: []*table.LSDeleteReaction{
		{ThreadKey: 20, MessageId: "one", ActorId: 20},
	}})
	if len(c.DrainReactions()) != 0 || c.store.Reaction("one", "20") != "" {
		t.Fatal("removed reaction still present")
	}
}

func TestEGKReactionNotificationsRespectMessageAndThread(t *testing.T) {
	c := rowFixture(t)
	c.DrainReactions()
	ts := time.Now().UnixMilli()
	c.recordReaction("90", "one", "20", "👍", ts)
	if c.store.Reaction("one", "20") != "" {
		t.Fatal("cross-thread reaction")
	}
	c.recordReaction("90", "other", "20", "👍", ts)
	c.recordReaction("20", "one", "20", "👍", ts)
	c.store.UnsendMessage("one")
	c.recordReaction("20", "two", "20", "👍", ts)
	c.store.DeleteMessage("two")
	if got := c.DrainReactions(); len(got) != 0 {
		t.Fatal("hidden, unsent or deleted target exposed", got)
	}
}

func TestEGKReactionRemovalRequiresOwnReaction(t *testing.T) {
	c := rowFixture(t)
	c.store.SetReaction("two", "20", "👍", 1)
	if err := c.React(t.Context(), "20", "two", ""); err != ErrAccount {
		t.Fatal("another person's reaction allowed removal", err)
	}
	c.store.SetReaction("two", "10", "❤", 2)
	if err := c.React(t.Context(), "20", "two", ""); err != errNotConnected {
		t.Fatal("own reaction should reach the offline transport", err)
	}
	if c.store.Reaction("two", "10") != "❤" || c.store.Reaction("two", "20") != "👍" ||
		c.store.GetMessage("two").Text != "second" {
		t.Fatal("failed removal changed a message or reaction")
	}
	if err := c.React(t.Context(), "90", "two", "😆"); err != ErrAccount {
		t.Fatal("cross-thread reaction", err)
	}
	if err := c.store.PutMessage(&messageRow{ID: "system", ThreadID: "20", SenderID: "20", IsSystem: true}); err != nil {
		t.Fatal(err)
	}
	if err := c.React(t.Context(), "20", "system", "😡"); err != ErrAccount {
		t.Fatal("reaction allowed on system message", err)
	}
}

func TestEGKPreviewUsesLatestVisibleTextOrMedia(t *testing.T) {
	c := rowFixture(t)
	latest := c.store.GetMessage("two")
	latest.Text = strings.Repeat("ł", 360)
	if err := c.store.PutMessage(latest); err != nil {
		t.Fatal(err)
	}
	rows, _ := c.RowList(40)
	if rows[0]["preview_text"] != strings.Repeat("ł", 240) || rows[0]["last_sender"] != "Anna" {
		t.Fatal("wrong chat preview", rows)
	}
	latest.Text = ""
	latest.Attachments = []storedAttachment{{apiAttachment: apiAttachment{Kind: kindImage, URL: "private-url"}}}
	if err := c.store.PutMessage(latest); err != nil {
		t.Fatal(err)
	}
	rows, _ = c.RowList(40)
	if rows[0]["preview_kind"] != "photo" || rows[0]["preview_text"] != "" {
		t.Fatal("missing photo type", rows)
	}
	c.store.UnsendMessage("two")
	rows, _ = c.RowList(40)
	if rows[0]["preview_kind"] != "deleted" || rows[0]["preview_text"] != nil || rows[0]["preview"] != "two" ||
		rows[0]["notice_kind"] != nil || rows[0]["last_status"] != nil {
		t.Fatal("removed content exposed", rows)
	}
}

func TestEGKReactionOnOlderPageRefreshesDetailsWithoutBumpingPreview(t *testing.T) {
	c := rowFixture(t)
	for i := int64(1); i <= 42; i++ {
		if err := c.store.PutMessage(&messageRow{ID: id64(i), ThreadID: "20", SenderID: "20", Timestamp: 10000 + i}); err != nil {
			t.Fatal(err)
		}
	}
	before, _ := c.RowList(40)
	c.DrainReactions()
	c.recordReaction("20", "one", "20", "👍", time.Now().UnixMilli())
	after, _ := c.RowList(40)
	if !reflect.DeepEqual(before, after) {
		t.Fatal("reaction changed ordinary message preview or read status")
	}
	info, _, _, err := c.MessageDetails("20", "one")
	if err != nil || len(info["reactions"].([]Fields)) != 1 {
		t.Fatal("reaction on older target unavailable", err)
	}
	events := c.DrainReactions()
	if len(events) != 1 || events[0]["id"] != "one" || events[0]["text"] != nil {
		t.Fatal("reaction was attributed to the latest message", events)
	}
}
