package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func TestAlbumProtocol(t *testing.T) {
	server := &server{}
	items := make(transfer.Album, 101)
	for i := range items {
		items[i] = transfer.AlbumItem{Name: "file.png", MediaKind: "image", Transfer: fmt.Sprintf("%032x", i)}
	}
	files := items[:100]
	encoded, _ := json.Marshal(files)
	line := `{"op":"album","chat":"fixture","items":` + string(encoded) + `}`
	r, valid := parseRequest([]byte(line))
	if !valid || !r.validAlbum() || server.execute(r)["error"] != "offline" {
		t.Fatal("valid album frame rejected")
	}
	if _, ok := parseRequest([]byte(line + strings.Repeat(" ", normalFrameLimit))); ok {
		t.Fatal("oversized album frame accepted")
	}
	for _, bad := range []request{
		{Op: "album", Chat: "fixture", Items: &items},
		{Op: "album", Chat: "fixture"},
		{Op: "album", Chat: "fixture", Items: &files, Name: "file.png"},
		{Op: "album", Chat: "fixture", Items: &files, Transfer: transferFixture},
		{Op: "album", Chat: "fixture", Items: &files, MediaKind: "image"},
		{Op: "album", Chat: "fixture", Items: &files, Text: " \n\t"},
		{Op: "album", Chat: "fixture", Items: &files, ReplyTo: new("quote")},
		{Op: "hello", Items: &files},
		{Op: "document", Chat: "fixture", Items: &files, Name: "file.png", Transfer: transferFixture},
	} {
		if got := server.execute(bad); got["error"] != "format" || bad.Op == "album" && got["confirmed_count"] != 0 {
			t.Fatal("invalid album control frame")
		}
	}
	files[0].Name = "CON.png"
	if server.execute(request{Op: "album", Chat: "fixture", Items: &files})["error"] != "format" {
		t.Fatal("unsafe name")
	}
}

func albumSelection(t *testing.T, chat, kind string, badLast bool) (request, [][]byte) {
	t.Helper()
	temp := t.TempDir()
	for _, key := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(key, temp)
	}
	items := make(transfer.Album, 3)
	payloads := make([][]byte, len(items))
	for i := range items {
		id := fmt.Sprintf("%032x", i+1)
		name := "sample.mp4"
		data := sampleMovie()
		data[len(data)-1] += byte(i)
		if kind == "image" {
			name = "sample.png"
			var b bytes.Buffer
			if err := png.Encode(&b, image.NewRGBA(image.Rect(0, 0, i+4, 7))); err != nil {
				t.Fatal(err)
			}
			data = b.Bytes()
		}
		if badLast && i == len(items)-1 {
			data = []byte("wrong type")
		}
		dir := filepath.Join(os.TempDir(), "egk-transfer-"+id)
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "payload"), data, 0600); err != nil {
			t.Fatal(err)
		}
		payloads[i] = data
		items[i] = transfer.AlbumItem{Name: name, MediaKind: kind, Transfer: id}
	}
	return request{Op: "album", Chat: chat, Items: &items}, payloads
}

