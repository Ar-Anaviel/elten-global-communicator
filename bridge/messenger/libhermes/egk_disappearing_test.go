package libhermes

import (
	"encoding/json"
	"strings"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestEGKDisappearingMediaNeverBecomesAnOrdinaryFile(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	for id, change := range map[string]func(*table.WrappedMessage){
		"image": func(m *table.WrappedMessage) { m.Attachments[0].AttachmentType = table.AttachmentTypeEphemeralImage },
		"video": func(m *table.WrappedMessage) {
			m.BlobAttachments[0].AttachmentType = table.AttachmentTypeEphemeralVideo
		},
		"seen":    func(m *table.WrappedMessage) { m.Attachments[0].EphemeralMediaState = table.EphemeralMediaStateSeen },
		"expired": func(m *table.WrappedMessage) { m.Attachments[0].EphemeralMediaState = table.EphemeralMediaStateExpired },
		"replay": func(m *table.WrappedMessage) {
			m.Attachments[0].EphemeralMediaViewMode = table.EphemeralMediaReplayable
		},
		"ttl":     func(m *table.WrappedMessage) { m.EphemeralDurationInSec = 10 },
		"expires": func(m *table.WrappedMessage) { m.EphemeralExpirationTs = 100000 },
	} {
		t.Run(id, func(t *testing.T) {
			original := func() *table.WrappedMessage {
				return &table.WrappedMessage{
					LSInsertMessage: &table.LSInsertMessage{MessageId: id, ThreadKey: 20, SenderId: 20, TimestampMs: 20000,
						Text: "private caption", ReplySourceId: "private reply", ReplySnippet: "private quote"},
					BlobAttachments: []*table.LSInsertBlobAttachment{{AttachmentFbid: "private", AttachmentType: table.AttachmentTypeImage,
						PlayableUrl: "https://cdn.fbsbx.com/private", Filename: "private.jpg"}},
					Attachments: []*table.LSInsertAttachment{{AttachmentFbid: "private", AttachmentType: table.AttachmentTypeImage,
						PreviewUrl: "https://cdn.fbsbx.com/privatepreview"}},
				}
			}
			m := original()
			change(m)
			c.storeFBMessage(m, newChangeSet())
			c.store.EditMessage(id, "private edit")
			c.storeFBMessage(original(), newChangeSet())
			row := c.store.GetMessage(id)
			raw, _ := json.Marshal(row)
			if row == nil || !row.IsSystem || strings.Contains(string(raw), "private") || len(row.Attachments) != 0 {
				t.Fatal("restricted media persisted")
			}
			fields, _, index, err := c.MessageDetails("20", id)
			if err != nil || index != -1 || fields["downloadable"] != nil || fields["forwardable"] != nil || fields["media"] != nil {
				t.Fatal("unexpected media action")
			}
			if _, err := c.selectMedia("20", id, ""); err == nil {
				t.Fatal("exported disappearing media")
			}
		})
	}
}

func TestEGKDisappearingPartKeepsOnlyOrdinarySiblings(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	m := &table.WrappedMessage{
		LSInsertMessage: &table.LSInsertMessage{MessageId: "album", ThreadKey: 20, SenderId: 20, TimestampMs: 20000},
		Attachments: []*table.LSInsertAttachment{
			{AttachmentFbid: "x", AttachmentType: table.AttachmentTypeEphemeralImage, PlayableUrl: "https://cdn.fbsbx.com/x"},
			{AttachmentFbid: "b", AttachmentType: table.AttachmentTypeImage, AttachmentIndex: 2, PlayableUrl: "https://cdn.fbsbx.com/b"},
			{AttachmentFbid: "a", AttachmentType: table.AttachmentTypeImage, AttachmentIndex: 1, PlayableUrl: "https://cdn.fbsbx.com/a"},
		},
	}
	c.storeFBMessage(m, newChangeSet())
	row := c.store.GetMessage("album")
	if len(row.Attachments) != 2 || row.Attachments[0].ID != "a" || row.Attachments[1].ID != "b" {
		t.Fatal("ordinary files lost or out of order")
	}
	fields, _, _, err := c.MessageDetails("20", "album")
	if err != nil || fields["forwardable"] != nil || len(fields["attachments"].([]Fields)) != 2 {
		t.Fatal("mixed album can be forwarded or lost safe parts")
	}
	for i := range row.Attachments {
		if _, err := c.selectMedia("20", "album", row.mediaSelection(i).token); err != nil {
			t.Fatal("ordinary media refused", err)
		}
	}
}
