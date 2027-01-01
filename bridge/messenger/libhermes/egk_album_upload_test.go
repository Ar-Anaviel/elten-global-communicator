// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
)

func albumSelection(t *testing.T, kind string) (transfer.Album, [][]byte) {
	t.Helper()
	root := t.TempDir()
	for _, k := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(k, root)
	}
	j, p := uploadPhotos(t)
	names, data := []string{"a.jpg", "b.png", "c.jpeg"}, [][]byte{j, p, j}
	if kind == "video" {
		clip := uploadVideoHeader("vide")
		names, data = []string{"a.mp4", "b.MP4", "c.mp4"}, [][]byte{clip, clip, clip}
	}
	items := make(transfer.Album, len(names))
	for i, name := range names {
		id := fmt.Sprintf("%032x", i+1)
		if err := os.Mkdir(filepath.Join(root, "egk-transfer-"+id), 0700); err != nil {
			t.Fatal(err)
		}
		file, err := transfer.Create(id)
		if err != nil {
			t.Fatal(err)
		}
		_, err = file.Write(data[i])
		if closeErr := file.Close(); err != nil || closeErr != nil {
			t.Fatal(err, closeErr)
		}
		items[i] = transfer.AlbumItem{Name: name, MediaKind: kind, Transfer: id}
	}
	return items, data
}

func TestEGKAlbumPreflight(t *testing.T) {
	items, _ := albumSelection(t, "image")
	c := rowFixture(t)
	for _, pair := range [][2]string{{"11", "20"}, {"10", "90"}} {
		trace := &UploadTrace{}
		id, n, err := c.UploadAlbum(t.Context(), pair[0], pair[1], "", items, trace)
		if !errors.Is(err, ErrAccount) || id != "" || n != 0 || trace.PrepareMS != nil {
			t.Fatal("foreign account or hidden destination touched files")
		}
	}
	for _, tc := range []struct {
		name string
		err  error
	}{
		{"CON.jpeg", ErrMediaInput}, {"c.png", ErrMediaInput}, {"../c.jpeg", ErrMediaInput}, {"c.mp4", ErrMediaInput},
	} {
		items[2].Name = tc.name
		files, sources, err := prepareAlbum(t.Context(), items, nil)
		if !errors.Is(err, tc.err) || files != nil || sources != nil {
			t.Fatal("invalid last item did not stop the entire album", tc.name, err)
		}
	}
	items[2].Name, items[2].Transfer = "c.jpeg", fmt.Sprintf("%032x", 999)
	if _, _, err := prepareAlbum(t.Context(), items, nil); !errors.Is(err, ErrAlbumStorage) {
		t.Fatal("missing snapshot classified as a send attempt", err)
	}
}

func TestEGKAlbumMercury(t *testing.T) {
	for _, kind := range []string{"image", "video"} {
		t.Run(kind, func(t *testing.T) {
			items, data := albumSelection(t, kind)
			trace := &UploadTrace{Origin: "upload"}
			files, sources, err := prepareAlbum(t.Context(), items, trace)
			if err != nil {
				t.Fatal(err)
			}
			defer transfer.CloseAlbum(sources)
			c := rowFixture(t)
			out := newOutgoing()
			const caption = "one album caption"
			if err := files[0].setCaption(caption, false); err != nil {
				t.Fatal(err)
			}
			task := c.newSendTask(c.store.GetThread("20"), out, table.MEDIA)
			i := 0
			err = uploadFBParts(task, files, func() bool { return true }, func(f *mediaFile) (int64, error) {
				got, err := io.ReadAll(f.stream)
				if err != nil || !bytes.Equal(got, data[i]) || f.filename != items[i].Name ||
					f.mimeType != transfer.NativeMIME(kind, f.filename) || f.mercuryKind != kind {
					t.Fatal("incorrect streamed album part", i)
				}
				i++
				raw := fmt.Sprintf(`{"payload":{"metadata":[{"%s_id":%d}]}}`, kind, 100+i)
				return mercuryAttachmentID([]byte(raw), f.mercuryKind)
			})
			if err != nil || i != len(items) || trace.UploadMS == nil || trace.SendMS != nil || trace.AckMS != nil {
				t.Fatal("upload did not prepare a complete task", err, i)
			}
			tasks := c.sendTasks(task)
			raw, _ := json.Marshal(task)
			if len(tasks) != 1 || tasks[0] != task || task.SendType != table.MEDIA || task.Otid != out.otid ||
				task.Text != caption || bytes.Count(raw, []byte(caption)) != 1 ||
				!slices.Equal(task.AttachmentFBIds, []int64{101, 102, 103}) || !bytes.Contains(raw, []byte(`"attachment_fbids":[101,102,103]`)) {
				t.Fatal("expected exactly one native ordered album")
			}
		})
	}
}

