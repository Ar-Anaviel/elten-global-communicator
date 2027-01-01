package transfer

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestAlbumControlFrame(t *testing.T) {
	first := `{"name":"a.png","media_kind":"image","transfer":"0123456789abcdef0123456789abcdef"}`
	second := `{"name":"a.jpg","media_kind":"image","transfer":"fedcba9876543210fedcba9876543210"}`
	valid := "[" + first + "," + second + "]"
	var a Album
	if err := json.Unmarshal([]byte(valid), &a); err != nil || len(a) != 2 || a[0].Name != "a.png" || a[1].Name != "a.jpg" {
		t.Fatal("valid selection rejected")
	}
	if err := json.Unmarshal([]byte(valid), &a); err == nil {
		t.Fatal("repeated items field accepted")
	}
	for _, bad := range []string{"[]", "null", "[" + first + "]", "[" + first + "," + first + "]", strings.Replace(valid, "name", "Name", 1),
		strings.Replace(valid, `"name"`, `"name":"x.png","name"`, 1),
		strings.Replace(valid, `"name"`, `"data":"xx","name"`, 1),
		strings.Replace(valid, `"name"`, `"name":null,"name"`, 1),
		strings.Replace(valid, `"media_kind":"image",`, "", 1),
		strings.Replace(valid, `"image"`, `"document"`, 1),
		strings.Replace(valid, "a.jpg", "../a.jpg", 1),
		strings.Replace(valid, "a.jpg", "a.mp4", 1),
		strings.Replace(valid, `"a.jpg","media_kind":"image"`, `"a.mp4","media_kind":"video"`, 1),
		strings.Replace(valid, "a.jpg", strings.Repeat("a", 65536)+".jpg", 1),
	} {
		var got Album
		if json.Unmarshal([]byte(bad), &got) == nil || got != nil {
			t.Fatal("invalid album decoded")
		}
	}
}

func TestOpenAndCancelAlbum(t *testing.T) {
	temp := t.TempDir()
	for _, k := range []string{"TEMP", "TMP", "TMPDIR"} {
		t.Setenv(k, temp)
	}
	items := Album{{"a.png", "image", "0123456789abcdef0123456789abcdef"}, {"b.png", "image", "fedcba9876543210fedcba9876543210"}}
	var data bytes.Buffer
	if err := png.Encode(&data, image.NewRGBA(image.Rect(0, 0, 9, 5))); err != nil {
		t.Fatal(err)
	}
	dir := func(i int) string { return filepath.Join(os.TempDir(), "egk-transfer-"+items[i].Transfer) }
	for i := range items {
		if err := os.Mkdir(dir(i), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir(i), "payload"), data.Bytes(), 0600); err != nil {
			t.Fatal(err)
		}
	}
	ctx, stop := WatchAlbum(t.Context(), items)
	defer stop()
	files, err := OpenAlbum(ctx, items)
	if err != nil || len(files) != 2 {
		t.Fatal(err)
	}
	defer func() { CloseAlbum(files) }()
	for _, file := range files {
		if !file.Unchanged() || file.MIME != "image/png" || file.Details.Width != 9 || file.Details.Height != 5 {
			t.Fatal("snapshot metadata")
		}
	}
	if files[1].File.Truncate(1) != nil || files[1].Unchanged() {
		t.Fatal("undetected mutation")
	}
	CloseAlbum(files)
	files = nil
	if partial, err := OpenAlbum(ctx, items); err != ErrInvalidMedia || partial != nil {
		t.Fatal("accepted partially valid selection")
	}
	if err := os.WriteFile(filepath.Join(dir(1), "cancel"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ctx.Done():
	case <-time.After(3 * time.Second):
		t.Fatal("cancellation of the second item did not stop the album")
	}
	stop()
	if _, err := os.Stat(dir(1)); !os.IsNotExist(err) {
		t.Fatal("left cancelled snapshot")
	}
	if _, err := os.Stat(filepath.Join(dir(0), "payload")); err != nil {
		t.Fatal("deleted live snapshot")
	}
	if _, err := OpenAlbum(ctx, items); err != context.Canceled {
		t.Fatal("ignored cancellation")
	}
}
