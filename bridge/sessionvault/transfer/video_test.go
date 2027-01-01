package transfer

import "testing"

func TestVideoTypes(t *testing.T) {
	for typ, want := range map[string]string{
		"Video/QuickTime; codecs=avc1": ".mov", "video/3gpp": ".3gp", "video/3gpp2": ".3g2",
		"video/mp4": ".mp4", "video/webm": ".webm", "video/x-matroska": ".mkv",
		"video/x-custom": ".video", "video/exe": ".video", "video/*": "", "video/": "",
		"video/../mov": "", "application/mp4": "", "audio/mp4": "", "video/mp4; bad": "",
	} {
		if got := VideoExtension(typ); got != want || (got != "" && !IsVideoExtension(got)) {
			t.Errorf("%q mapped to %q, want %q", typ, got, want)
		}
	}
	if !IsVideoExtension(".MOV") || IsVideoExtension(".exe") || IsVideoExtension("mp4") {
		t.Fatal("invalid extension handling")
	}
}
