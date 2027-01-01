package transfer

import (
	"context"
	"encoding/binary"
	"io"
	"math"
)

// Inspect only file metadata. An MP4 can place its movie box after gigabytes
// of media data and can also contain audio-only or unrelated tracks.
type mp4Inspector struct {
	file           *io.SectionReader
	boxes          int
	payload, video bool
	seconds        uint32
	details        MediaDetails
}

func inspectMP4(ctx context.Context, file *io.SectionReader) (MediaDetails, error) {
	p := mp4Inspector{file: file}
	err := p.walk("file", 0, file.Size(), nil)
	if ctx.Err() != nil {
		return MediaDetails{}, ctx.Err()
	}
	if err != nil || !p.payload || !p.video {
		return MediaDetails{}, ErrInvalidMedia
	}
	if p.seconds != 0 {
		p.details.Seconds = p.seconds
	}
	return p.details, nil
}

type mp4Track struct {
	MediaDetails
	video bool
}

func (p *mp4Inspector) walk(parent string, pos, end int64, track *mp4Track) error {
	var header [16]byte
	var data [128]byte
	for pos < end {
		p.boxes++
		if p.boxes > 16384 || end-pos < 8 {
			return ErrInvalidMedia
		}
		if _, err := p.file.ReadAt(header[:8], pos); err != nil {
			return err
		}
		length := int64(binary.BigEndian.Uint32(header[:4]))
		tag := string(header[4:8])
		start := pos + 8
		switch length {
		case 0:
			length = end - pos
		case 1:
			if end-start < 8 {
				return ErrInvalidMedia
			}
			if _, err := p.file.ReadAt(header[8:], start); err != nil {
				return err
			}
			length = int64(binary.BigEndian.Uint64(header[8:]))
			start += 8
		}
		if length < start-pos || length > end-pos {
			return ErrInvalidMedia
		}
		last := pos + length
		if pos == 0 && tag != "ftyp" {
			return ErrInvalidMedia
		}
		// Traverse these three container levels only. Other boxes, in
		// particular mdat and the sample tables, are skipped in one step.
		switch {
		case parent == "file" && tag == "mdat":
			p.payload = p.payload || last > start
		case parent == "file" && tag == "moov", parent == "trak" && tag == "mdia":
			if err := p.walk(tag, start, last, track); err != nil {
				return err
			}
		case parent == "moov" && tag == "trak":
			var candidate mp4Track
			if err := p.walk(tag, start, last, &candidate); err != nil {
				return err
			}
			if candidate.video && !p.video {
				p.video, p.details = true, candidate.MediaDetails
			}
		case pos == 0, parent == "moov" && tag == "mvhd", parent == "trak" && tag == "tkhd",
			parent == "mdia" && (tag == "hdlr" || tag == "mdhd"):
			buf := data[:min(last-start, int64(len(data)))]
			if _, err := p.file.ReadAt(buf, start); err != nil {
				return err
			}
			switch tag {
			case "ftyp":
				if (last-start)%4 != 0 || !mp4Brand(buf) {
					return ErrInvalidMedia
				}
			case "mvhd":
				p.seconds = mp4Seconds(buf)
			case "mdhd":
				track.Seconds = mp4Seconds(buf)
			case "hdlr":
				track.video = len(buf) >= 12 && string(buf[8:12]) == "vide"
			case "tkhd":
				track.Width, track.Height = mp4Dimensions(buf)
			}
		}
		if parent == "file" && p.payload && p.video {
			break
		}
		pos = last
	}
	return nil
}

func mp4Brand(data []byte) bool {
	if len(data) < 8 {
		return false
	}
	for i := 0; i+4 <= len(data); i += 4 {
		if i == 4 { // minor version
			continue
		}
		switch string(data[i : i+4]) {
		case "isom", "iso2", "iso3", "iso4", "iso5", "iso6", "iso7", "iso8", "iso9", "mp41", "mp42",
			"avc1", "hvc1", "av01", "dash", "M4V ", "MSNV", "mp4v":
			return true
		}
	}
	return false
}

func mp4Seconds(data []byte) uint32 {
	if len(data) < 20 {
		return 0
	}
	var scale, duration uint64
	switch data[0] {
	case 0:
		scale = uint64(binary.BigEndian.Uint32(data[12:16]))
		duration = uint64(binary.BigEndian.Uint32(data[16:20]))
		if duration == math.MaxUint32 {
			return 0
		}
	case 1:
		if len(data) < 32 {
			return 0
		}
		scale = uint64(binary.BigEndian.Uint32(data[20:24]))
		duration = binary.BigEndian.Uint64(data[24:32])
	default:
		return 0
	}
	if duration == 0 || scale == 0 || duration > math.MaxInt32*scale {
		return 0
	}
	return uint32((duration + scale - 1) / scale)
}

func mp4Dimensions(data []byte) (uint32, uint32) {
	if len(data) < 84 || data[0] > 1 {
		return 0, 0
	}
	offset := 76 + int(data[0])*12
	if len(data) < offset+8 {
		return 0, 0
	}
	width := binary.BigEndian.Uint32(data[offset:]) >> 16
	height := binary.BigEndian.Uint32(data[offset+4:]) >> 16
	// A quarter turn in the track matrix swaps the displayed dimensions.
	matrix := data[offset-36 : offset]
	if binary.BigEndian.Uint32(matrix[:4]) == 0 && binary.BigEndian.Uint32(matrix[16:20]) == 0 &&
		binary.BigEndian.Uint32(matrix[4:8]) != 0 && binary.BigEndian.Uint32(matrix[12:16]) != 0 {
		width, height = height, width
	}
	return width, height
}
