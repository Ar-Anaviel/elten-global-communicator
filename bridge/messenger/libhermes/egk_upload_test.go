// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"strconv"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow"
)

// Only enough structure to exercise header selection, never decoded or played.
func uploadVideoHeader(handler string) []byte {
	box := func(name string, body ...[]byte) []byte {
		payload := bytes.Join(body, nil)
		return append(append(binary.BigEndian.AppendUint32(nil, uint32(8+len(payload))), name...), payload...)
	}
	size := make([]byte, 84)
	binary.BigEndian.PutUint32(size[76:], 640<<16)
	binary.BigEndian.PutUint32(size[80:], 360<<16)
	duration := make([]byte, 20)
	binary.BigEndian.PutUint32(duration[12:], 1000)
	binary.BigEndian.PutUint32(duration[16:], 4100)
	mdia := box("mdia", box("hdlr", make([]byte, 8), []byte(handler)), box("mdhd", duration))
	return bytes.Join([][]byte{
		box("ftyp", []byte("isom"), make([]byte, 4)),
		box("mdat", []byte{1}),
		box("moov", box("trak", box("tkhd", size), mdia)),
	}, nil)
}

func uploadPhotos(t *testing.T) ([]byte, []byte) {
	t.Helper()
	img := image.NewGray(image.Rect(0, 0, 7, 5))
	var j, p bytes.Buffer
	if err := jpeg.Encode(&j, img, nil); err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(&p, img); err != nil {
		t.Fatal(err)
	}
	return j.Bytes(), p.Bytes()
}

type selectionUpload struct {
	encryptedMedia
	kind whatsmeow.MediaType
	data []byte
}

func (u selectionUpload) Upload(_ context.Context, data []byte, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
	if kind != u.kind || !bytes.Equal(data, u.data) {
		return whatsmeow.UploadResponse{}, errors.New("wrong upload type or payload")
	}
	digest := sha256.Sum256(data)
	return whatsmeow.UploadResponse{FileLength: uint64(len(data)), DirectPath: "/synthetic",
		MediaKey: bytes.Repeat([]byte{1}, 32), FileSHA256: digest[:],
		FileEncSHA256: bytes.Repeat([]byte{3}, 32)}, nil
}

func TestEGKUploadEncryptedPresentationAndHistory(t *testing.T) {
	j, p := uploadPhotos(t)
	mp4 := uploadVideoHeader("vide")
	core := rowFixture(t)
	core.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	for i, tt := range []struct {
		name, kind, mime, history string
		class                     whatsmeow.MediaType
		data                      []byte
	}{
		{"foto.JPEG", "image", "image/jpeg", "photo", whatsmeow.MediaImage, j},
		{".plan.jpg", "image", "image/jpeg", "photo", whatsmeow.MediaImage, j},
		{".raport.pdf", "document", "application/pdf", "document", whatsmeow.MediaDocument, []byte("sample")},
		{"foto.jpg", "image", "image/jpeg", "photo", whatsmeow.MediaImage, j},
		{"kadr.png", "image", "image/png", "photo", whatsmeow.MediaImage, p},
		{"klip.MP4", "video", "video/mp4", "video", whatsmeow.MediaVideo, mp4},
		{"klip.mp4", "", "video/mp4", "document", whatsmeow.MediaDocument, mp4},
		{"klip.mp4", "document", "video/mp4", "document", whatsmeow.MediaDocument, mp4},
		{"kadr.png", "document", "image/png", "document", whatsmeow.MediaDocument, p},
		{"audio.mp3", "document", "audio/mpeg", "document", whatsmeow.MediaDocument, []byte("mp3")},
		{"voice.ogg", "", "audio/ogg", "document", whatsmeow.MediaDocument, mockVoice()},
		{"foto.jpg", "document", "image/jpeg", "document", whatsmeow.MediaDocument, j},
	} {
		f, err := prepareSelection(t.Context(), tt.name, tt.kind, tt.data, nil, true)
		if err != nil || f.mimeType != tt.mime {
			t.Fatal(tt.name, tt.kind, err)
		}
		content, local, err := core.uploadE2EEMedia(t.Context(), selectionUpload{kind: tt.class, data: tt.data}, f, "0")
		if err != nil || mediaKind(local.apiAttachment) != tt.history || local.WA.MediaType != string(tt.class) || local.Filename != tt.name {
			t.Fatal("wrong local encrypted row", tt.kind, err)
		}
		sent := &messageRow{ID: "sent-" + strconv.Itoa(i), ThreadID: "20", SenderID: core.Owner(),
			Timestamp: int64(20000 + i), Attachments: []storedAttachment{local}}
		if err := core.store.PutMessage(sent); err != nil {
			t.Fatal(err)
		}
		rows, _, err := core.HistoryRows(t.Context(), sent.ThreadID, 0)
		if err != nil || len(rows) == 0 {
			t.Fatal("missing sent media history", err)
		}
		last := rows[len(rows)-1]
		media, ok := last["media"].(Fields)
		if last["id"] != sent.ID || last["mine"] != true || last["downloadable"] != true ||
			!ok || media["kind"] != tt.history || media["name"] != tt.name {
			t.Fatal("wrong sender history after storage", tt.kind, tt.name)
		}
		row := &messageRow{ID: "test"}
		if !fillConsumerContent(row, content) || len(row.Attachments) != 1 {
			t.Fatal("missing encrypted history")
		}
		got := row.Attachments[0]
		if mediaKind(got.apiAttachment) != tt.history || got.MimeType != tt.mime || got.WA.MediaType != string(tt.class) {
			t.Fatal("wrong received history", tt.name, tt.kind)
		}
		switch tt.history {
		case "document":
			if got.Filename != tt.name || content.GetDocumentMessage().GetFileName() != tt.name {
				t.Fatal("lost original document name")
			}
		case "video":
			video, err := content.GetVideoMessage().Decode()
			if err != nil || video.GetAncillary().GetSeconds() != 5 || got.Width != 640 || got.Height != 360 {
				t.Fatal("wrong video metadata", err)
			}
		case "photo":
			if got.Width != 7 || got.Height != 5 {
				t.Fatal("wrong photo dimensions")
			}
		}
	}
}

