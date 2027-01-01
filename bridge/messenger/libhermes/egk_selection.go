// EGK adaptation of LibHermes, GNU AGPL v3.
package libhermes

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"egc.local/sessionvault/transfer"
)

// The selector binds a specific attachment to its original message and media.
// Ruby never receives download addresses, encryption credentials or DB indexes.
type mediaSelection struct {
	message      string
	index        int
	token        string
	downloadable bool
	videoName    string
}

func (row *messageRow) mediaSelection(index int) mediaSelection {
	a := row.Attachments[index]
	h := sha256.New()
	fmt.Fprintf(h, "%q:%q:%q:%d:%q:%q:%q:%q:%q", row.ThreadID, row.SenderID, row.ID, index, a.ID, a.Kind, a.Filename, a.MimeType, a.URL)
	if a.Kind == kindAudio {
		fmt.Fprintf(h, ":%q:%d", mediaKind(a.apiAttachment), a.AudioSeconds)
	}
	if part := a.Album; part != nil {
		fmt.Fprintf(h, ":%q:%d:%d", part.ID, part.Index, part.Size)
	}
	_, err := checkedAttachment(row, row.ThreadID, index)
	valid := err == nil
	if w := a.WA; w != nil {
		fmt.Fprintf(h, ":%q:%q:%x:%x", w.ObjectID, w.MediaType, w.SHA256, w.EncSHA256)
		// Expired archive paths can be renewed without changing the file.
		valid = valid && (validEncryptedMedia(w) || w.Archive && w.ObjectID != "" && validMediaKeys(w))
	} else {
		u, err := url.Parse(a.URL)
		valid = valid && err == nil && metaMediaURL(u)
	}
	return mediaSelection{message: row.ID, index: index, token: hex.EncodeToString(h.Sum(nil)[:16]), downloadable: valid}
}

var reservedVideoName = regexp.MustCompile(`(?i)^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]) *\.`)

func safeMediaName(name string) bool {
	return !strings.HasPrefix(name, ".") && validUploadName(name)
}

func validUploadName(name string) bool {
	if name == "" || len(name) > 180 || !utf8.ValidString(name) || strings.TrimSpace(name) != name ||
		strings.Trim(strings.TrimSuffix(name, filepath.Ext(name)), ". ") == "" ||
		strings.ContainsAny(name, `\/:*?"<>|`) || reservedVideoName.MatchString(name) {
		return false
	}
	for _, r := range name {
		if !unicode.IsPrint(r) || unicode.In(r, unicode.Other_Default_Ignorable_Code_Point, unicode.Variation_Selector) || r == utf8.RuneError {
			return false
		}
	}
	return true
}

func (a apiAttachment) nativeVideoName() string {
	if a.Kind != kindVideo && a.Kind != kindGIF {
		return ""
	}
	ext := transfer.VideoExtension(a.MimeType)
	if a.Kind == kindGIF && ext == "" {
		return ""
	}
	original := filepath.Ext(a.Filename)
	if ext == "" || ext == ".video" {
		ext = ".video"
		if transfer.IsVideoExtension(original) {
			ext = strings.ToLower(original)
		}
	}
	if (strings.EqualFold(original, ext) || ext == ".mpeg" && strings.EqualFold(original, ".mpg")) && safeMediaName(a.Filename) {
		return a.Filename
	}
	return "Messenger" + ext
}

func (a apiAttachment) mediaName() string {
	return firstNonEmpty(a.nativeVideoName(), a.Filename)
}

func (s mediaSelection) downloadName(typ string) string {
	if s.videoName != "" {
		if strings.EqualFold(filepath.Ext(s.videoName), ".video") {
			if ext := transfer.VideoExtension(typ); ext != "" {
				return "Messenger" + ext
			}
		}
		return s.videoName
	}
	ext := map[string]string{
		"image/jpeg": ".jpg", "image/png": ".png", "image/gif": ".gif", "image/webp": ".webp",
		"application/pdf": ".pdf", "audio/ogg": ".ogg", "audio/opus": ".ogg", "audio/mpeg": ".mp3", "audio/mp4": ".m4a",
		"audio/aac": ".aac", "audio/flac": ".flac", "audio/wav": ".wav",
		"video/mp4": ".mp4", "text/plain": ".txt",
	}[typ]
	return "Messenger" + firstNonEmpty(ext, ".bin")
}

func (a apiAttachment) audioDuration() int {
	if a.Kind != kindAudio || a.AudioSeconds > transfer.MaxMediaSeconds {
		return 0
	}
	return int(a.AudioSeconds)
}

func (a apiAttachment) mediaFields(kind string) Fields {
	f := Fields{"kind": kind, "name": a.mediaName()}
	if seconds := a.audioDuration(); seconds > 0 {
		f["seconds"] = seconds
	}
	return f
}

func (m apiMessage) mediaFields() []Fields {
	if len(m.Attachments) < 2 && m.albumPart() == nil {
		return nil
	}
	var files []Fields
	for _, a := range m.Attachments {
		if kind := mediaKind(a); kind != "" {
			file := a.mediaFields(kind)
			file["token"], file["downloadable"] = a.selection.token, a.selection.downloadable
			files = append(files, file)
		}
	}
	return files
}

func (m apiMessage) photoCount() int {
	count := 0
	for _, a := range m.Attachments {
		switch mediaKind(a) {
		case "photo":
			count++
		case "":
		default:
			return 0
		}
	}
	return count
}

func (c *Core) selectMedia(id, mid, token string) (mediaSelection, error) {
	row := c.store.GetMessage(mid)
	if !c.embedded || row == nil || row.IsUnsent || row.ThreadID != id || !c.Visible(id) {
		return mediaSelection{}, ErrAccount
	}
	m := c.albumMessage(row.toAPI(c.selfID(), nil))
	if m.albumPart() != nil && token == "" {
		return mediaSelection{}, ErrAccount
	}
	var selected mediaSelection
	for _, a := range m.Attachments {
		if mediaKind(a) == "" || token != "" && a.selection.token != token {
			continue
		}
		if selected.message != "" {
			return mediaSelection{}, ErrAccount
		}
		selected = a.selection
		selected.videoName = a.nativeVideoName()
	}
	if selected.message == "" || !selected.downloadable {
		return mediaSelection{}, ErrAccount
	}
	return selected, nil
}

func (c *Core) DownloadSelected(ctx context.Context, id, mid, token string, file *os.File) (data []byte, name string, err error) {
	selection, err := c.selectMedia(id, mid, token)
	if err != nil {
		return nil, "", err
	}
	data, typ, err := c.download(ctx, id, selection.message, selection.index, selection.token, file)
	if err != nil {
		return nil, "", err
	}
	current, problem := c.selectMedia(id, mid, token)
	if problem != nil || current != selection {
		clear(data)
		return nil, "", ErrAccount
	}
	return data, selection.downloadName(typ), nil
}
