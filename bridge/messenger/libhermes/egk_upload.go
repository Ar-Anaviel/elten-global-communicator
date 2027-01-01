// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"errors"
	"io"
	"mime"
	"os"
	"path/filepath"
	"strings"
	"time"

	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/transfer"
)

var ErrMediaKind = errors.New("Messenger classified the upload as a different attachment type")
var ErrMediaInput = errors.New("invalid Messenger upload selection")
var ErrCaptionUnsupported = errors.New("Messenger attachment has no caption field")

// Keep the caption in the message envelope. It is not a filename, an
// upload parameter, or a separate text message. Encrypted documents only
// support the media transport and filename, even for an MP4 sent as a file.
func (f *mediaFile) setCaption(text string, encrypted bool) error {
	if !messagetext.ValidCaption(text, messagetext.Messenger) {
		return ErrMediaInput
	}
	if text != "" && (f.kind == kindAudio || encrypted && !encryptedCaptionKind(f.kind)) {
		return ErrCaptionUnsupported
	}
	f.caption = text
	return nil
}

func encryptedCaptionKind(kind string) bool {
	return kind == kindImage || kind == kindVideo || kind == kindGIF
}

// LightSpeed can acknowledge an upload's message ID before the message
// itself arrives. Check the existing sync result without waiting, creating
// a local text echo, or retrying the attachment. An encrypted acknowledgement
// already covers the whole message, including the first part's caption.
func (c *Core) CaptionStatus(owner, threadID, mid, caption string) string {
	if caption == "" {
		return ""
	}
	if !c.embedded || owner == "" || c.Owner() != owner || mid == "" || !c.Visible(threadID) {
		return "unconfirmed"
	}
	row := c.store.GetMessage(mid)
	if row == nil || row.SenderID != owner || row.ThreadID != threadID || row.IsUnsent || row.IsEdited || row.IsSystem {
		return "unconfirmed"
	}
	if row.WAChat != "" || row.Text == caption {
		return ""
	}
	if row.Text == "" && len(row.Attachments) > 0 {
		return "omitted"
	}
	return "unconfirmed"
}

// An absent stage did not run. A zero duration is a real measurement.
// Encrypted sends receive their acknowledgement in SendFBMessage itself.
type UploadTrace struct {
	Origin    string `json:"origin"`
	ElapsedMS int64  `json:"elapsed_ms"`
	PrepareMS *int64 `json:"prepare_ms,omitempty"`
	UploadMS  *int64 `json:"upload_ms,omitempty"`
	SendMS    *int64 `json:"send_ms,omitempty"`
	AckMS     *int64 `json:"ack_ms,omitempty"`
}

func sinceMS(start time.Time) *int64 {
	elapsed := time.Since(start).Milliseconds()
	return &elapsed
}

// Explicit user selections are distinct from forwarding existing attachments.
// Never silently change presentation when the selected media fails validation.
func prepareSelection(ctx context.Context, name, kind string, data []byte, file *os.File, encrypted bool) (*mediaFile, error) {
	if !validUploadName(name) {
		return nil, ErrMediaInput
	}
	f, err := prepareUpload(ctx, name, "", data, "", file)
	if err != nil {
		if errors.Is(err, ErrMedia) || errors.Is(err, ErrMediaLimit) {
			return nil, ErrMediaInput
		}
		return nil, err
	}
	if kind == "" || kind == "document" {
		// Mercury chooses the attachment class during upload. Request a
		// generic file and require a file ID before publishing it.
		mediaMIME := firstNonEmpty(transfer.NativeMIME("image", name), transfer.NativeMIME("video", name))
		switch strings.ToLower(filepath.Ext(name)) {
		case ".mp3":
			mediaMIME = "audio/mpeg"
		case ".ogg", ".opus":
			mediaMIME = "audio/ogg"
		case ".flac":
			mediaMIME = "audio/flac"
		case ".wav":
			mediaMIME = "audio/wav"
		}
		if mediaMIME != "" {
			if encrypted {
				f.mimeType = mediaMIME
			} else {
				f.mercuryKind = kindFile
			}
		} else if typ, _, err := mime.ParseMediaType(mime.TypeByExtension(strings.ToLower(filepath.Ext(name)))); err == nil {
			f.mimeType = typ
		}
		return f, nil
	}
	typ := transfer.NativeMIME(kind, name)
	if typ == "" {
		return nil, ErrMediaInput
	}
	var reader io.ReaderAt = bytes.NewReader(data)
	size := int64(len(data))
	if f.stream != nil {
		reader, size = f.stream, f.stream.Size()
	}
	info, err := transfer.InspectMedia(ctx, reader, size, typ)
	if errors.Is(err, transfer.ErrInvalidMedia) {
		return nil, ErrMediaInput
	}
	if err != nil {
		return nil, err
	}
	return nativeMediaFile(f, typ, info)
}

func nativeMediaFile(f *mediaFile, typ string, info transfer.MediaDetails) (*mediaFile, error) {
	if info.Width > 32768 || info.Height > 32768 {
		return nil, ErrMediaInput
	}
	f.kind, f.mimeType = kindForMime(typ), typ
	f.width, f.height = int(info.Width), int(info.Height)
	f.videoSeconds = info.Seconds
	f.mercuryKind = f.kind
	return f, nil
}
