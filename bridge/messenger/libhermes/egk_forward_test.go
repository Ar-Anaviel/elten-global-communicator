// EGK adaptation of LibHermes, 2026-12-17. GNU AGPL v3.
package libhermes

import (
	"bytes"
	"context"
	"errors"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow"
)

func TestForwardRegularAudioStaysADocument(t *testing.T) {
	clip := apiAttachment{Kind: kindAudio, Filename: "muzyka.mp3", MimeType: "audio/mpeg"}
	file, err := forwardedFile(t.Context(), clip, clip.MimeType, mediaTestFile(t, []byte("audio")))
	if err != nil || file.kind != kindFile || file.audioSeconds != 0 || file.filename != clip.Filename || file.mimeType != clip.MimeType {
		t.Fatal("regular audio was not prepared as a document", err)
	}
	content, err := e2eeMediaContent(file, whatsmeow.MediaDocument, whatsmeow.UploadResponse{DirectPath: "/sample"})
	if err != nil || content.GetAudioMessage() != nil || content.GetDocumentMessage().GetFileName() != clip.Filename {
		t.Fatal("wrong forwarded file type or name", err)
	}
	clip.Filename = "../unsafe.mp3"
	if _, err := forwardedFile(t.Context(), clip, clip.MimeType, mediaTestFile(t, []byte("audio"))); !errors.Is(err, ErrMedia) {
		t.Fatal("unsafe name accepted", err)
	}
	voice := apiAttachment{Kind: kindAudio, Filename: "voice.ogg", MimeType: "audio/ogg"}
	if _, err := forwardedFile(t.Context(), voice, voice.MimeType, mediaTestFile(t, []byte("truncated"))); !errors.Is(err, ErrMedia) {
		t.Fatal("invalid voice became a document", err)
	}
	file, err = forwardedFile(t.Context(), voice, voice.MimeType, mediaTestFile(t, mockVoice()))
	if err != nil || file.kind != kindAudio || file.audioSeconds != 4 {
		t.Fatal("voice recording changed", err)
	}
}

func TestForwardRechecksOriginalAndProtection(t *testing.T) {
	c := rowFixture(t)
	_, err := c.store.db.Exec("INSERT INTO threads(id,name) VALUES('30','Other')")
	if err != nil {
		t.Fatal(err)
	}
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	c.store.SetThreadType("30", table.ENCRYPTED_OVER_WA_GROUP)
	fields, _, _, err := c.MessageDetails("20", "two")
	if err != nil || fields["forwardable"] != true {
		t.Fatal("missing forward option")
	}
	token := fields["forward_token"].(string)
	if len(token) != 32 {
		t.Fatal("unexpected revision")
	}
	if _, _, err = c.forwardSource("20", "two", "30", "second", token, true); err != nil {
		t.Fatal(err)
	}
	for _, dest := range []string{"20", "90", "missing"} {
		if _, _, err = c.forwardSource("20", "two", dest, "second", token, true); !errors.Is(err, ErrAccount) {
			t.Fatal("wrong destination accepted")
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err = c.Forward(ctx, "20", "two", "30", "second", token, true); !errors.Is(err, ErrAccount) {
		t.Fatal("cancelled forward")
	}
	c.store.SetThreadType("30", table.GROUP_THREAD)
	for _, protected := range []bool{false, true} {
		if _, _, err = c.forwardSource("20", "two", "30", "second", token, protected); !errors.Is(err, ErrAccount) {
			t.Fatal("mixed encryption accepted")
		}
	}
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	fields, _, _, _ = c.MessageDetails("20", "two")
	current := fields["forward_token"].(string)
	if _, _, err = c.forwardSource("20", "two", "30", "second", current, false); err != nil {
		t.Fatal(err)
	}
	if _, _, err = c.forwardSource("20", "two", "30", "second", token, false); !errors.Is(err, ErrAccount) {
		t.Fatal("old protection accepted")
	}
	if _, err = c.store.db.Exec("UPDATE messages SET text='changed' WHERE id='two'"); err != nil {
		t.Fatal(err)
	}
	if _, _, err = c.forwardSource("20", "two", "30", "second", current, false); !errors.Is(err, ErrAccount) {
		t.Fatal("edited message accepted")
	}
}

func TestForwardTokenExcludesSystemMessagesAndChecksMediaIdentity(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	th := c.store.GetThread("20")
	m := c.store.GetMessage("two").toAPI("10", nil)
	m.IsSystem = true
	if c.forwardToken(th, m, "view once", false) != "" {
		t.Fatal("system message offered")
	}
	m.IsSystem, m.IsUnsent = false, true
	if c.forwardToken(th, m, "removed", false) != "" {
		t.Fatal("unsent message offered")
	}
	m.IsUnsent = false
	m.Attachments = []apiAttachment{{ID: "one", Kind: kindImage}}
	if c.forwardToken(th, m, "caption", true) != "" {
		t.Fatal("unverified file")
	}
	stored := storedAttachment{apiAttachment: m.Attachments[0], WA: &waMediaInfo{
		MediaType: string(whatsmeow.MediaImage), Key: make([]byte, 32),
		SHA256: make([]byte, 32), EncSHA256: bytes.Repeat([]byte{2}, 32),
	}}
	update := func(want bool) string {
		t.Helper()
		if err := c.store.PutMessage(&messageRow{ID: "photo", ThreadID: "20", SenderID: "20",
			Timestamp: 20000, Text: "caption", Attachments: []storedAttachment{stored}}); err != nil {
			t.Fatal(err)
		}
		fields, _, _, err := c.MessageDetails("20", "photo")
		token, _ := fields["forward_token"].(string)
		if err != nil || fields["text"] != "caption" || fields["downloadable"] != want ||
			(fields["forwardable"] == true) != want || (token != "") != want {
			t.Fatal("availability differs from media metadata", fields, err)
		}
		return token
	}
	update(false)
	stored.WA.DirectPath = "/media/test"
	first := update(true)
	stored.WA.SHA256[0] = 1
	if update(true) == first {
		t.Fatal("replacement media kept the same revision")
	}
	stored.WA.DirectPath, stored.WA.Archive, stored.WA.ObjectID = "", true, "renewable"
	update(true)
	meta := forwardedMetadata()
	if !meta.GetIsForwarded() || meta.GetForwardingScore() == 0 || meta.GetQuotedMessage() != nil {
		t.Fatal("forward metadata")
	}
}
