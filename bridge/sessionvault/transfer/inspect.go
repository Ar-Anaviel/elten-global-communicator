package transfer

import (
	"context"
	"errors"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"math"
	"strings"
)

var ErrInvalidMedia = errors.New("invalid native media")

// Duration metadata must fit in the signed 32-bit seconds used by the client.
const MaxMediaSeconds = math.MaxInt32

// NativeMIME checks the requested presentation, never a document fallback.
// Each bridge still applies its own filename policy.
func NativeMIME(mediaKind, name string) string {
	dot := strings.LastIndexByte(name, '.')
	if dot <= 0 || strings.ContainsAny(name, "/\\\x00") {
		return ""
	}
	switch strings.ToLower(name[dot+1:]) {
	case "jpeg", "jpg":
		if mediaKind == "image" {
			return "image/jpeg"
		}
	case "png":
		if mediaKind == "image" {
			return "image/png"
		}
	case "mp4":
		if mediaKind == "video" {
			return "video/mp4"
		}
	}
	return ""
}

type MediaDetails struct {
	Width, Height, Seconds uint32
}

type mediaReader struct {
	ctx context.Context
	io.ReaderAt
}

func (r mediaReader) ReadAt(buf []byte, off int64) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.ReaderAt.ReadAt(buf, off)
}

// InspectMedia checks the expected type without decoding pixels or reading
// the video payload. ReadAt preserves the caller's upload position.
func InspectMedia(ctx context.Context, source io.ReaderAt, size int64, mime string) (MediaDetails, error) {
	if err := ctx.Err(); err != nil {
		return MediaDetails{}, err
	}
	if source == nil || size <= 0 {
		return MediaDetails{}, ErrInvalidMedia
	}
	input := io.NewSectionReader(mediaReader{ctx, source}, 0, size)
	var config image.Config
	var err error
	switch mime {
	case "image/jpeg":
		config, err = jpeg.DecodeConfig(input)
	case "image/png":
		config, err = png.DecodeConfig(input)
	case "video/mp4":
		return inspectMP4(ctx, input)
	default:
		return MediaDetails{}, ErrInvalidMedia
	}
	if ctx.Err() != nil {
		return MediaDetails{}, ctx.Err()
	}
	if err != nil || config.Width <= 0 || config.Height <= 0 {
		return MediaDetails{}, ErrInvalidMedia
	}
	return MediaDetails{Width: uint32(config.Width), Height: uint32(config.Height)}, nil
}
