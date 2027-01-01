package libhermes

import (
	"encoding/json"
	"strings"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestEGKNoticeKindUsesOnlyPermittedMetadata(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	c.store.Set(kvPollCard+"22", "new")
	m := &messageRow{ID: "new", ThreadID: "20", SenderID: "20", Timestamp: 12000, Text: "🙂 @everyone",
		Mentions:    []apiMention{{Offset: 3, Length: 9}},
		ReplyTo:     &apiReply{MessageID: "one", Text: "private quote"},
		Attachments: []storedAttachment{{apiAttachment: apiAttachment{ID: "x", Kind: kindAudio, MimeType: "audio/ogg"}}},
	}
	check := func(want string) {
		t.Helper()
		if err := c.store.PutMessage(m); err != nil {
			t.Fatal(err)
		}
		rows, _ := c.RowList(40)
		row := rows[0]
		kind, ok := row["notice_kind"].(string)
		raw, _ := json.Marshal(row)
		if kind != want || ok != (want != "") || strings.Contains(string(raw), "private quote") {
			t.Fatalf("got %q, want %q", kind, want)
		}
	}
	check("mention")
	m.Mentions = parseMentions("10", "3", "9", "p")
	check("mention")
	m.Mentions = parseMentions("10", "3", "9", "s")
	check("reply")
	m.Mentions = []apiMention{{Offset: 99, Length: 8, UserID: "10"}}
	m.ReplyTo = &apiReply{MessageID: "other", SenderID: "10"}
	check("voice")
	m.ReplyTo = &apiReply{MessageID: "outside-page", SenderID: "10"}
	check("reply")
	m.ReplyTo = &apiReply{MessageID: "two", SenderID: "20"}
	m.Attachments[0].Kind = kindImage
	check("media")
	m.Attachments[0].Kind = kindPoll
	m.Attachments[0].Poll = &apiPoll{ID: "22"}
	check("poll")
	c.store.Set(kvPollCard+"22", "previous")
	check("")
	m.Attachments = nil
	m.Mentions = nil
	check("")
	m.SenderID = "10"
	m.Attachments = []storedAttachment{{apiAttachment: apiAttachment{ID: "media", Kind: kindVideo}}}
	check("")
	m.SenderID = "20"
	m.IsSystem = true
	check("")
	m.IsSystem, m.IsUnsent = false, true
	check("")
}

func TestEGKNewerHiddenActivityDoesNotReuseSameSenderPreview(t *testing.T) {
	c := rowFixture(t)
	c.store.BumpThread("20", 10001, "", "20")
	rows, _ := c.RowList(40)
	for _, key := range []string{"notice_kind", "preview", "preview_text", "preview_kind"} {
		if _, exists := rows[0][key]; exists {
			t.Fatalf("stale %s", key)
		}
	}
}
