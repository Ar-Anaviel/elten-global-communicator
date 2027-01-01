package messagetext

import (
	"strings"
	"testing"
)

func TestMessageTextUnits(t *testing.T) {
	for _, limit := range []int{WhatsApp, Messenger} {
		for _, text := range []string{
			strings.Repeat("x", limit),
			strings.Repeat("界", limit),
			strings.Repeat("🥨", limit/2),
			strings.Repeat("o\u0301", limit/2),
		} {
			if !Fits(text, limit) || Fits(text+"a", limit) {
				t.Fatal("wrong boundary", limit, len(text))
			}
		}
		if Fits("\xff", limit) || Fits("a\x00b", limit) || !Fits("", limit) {
			t.Fatal("invalid text handling")
		}
		for _, op := range []string{"send", "edit", "start_chat", "forward"} {
			if FrameLimit(op, limit) != (64<<10)+limit*6 {
				t.Fatal("wrong frame bound", op)
			}
		}
		if FrameLimit("hello", limit) != 64<<10 {
			t.Fatal("unexpected increase for a non-message")
		}
	}
}

func TestCaptionBounds(t *testing.T) {
	for _, limit := range []int{WhatsAppCaption, Messenger} {
		for _, text := range []string{"", "  zażółć\n😄  ", strings.Repeat("界", limit), strings.Repeat("😄", limit/2)} {
			if !ValidCaption(text, limit) {
				t.Fatal("valid caption rejected")
			}
		}
		for _, bad := range []string{"\x00", "\xff", "\n\t ", strings.Repeat("x", limit+1), strings.Repeat("😄", limit/2) + "x"} {
			if ValidCaption(bad, limit) {
				t.Fatal("invalid caption accepted")
			}
		}
		for _, op := range []string{"document", "album"} {
			if AttachmentFrameLimit(op, false, limit) != 64<<10 || AttachmentFrameLimit(op, true, limit) != (64<<10)+6*limit {
				t.Fatal("caption frame budget")
			}
		}
		if AttachmentFrameLimit("hello", true, limit) != 64<<10 || AttachmentFrameLimit("send_voice", true, limit) != 64<<10 {
			t.Fatal("changed unrelated frames")
		}
	}
}