func TestEGKAlbumMercuryInterrupted(t *testing.T) {
	items, _ := albumSelection(t, "image")
	c := rowFixture(t)
	for _, reason := range []error{ErrMediaKind, ErrAccount, ErrAlbumStorage} {
		files, sources, err := prepareAlbum(t.Context(), items, nil)
		if err != nil {
			t.Fatal(err)
		}
		task := c.newSendTask(c.store.GetThread("20"), newOutgoing(), table.MEDIA)
		active, calls := true, 0
		err = uploadFBParts(task, files, func() bool { return active }, func(f *mediaFile) (int64, error) {
			calls++
			if calls == 2 {
				switch reason {
				case ErrMediaKind:
					return mercuryAttachmentID([]byte(`{"payload":{"metadata":[{"file_id":12}]}}`), f.mercuryKind)
				case ErrAlbumStorage:
					if err := sources[1].File.Truncate(1); err != nil {
						t.Fatal(err)
					}
				case ErrAccount:
					active = false
				}
			}
			return int64(calls), nil
		})
		transfer.CloseAlbum(sources)
		if !errors.Is(err, reason) || calls != 2 || len(task.AttachmentFBIds) != 0 {
			t.Fatal("a partial Mercury task was made available", reason, calls, err)
		}
	}
}

func TestEGKAlbumMercuryConcurrentAcknowledgement(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.GROUP_THREAD)
	for _, chat := range []int64{0, 20, 30} {
		out := newOutgoing()
		out.confirmed = make(chan string, 1)
		c.addPending(out, "20")
		mid := (&methods.MetaMessageID{ChatType: 'g', ChatID: chat, Time: time.Now(), TxnID: out.otid}).String()
		if chat != 0 {
			c.resolvePending(out.otidStr, mid, "")
		}
		c.resolvePending(out.otidStr, "", "request timed out")
		got, err := c.confirmOutgoing(t.Context(), c.store.GetThread("20"), "10", 20, out, nil, nil, nil)
		if chat == 20 && (err != nil || got != mid) || chat != 20 && (err == nil || got != "") ||
			c.store.GetMessage(mid) != nil || len(c.pending) != 0 {
			t.Fatal("late timeout lost an acknowledgement or confirmed an unrelated album", chat, err)
		}
	}
}

type albumUploadMock struct {
	encryptedMedia
	mediaType whatsmeow.MediaType
	data      [][]byte
	uploaded  int
	failAt    int
}

func (u *albumUploadMock) UploadReader(ctx context.Context, in io.Reader, scratch io.ReadWriteSeeker, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
	data, err := io.ReadAll(io.TeeReader(in, scratch))
	if err != nil || u.uploaded >= len(u.data) || !bytes.Equal(data, u.data[u.uploaded]) || kind != u.mediaType || ctx.Value(mediaUploadSize{}) != int64(len(data)) {
		return whatsmeow.UploadResponse{}, errors.New("wrong encrypted part")
	}
	u.uploaded++
	if u.uploaded == u.failAt {
		return whatsmeow.UploadResponse{}, ErrMedia
	}
	sum := sha256.Sum256(data)
	return whatsmeow.UploadResponse{FileLength: uint64(len(data)), DirectPath: "/synthetic",
		MediaKey: bytes.Repeat([]byte{1}, 32), FileSHA256: sum[:], FileEncSHA256: bytes.Repeat([]byte{2}, 32)}, nil
}

