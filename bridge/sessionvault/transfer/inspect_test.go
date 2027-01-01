package transfer

import (
	"bytes"
	"context"
	"encoding/binary"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"testing"
)

func TestInspectNativeImages(t *testing.T) {
	picture := image.NewRGBA(image.Rect(0, 0, 17, 9))
	var jpg, pngData bytes.Buffer
	if err := jpeg.Encode(&jpg, picture, nil); err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(&pngData, picture); err != nil {
		t.Fatal(err)
	}
	for _, spec := range []struct {
		name, mime string
		body       []byte
	}{
		{"filename.JPG", "image/jpeg", jpg.Bytes()},
		{"image.jpeg", "image/jpeg", jpg.Bytes()},
		{"photo.PnG", "image/png", pngData.Bytes()},
	} {
		if NativeMIME("image", spec.name) != spec.mime || NativeMIME("video", spec.name) != "" ||
			NativeMIME("document", spec.name) != "" {
			t.Fatal("wrong presentation")
		}
		src := bytes.NewReader(spec.body)
		_, _ = src.Seek(5, io.SeekStart)
		details, err := InspectMedia(t.Context(), src, src.Size(), spec.mime)
		pos, _ := src.Seek(0, io.SeekCurrent)
		if err != nil || details != (MediaDetails{Width: 17, Height: 9}) || pos != 5 {
			t.Fatal("image metadata or position", details, pos, err)
		}
		for _, other := range []string{"image/jpeg", "image/png", "video/mp4", "image/gif"} {
			if other == spec.mime {
				continue
			}
			if _, err := InspectMedia(t.Context(), src, src.Size(), other); err != ErrInvalidMedia {
				t.Fatal("accepted wrong type", other)
			}
		}
		if _, err := InspectMedia(t.Context(), src, 8, spec.mime); err != ErrInvalidMedia {
			t.Fatal("accepted signature alone")
		}
	}
	if NativeMIME("video", "clip.MP4") != "video/mp4" || NativeMIME("image", "clip.mp4") != "" ||
		NativeMIME("video", "clip.mp4.exe") != "" || NativeMIME("video", "dir/movie.mp4") != "" {
		t.Fatal("video extensions")
	}
}

func mp4Box(tag string, parts ...[]byte) []byte {
	out := append(make([]byte, 4), tag...)
	for _, part := range parts {
		out = append(out, part...)
	}
	binary.BigEndian.PutUint32(out, uint32(len(out)))
	return out
}

func TestInspectMP4Tracks(t *testing.T) {
	ftyp := mp4Box("ftyp", []byte("isom0000mp42"))
	mdat := mp4Box("mdat", []byte{1, 2})
	mdhd := make([]byte, 20)
	binary.BigEndian.PutUint32(mdhd[12:], 1000)
	binary.BigEndian.PutUint32(mdhd[16:], 5001)
	audio := mp4Box("trak", mp4Box("mdia", mp4Box("hdlr", make([]byte, 8), []byte("soun"))))
	header := make([]byte, 84)
	binary.BigEndian.PutUint32(header[76:], 1920<<16)
	binary.BigEndian.PutUint32(header[80:], 1080<<16)
	video := func() []byte {
		return mp4Box("trak", mp4Box("tkhd", header), mp4Box("mdia", mp4Box("mdhd", mdhd),
			mp4Box("hdlr", make([]byte, 8), []byte("vide"))))
	}
	moov := mp4Box("moov", audio, video())
	check := func(parts ...[]byte) (MediaDetails, error) {
		r := bytes.NewReader(bytes.Join(parts, nil))
		return InspectMedia(t.Context(), r, r.Size(), "video/mp4")
	}
	got, err := check(ftyp, mdat, moov)
	if err != nil || got != (MediaDetails{1920, 1080, 6}) {
		t.Fatal("expected video track following audio", got, err)
	}
	header = append(make([]byte, 12), header...)
	header[0] = 1
	binary.BigEndian.PutUint32(header[56:], 1<<16)
	binary.BigEndian.PutUint32(header[64:], 0xffff0000)
	mvhd := make([]byte, 32)
	mvhd[0] = 1
	binary.BigEndian.PutUint32(mvhd[20:], 48000)
	binary.BigEndian.PutUint64(mvhd[24:], 48000*7)
	got, err = check(ftyp, mp4Box("moov", mp4Box("mvhd", mvhd), video()), mdat)
	if err != nil || got != (MediaDetails{1080, 1920, 7}) {
		t.Fatal("rotated dimensions or v1 duration", got, err)
	}
	for _, invalid := range [][][]byte{
		{ftyp, mdat}, {ftyp, moov}, {ftyp, mp4Box("mdat"), moov},
		{ftyp, mdat, mp4Box("moov", audio)}, {ftyp, mdat, mp4Box("hdlr", make([]byte, 8), []byte("vide"))},
		{mp4Box("ftyp", []byte("qt  0000")), moov, mdat}, {moov, mdat, ftyp},
		{ftyp, {0, 0, 0, 1, 'm', 'o', 'o', 'v'}, moov, mdat}, {ftyp, mdat, moov[:len(moov)-1]},
		{ftyp, bytes.Repeat(mp4Box("free"), 16384), moov, mdat},
	} {
		if _, err := check(invalid...); err != ErrInvalidMedia {
			t.Fatal("malformed or non-video file accepted")
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := InspectMedia(ctx, bytes.NewReader(ftyp), int64(len(ftyp)), "video/mp4"); err != context.Canceled {
		t.Fatal("lost cancellation")
	}
}

type sparseVideo struct {
	prefix, suffix []byte
	offset         int64
}

func (s sparseVideo) ReadAt(buf []byte, off int64) (int, error) {
	if off < int64(len(s.prefix)) {
		return bytes.NewReader(s.prefix).ReadAt(buf, off)
	}
	// Any attempt to scan the media data instead of jumping to moov fails.
	return bytes.NewReader(s.suffix).ReadAt(buf, off-s.offset)
}

func TestInspectMP4SkipsLargePayload(t *testing.T) {
	ftyp := mp4Box("ftyp", []byte("isom0000"))
	large := mp4Box("mdat", make([]byte, 8))
	binary.BigEndian.PutUint32(large, 1)
	binary.BigEndian.PutUint64(large[8:], 5<<30)
	moov := mp4Box("moov", mp4Box("trak", mp4Box("mdia", mp4Box("hdlr", make([]byte, 8), []byte("vide")))))
	file := sparseVideo{append(ftyp, large...), moov, int64(len(ftyp)) + (5 << 30)}
	if _, err := InspectMedia(t.Context(), file, file.offset+int64(len(moov)), "video/mp4"); err != nil {
		t.Fatal(err)
	}
}