func TestEGKCaptionEncrypted(t *testing.T) {
	const caption = "  Zażółć 🎬\n@everyone  "
	j, p := uploadPhotos(t)
	mp4 := uploadVideoHeader("vide")
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	for _, tc := range []struct {
		name, kind string
		class      whatsmeow.MediaType
		data       []byte
	}{
		{"a.jpg", "image", whatsmeow.MediaImage, j},
		{"b.png", "image", whatsmeow.MediaImage, p},
		{"c.mp4", "video", whatsmeow.MediaVideo, mp4},
	} {
		f, err := prepareSelection(t.Context(), tc.name, tc.kind, tc.data, nil, true)
		if err != nil || f.setCaption(caption, true) != nil {
			t.Fatal("valid selection rejected")
		}
		content, local, err := c.uploadE2EEMedia(t.Context(), selectionUpload{kind: tc.class, data: tc.data}, f, "0")
		received := &messageRow{ID: "received"}
		if err != nil || !fillConsumerContent(received, content) || len(received.Attachments) != 1 ||
			received.Text != caption || len(received.Mentions) != 0 || local.Filename != tc.name {
			t.Fatal("invalid encrypted caption or attachment")
		}
	}
	for _, name := range []string{"film.mp4", "a.pdf", "b.jpg"} {
		for _, kind := range []string{"", "document"} {
			trace := &UploadTrace{Origin: "upload"}
			id, err := c.Upload(t.Context(), "20", name, kind, caption, mp4, false, nil, trace)
			if id != "" || !errors.Is(err, ErrCaptionUnsupported) || trace.UploadMS != nil || trace.SendMS != nil {
				t.Fatal("encrypted file should fail before upload", kind, name, err)
			}
			encoded, err := json.Marshal(trace)
			if err != nil || bytes.Contains(encoded, []byte(name)) || bytes.Contains(encoded, []byte("everyone")) {
				t.Fatal("private content in trace")
			}
		}
	}
}

func TestEGKCaptionMercuryReceipt(t *testing.T) {
	const caption = "one attachment caption"
	c := rowFixture(t)
	row := &messageRow{ID: "local", ThreadID: "20", SenderID: "10", Timestamp: 22000}
	check := func(want string) {
		t.Helper()
		if got := c.CaptionStatus(c.Owner(), "20", row.ID, caption); got != want {
			t.Fatal("wrong caption receipt", got, want)
		}
	}
	save := func() {
		t.Helper()
		if err := c.store.PutMessage(row); err != nil {
			t.Fatal(err)
		}
	}
	check("unconfirmed")
	save()
	check("unconfirmed")
	row.Attachments = []storedAttachment{{apiAttachment: apiAttachment{ID: "photo", Kind: kindImage}}}
	save()
	check("omitted")
	row.Text = "different"
	save()
	check("unconfirmed")
	row.Text = caption
	save()
	check("")
	if c.CaptionStatus("foreign", "20", row.ID, caption) != "unconfirmed" || c.CaptionStatus(c.Owner(), "90", row.ID, caption) != "unconfirmed" {
		t.Fatal("confirmed against a foreign account or thread")
	}
	row.IsEdited, row.Text = true, ""
	save()
	check("unconfirmed")
	if c.CaptionStatus(c.Owner(), "20", row.ID, "") != "" {
		t.Fatal("warned on uncaptioned media")
	}
}