func TestSendAlbum(t *testing.T) {
	for _, spec := range []struct {
		scenario, reason      string
		uploads, sends, count int
	}{
		{"self-video", "", 3, 4, 3},
		{"group-image", "", 3, 4, 3},
		{"alias", "", 3, 4, 3},
		{"peer-alias", "", 3, 4, 3},
		{"early-echo", "", 3, 4, 3},
		{"wrong-alias", "uncertain", 3, 1, 0},
		{"invalid-last", "format", 0, 0, 0},
		{"readonly", "readonly", 0, 0, 0},
		{"second-upload", "timeout", 2, 0, 0},
		{"invalid-response", "media_response", 3, 0, 0},
		{"permissions", "readonly", 3, 0, 0},
		{"header-error", "uncertain", 3, 1, 0},
		{"header-chat", "uncertain", 3, 1, 0},
		{"header-id", "uncertain", 3, 1, 0},
		{"first-sender", "uncertain", 3, 2, 0},
		{"second-error", "uncertain", 3, 3, 1},
		{"second-id", "uncertain", 3, 3, 1},
		{"second-chat", "uncertain", 3, 3, 1},
		{"cancelled-after-ack", "uncertain", 3, 2, 1},
	} {
		t.Run(spec.scenario, func(t *testing.T) {
			s, thread := selfMediaSession(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			self := thread.chat
			kind, history, class := "video", "video", whatsmeow.MediaVideo
			if spec.scenario == "group-image" {
				thread = s.book.ensure(types.NewJID("111-222", types.GroupServer), 100)
				kind, history, class = "image", "photo", whatsmeow.MediaImage
			}
			destination, author := thread.chat, self
			if spec.scenario == "alias" {
				author = types.NewJID("900", types.HiddenUserServer)
				destination = author
				s.client.Store.LID = author
			} else if spec.scenario == "peer-alias" || spec.scenario == "wrong-alias" {
				thread = s.book.ensure(types.NewJID("5555", types.DefaultUserServer), 100)
				destination = types.NewJID("888", types.HiddenUserServer)
				s.client.Store.LIDs = fixtureAliases{pn: thread.chat, lid: destination}
				if spec.scenario == "wrong-alias" {
					destination = types.NewJID("999", types.HiddenUserServer)
				}
			}
			if spec.scenario == "readonly" {
				thread.ReadOnly = true
			}
			req, payloads := albumSelection(t, thread.ID, kind, spec.scenario == "invalid-last")
			if spec.scenario != "self-video" {
				req.Text = "FIRST-ONLY\nZażółć 😄"
			}
			expected := func(index int) string {
				if index == 0 {
					return req.Text
				}
				return ""
			}
			uploads, sends := 0, 0
			var issued []string
			upload := func(ctx context.Context, source io.Reader, tmp io.ReadWriteSeeker, k whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
				data, err := io.ReadAll(source)
				if err != nil || k != class || ctx.Value(uploadContext{}) != k || tmp == nil || sends != 0 || uploads >= len(payloads) || !bytes.Equal(data, payloads[uploads]) {
					t.Fatal("unexpected upload order or bytes")
				}
				uploads++
				if spec.scenario == "second-upload" && uploads == 2 {
					return whatsmeow.UploadResponse{}, context.DeadlineExceeded
				}
				if spec.scenario == "permissions" && uploads == 3 {
					thread.ReadOnly = true
				}
				result := sampleUpload(data)
				if spec.scenario == "invalid-response" && uploads == 3 {
					result.DirectPath = "/v/invalid"
				}
				return result, nil
			}
			send := func(ctx context.Context, to types.JID, m *waE2E.Message, extra ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
				sends++
				if to != thread.chat || uploads != len(payloads) || len(extra) != 1 || !validID(extra[0].ID) || slices.Contains(issued, extra[0].ID) {
					t.Fatal("wrong target, missing upload or reused id")
				}
				issued = append(issued, extra[0].ID)
				ack := whatsmeow.SendResponse{ID: extra[0].ID, Chat: destination, Sender: author, Timestamp: time.Unix(100+int64(sends), 0)}
				other := types.NewJID("5678", types.DefaultUserServer)
				if sends == 1 {
					header := m.AlbumMessage
					if header == nil || m.GetConversation() != "" || m.ExtendedTextMessage != nil || m.ImageMessage != nil || m.VideoMessage != nil || m.DocumentMessage != nil ||
						header.GetExpectedImageCount()+header.GetExpectedVideoCount() != 3 || (header.GetExpectedImageCount() == 3) != (kind == "image") {
						t.Fatal("invalid album header")
					}
					switch spec.scenario {
					case "header-error":
						return ack, context.DeadlineExceeded
					case "header-chat":
						ack.Chat = other
					case "header-id":
						ack.ID = "other"
					}
				} else {
					assoc := m.GetMessageContextInfo().GetMessageAssociation()
					key := assoc.GetParentMessageKey()
					if assoc.GetAssociationType() != waE2E.MessageAssociation_MEDIA_ALBUM || !key.GetFromMe() || key.GetID() != issued[0] || key.GetRemoteJID() != destination.String() || key.GetParticipant() != "" {
						t.Fatal("wrong association")
					}
					caption, meta, quoted := content(m)
					if caption != expected(sends-2) || meta == nil || meta.Kind != history || quoted != nil || m.AlbumMessage != nil || m.DocumentMessage != nil || downloadMetadata(m, meta) == nil {
						t.Fatal("invalid media envelope")
					}
					if spec.scenario == "early-echo" {
						event := sampleEvent(to, ack.ID, ack.Timestamp.Unix())
						event.Info.IsFromMe = true
						event.Info.Sender = author
						event.Message = m
						s.incoming(event)
					}
					if sends == 2 {
						switch spec.scenario {
						case "first-sender":
							ack.Sender = other
						case "cancelled-after-ack":
							cancel()
						}
					}
					if sends == 3 {
						switch spec.scenario {
						case "second-error":
							return ack, context.DeadlineExceeded
						case "second-id":
							ack.ID = issued[1]
						case "second-chat":
							ack.Chat = other
						}
					}
				}
				return ack, nil
			}
			got := s.sendAlbum(ctx, thread, req, upload, send)
			if uploads != spec.uploads || sends != spec.sends {
				t.Fatalf("uploads %d, sends %d", uploads, sends)
			}
			stored := spec.count
			if spec.scenario == "cancelled-after-ack" {
				stored = 0
			}
			if len(thread.messages) != stored {
				t.Fatalf("incorrect local history %d", len(thread.messages))
			}
			if spec.reason != "" {
				if got["ok"] != false || got["error"] != spec.reason || got["confirmed_count"] != spec.count || got["ids"] != nil {
					t.Fatalf("error %v, count %v", got["error"], got["confirmed_count"])
				}
			} else {
				if got["ok"] != true || !slices.Equal(issued[1:], got["ids"].([]string)) || thread.byID[issued[0]] != nil {
					t.Fatal("unexpected header in response or history")
				}
				s.book, _ = historyCycle(t, &s.book)
				thread = s.book.lookup(thread.chat)
			}
			for i := 0; i < stored; i++ {
				entry := thread.byID[issued[i+1]]
				if entry == nil || !entry.Mine || entry.Text != expected(i) || entry.Media.Kind != history || !s.canDownloadMedia(thread, entry) || !bytes.Equal(entry.download.digest, sampleUpload(payloads[i]).FileSHA256) {
					t.Fatal("lost album item")
				}
			}
			trace := got["media_trace"].(mediaTrace)
			if trace.Origin != "upload" || (trace.UploadMS != nil) != (uploads > 0) || (trace.SendMS != nil) != (sends > 0) || trace.ErrorType != spec.reason {
				t.Fatal("incorrect album trace")
			}
			raw, _ := json.Marshal(got)
			if bytes.Contains(raw, []byte("FIRST-ONLY")) || bytes.Contains(raw, []byte("sample.")) || bytes.Contains(raw, []byte("transfer")) || bytes.Contains(raw, []byte(samplePath)) {
				t.Fatal("private metadata in result")
			}
		})
	}
}
