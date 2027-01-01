package transfer

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"unicode/utf8"
)

// An album is a control frame. Even the smallest items are passed through
// private snapshots, never as inline data or caller-supplied paths.
type Album []AlbumItem

type AlbumItem struct {
	Name      string `json:"name"`
	MediaKind string `json:"media_kind"`
	Transfer  string `json:"transfer"`
}

func ValidAlbum(items []AlbumItem) bool {
	if len(items) < 2 {
		return false
	}
	seen := make(map[string]bool, len(items))
	for _, item := range items {
		if !Valid(item.Transfer) || seen[item.Transfer] || item.MediaKind != items[0].MediaKind ||
			NativeMIME(item.MediaKind, item.Name) == "" {
			return false
		}
		seen[item.Transfer] = true
	}
	return true
}

func (a *Album) UnmarshalJSON(raw []byte) error {
	if *a != nil || len(raw) > 64<<10 || !utf8.Valid(raw) {
		return ErrInvalidMedia
	}
	var items []AlbumItem
	if err := json.Unmarshal(raw, &items); err != nil || !ValidAlbum(items) {
		return ErrInvalidMedia
	}
	*a = items
	return nil
}

// The ordinary JSON struct decoder accepts repeated and case-insensitive
// field names. Neither is safe for selection of the file or its media type.
func (item *AlbumItem) UnmarshalJSON(raw []byte) error {
	d := json.NewDecoder(bytes.NewReader(raw))
	if tok, err := d.Token(); err != nil || tok != json.Delim('{') {
		return ErrInvalidMedia
	}
	var parsed AlbumItem
	for d.More() {
		key, err := d.Token()
		if err != nil {
			return ErrInvalidMedia
		}
		var field *string
		switch key {
		case "name":
			field = &parsed.Name
		case "media_kind":
			field = &parsed.MediaKind
		case "transfer":
			field = &parsed.Transfer
		default:
			return ErrInvalidMedia
		}
		if *field != "" || d.Decode(field) != nil || *field == "" {
			return ErrInvalidMedia
		}
	}
	if tok, err := d.Token(); err != nil || tok != json.Delim('}') || d.Decode(new(any)) != io.EOF ||
		parsed.Name == "" || parsed.MediaKind == "" || parsed.Transfer == "" {
		return ErrInvalidMedia
	}
	*item = parsed
	return nil
}

// Any cancelled or replaced snapshot cancels the whole album.
func WatchAlbum(parent context.Context, items []AlbumItem) (context.Context, context.CancelFunc) {
	if !ValidAlbum(items) {
		ctx, cancel := context.WithCancel(parent)
		cancel()
		return ctx, cancel
	}
	ids := make([]string, len(items))
	for i, item := range items {
		ids[i] = item.Transfer
	}
	return watchTransfers(parent, ids)
}

type AlbumFile struct {
	File    *os.File
	MIME    string
	Details MediaDetails
	Stat    os.FileInfo
}

func (f AlbumFile) Unchanged() bool {
	if f.File == nil || f.Stat == nil {
		return false
	}
	stat, err := f.File.Stat()
	return err == nil && stat.Size() == f.Stat.Size() && stat.ModTime().Equal(f.Stat.ModTime())
}

// Inspect the whole selection before uploading its first item. The same
// open files are used for upload, never a second lookup by name.
func OpenAlbum(ctx context.Context, items []AlbumItem) ([]AlbumFile, error) {
	if !ValidAlbum(items) {
		return nil, ErrInvalidMedia
	}
	files := make([]AlbumFile, 0, len(items))
	for _, item := range items {
		f, err := inspectAlbumFile(ctx, item)
		if err != nil {
			CloseAlbum(files)
			return nil, err
		}
		files = append(files, f)
	}
	return files, nil
}

func inspectAlbumFile(ctx context.Context, item AlbumItem) (AlbumFile, error) {
	if err := ctx.Err(); err != nil {
		return AlbumFile{}, err
	}
	source, err := Open(item.Transfer)
	if err != nil {
		return AlbumFile{}, err
	}
	f := AlbumFile{File: source, MIME: NativeMIME(item.MediaKind, item.Name)}
	if f.Stat, err = source.Stat(); err == nil {
		f.Details, err = InspectMedia(ctx, source, f.Stat.Size(), f.MIME)
	}
	if err == nil && !f.Unchanged() {
		err = errInvalid
	}
	if err != nil {
		source.Close()
		return AlbumFile{}, err
	}
	return f, nil
}

func CloseAlbum(files []AlbumFile) {
	for _, f := range files {
		if f.File != nil {
			f.File.Close()
		}
	}
}