func TestEGKMercuryPresentationAndHistory(t *testing.T) {
	j, p := uploadPhotos(t)
	mp4 := uploadVideoHeader("vide")
	for _, tt := range []struct {
		name, kind, mime, history, field string
		class                            table.AttachmentType
		data                             []byte
	}{
		{"foto.jpg", "image", "image/jpeg", "photo", "image_id", table.AttachmentTypeImage, j},
		{"foto.png", "image", "image/png", "photo", "image_id", table.AttachmentTypeImage, p},
		{"klip.mp4", "video", "video/mp4", "video", "video_id", table.AttachmentTypeVideo, mp4},
		{"klip.mp4", "document", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, mp4},
		{"foto.jpg", "", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, j},
		{"foto.png", "document", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, p},
		{"audio.MP3", "", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, []byte("mp3")},
		{"voice.ogg", "document", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, mockVoice()},
		{"audio.opus", "document", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, mockVoice()},
		{"audio.wav", "document", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, []byte("wav")},
		{"audio.flac", "document", "application/octet-stream", "document", "file_id", table.AttachmentTypeFile, []byte("flac")},
	} {
		input := mediaTestFile(t, tt.data)
		f, err := prepareSelection(t.Context(), tt.name, tt.kind, nil, input, false)
		if err != nil || f.mimeType != tt.mime || f.filename != tt.name || f.mercuryKind == "" {
			t.Fatal("wrong Mercury request", tt.name, tt.kind, err)
		}
		const caption = "opis załącznika"
		c := rowFixture(t)
		task := c.newSendTask(c.store.GetThread("20"), newOutgoing(), table.MEDIA)
		if err := f.setCaption(caption, false); err != nil {
			t.Fatal(err)
		}
		if err := uploadFBParts(task, []*mediaFile{f}, func() bool { return true }, func(*mediaFile) (int64, error) { return 13, nil }); err != nil ||
			len(c.sendTasks(task)) != 1 || task.Text != caption || task.SendType != table.MEDIA || len(task.AttachmentFBIds) != 1 || task.AttachmentFBIds[0] != 13 {
			t.Fatal("caption and attachment should be in one Mercury task")
		}
		got, err := io.ReadAll(f.stream)
		if err != nil || !bytes.Equal(got, tt.data) {
			t.Fatal("validation consumed upload bytes")
		}
		for _, field := range []string{"video_id", "file_id", "image_id", "gif_id", "audio_id"} {
			raw := []byte(`{"payload":{"metadata":{"0":{"` + field + `":13}}}}`)
			id, err := mercuryAttachmentID(raw, f.mercuryKind)
			if field == tt.field {
				if err != nil || id != 13 {
					t.Fatal("valid upload rejected", field, err)
				}
			} else if !errors.Is(err, ErrMediaKind) || id != 0 {
				t.Fatal("wrong kind would reach the send task", field, tt.kind)
			}
		}
		row := mediaAttachment("13", tt.class, "", "", f.width, f.height, f.filename, f.mimeType)
		if mediaKind(row) != tt.history || row.Filename != tt.name {
			t.Fatal("wrong Mercury history")
		}
	}
	for _, invalid := range []string{
		`{"image_id":1,"file_id":2}`, `{"image_id":0}`, `{"image_id":-2}`,
		`{"image_id":"unknown"}`, `{"other_id":23}`, `{"fbid":47}`,
	} {
		if id, err := mercuryAttachmentID([]byte(`{"payload":{"metadata":[`+invalid+`]}}`), kindImage); id != 0 || !errors.Is(err, ErrMedia) {
			t.Fatal("ambiguous or invalid response reached the send task", invalid)
		}
	}
	audio, err := prepareSelection(t.Context(), "music.mp3", "document", []byte("fixture"), nil, false)
	if err != nil || audio.mercuryKind != kindFile || audio.mercuryUpload().MimeType != "application/octet-stream" || audio.mercuryUpload().IsVoiceClip {
		t.Fatal("inline MP3 did not request a document")
	}
}

func TestEGKUploadRejectsMislabeledAndUnsafeSelections(t *testing.T) {
	j, p := uploadPhotos(t)
	for _, tt := range []struct {
		name, kind string
		data       []byte
	}{
		{"unsafe.jpg.exe", "image", j}, {"../photo.png", "image", p}, {"x\r\n.png", "image", p},
		{"CON.mp4", "video", uploadVideoHeader("vide")}, {"bad.png", "image", j}, {"bad.jpg", "image", p},
		{"bad.mp4", "video", p}, {"bad.mp4", "video", uploadVideoHeader("soun")}, {"bad.mp4", "image", j},
		{"bad.jpg", "video", uploadVideoHeader("vide")}, {"bad.jpg", "voice", j}, {"../name.txt", "document", j},
	} {
		for _, encrypted := range []bool{false, true} {
			if _, err := prepareSelection(t.Context(), tt.name, tt.kind, tt.data, nil, encrypted); !errors.Is(err, ErrMediaInput) {
				t.Fatal("invalid selection accepted", tt.name, tt.kind, err)
			}
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := prepareSelection(ctx, "photo.png", "image", p, nil, false); !errors.Is(err, context.Canceled) {
		t.Fatal("ignored cancellation")
	}
}

func TestEGKUploadTraceDistinguishesZeroFromUnreachedPhases(t *testing.T) {
	zero := int64(0)
	raw, err := json.Marshal(UploadTrace{Origin: "upload", PrepareMS: &zero, UploadMS: &zero})
	if err != nil || string(raw) != `{"origin":"upload","elapsed_ms":0,"prepare_ms":0,"upload_ms":0}` {
		t.Fatal("phase timing lost or fabricated", string(raw), err)
	}
}