func TestEGKAlbumEncrypted(t *testing.T) {
	for _, tc := range []struct {
		scenario                     string
		uploads, attempts, confirmed int
		want                         error
	}{
		{"image", 3, 3, 3, nil}, {"video", 3, 3, 3, nil},
		{"upload-error", 2, 0, 0, ErrMedia}, {"changed-destination", 3, 0, 0, ErrAccount},
		{"signed-out", 3, 1, 0, ErrAccount},
		{"no-first-ack", 3, 1, 0, ErrAlbumUncertain}, {"no-second-ack", 3, 2, 1, ErrAlbumUncertain},
		{"wrong-id", 3, 3, 2, ErrAlbumUncertain}, {"cancelled", 3, 1, 1, ErrAlbumUncertain},
	} {
		t.Run(tc.scenario, func(t *testing.T) {
			kind, history, mediaType := "image", "photo", whatsmeow.MediaImage
			if tc.scenario == "video" {
				kind, history, mediaType = "video", "video", whatsmeow.MediaVideo
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			items, data := albumSelection(t, kind)
			trace := &UploadTrace{Origin: "upload"}
			files, sources, err := prepareAlbum(ctx, items, trace)
			if err != nil {
				t.Fatal(err)
			}
			defer transfer.CloseAlbum(sources)
			c := rowFixture(t)
			c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
			const caption = "Zdjęcia i filmy 🎞️\n@everyone"
			if err := files[0].setCaption(caption, true); err != nil {
				t.Fatal(err)
			}
			mock := &albumUploadMock{mediaType: mediaType, data: data}
			if tc.scenario == "upload-error" {
				mock.failAt = 2
			}
			out := newOutgoing()
			var attempts, saved []string
			id, count, err := c.transmitAlbum(ctx, out, files, encryptedAlbum{
				client: mock,
				ready:  func() bool { return tc.scenario != "changed-destination" || mock.uploaded < len(items) },
				publish: func(part outgoing, content *waConsumerApplication.ConsumerApplication_Content, meta *waMsgApplication.MessageApplication_Metadata) (whatsmeow.SendResponse, error) {
					i := len(attempts)
					if mock.uploaded != len(items) || meta.GetGroupIndex() != uint32(i) || meta.GetGroupSize() != uint32(len(items)) ||
						meta.GetGroupID() != out.otidStr || i == 0 && part.otidStr != out.otidStr || slices.Contains(attempts, part.otidStr) ||
						kind == "image" && content.GetImageMessage() == nil || kind == "video" && content.GetVideoMessage() == nil {
						t.Fatal("wrong encrypted album envelope", i)
					}
					received := &messageRow{ID: part.otidStr}
					if !fillConsumerContent(received, content) || len(received.Mentions) != 0 ||
						i == 0 && received.Text != caption || i > 0 && (content.GetImageMessage().GetCaption() != nil || content.GetVideoMessage().GetCaption() != nil) {
						t.Fatal("recipient caption should occur once on the first part", i)
					}
					attempts = append(attempts, part.otidStr)
					if tc.scenario == "signed-out" {
						return whatsmeow.SendResponse{}, whatsmeow.ErrNotLoggedIn
					}
					if tc.scenario == "no-first-ack" || tc.scenario == "no-second-ack" && i == 1 {
						return whatsmeow.SendResponse{}, context.DeadlineExceeded
					}
					if tc.scenario == "cancelled" {
						cancel()
					}
					resp := whatsmeow.SendResponse{ID: part.otidStr, Timestamp: time.Unix(int64(20+i), 0)}
					if tc.scenario == "wrong-id" && i == 2 {
						resp.ID = attempts[0]
					}
					return resp, nil
				},
				store: func(part outgoing, row *messageRow, resp whatsmeow.SendResponse) {
					if part.otidStr != resp.ID || len(row.Attachments) != 1 {
						t.Fatal("lost message identity")
					}
					row.ID, row.ThreadID, row.SenderID, row.Timestamp = resp.ID, "20", c.Owner(), resp.Timestamp.UnixMilli()
					row.WAChat = "20@msgr"
					if err := c.store.PutMessage(row); err != nil {
						t.Fatal(err)
					}
					saved = append(saved, row.ID)
				},
			})
			if !errors.Is(err, tc.want) || mock.uploaded != tc.uploads || len(attempts) != tc.attempts ||
				count != tc.confirmed || len(saved) != count || err != nil && id != "" || err == nil && id != saved[count-1] {
				t.Fatal("wrong delivery result", err, mock.uploaded, len(attempts), count, len(saved))
			}
			if trace.UploadMS == nil || (trace.SendMS != nil) != (tc.attempts > 0) || trace.AckMS != nil {
				t.Fatal("invalid trace stages")
			}
			if temp, err := filepath.Glob(filepath.Join(os.TempDir(), "egk-forward-*")); err != nil || len(temp) > 0 {
				t.Fatal("encrypted temporary files left behind")
			}
			if count == 0 {
				return
			}
			rows, _, err := c.HistoryRows(t.Context(), "20", 0)
			if err != nil || len(rows) != 3 || rows[2]["id"] != saved[count-1] || rows[2]["mine"] != true ||
				rows[2]["album"] != true || rows[2]["album_size"] != len(items) || rows[2]["text"] != caption ||
				c.CaptionStatus(c.Owner(), "20", saved[count-1], caption) != "" {
				t.Fatal("wrong sent album projection", err)
			}
			attachments := rows[2]["attachments"].([]Fields)
			if len(attachments) != count {
				t.Fatal("history included unconfirmed parts")
			}
			for i, a := range attachments {
				selected, err := c.selectMedia("20", saved[count-1], a["token"].(string))
				if err != nil || selected.message != saved[i] || a["name"] != items[i].Name || a["kind"] != history || a["downloadable"] != true {
					t.Fatal("wrong attachment identity", i, err)
				}
			}
		})
	}
}
