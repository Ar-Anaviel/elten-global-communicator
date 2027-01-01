// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"egc.local/messenger/libhermes"
)

func TestMessengerAlbumRequest(t *testing.T) {
	first := `{"name":"a.jpg","media_kind":"image","transfer":"` + strings.Repeat("a", 32) + `"}`
	second := `{"name":"b.png","media_kind":"image","transfer":"` + strings.Repeat("b", 32) + `"}`
	album := func(items ...string) string {
		return `{"op":"album","account":"10","chat":"20","items":[` + strings.Join(items, ",") + `]}`
	}
	good := album(first, second)
	large := make([]string, 101)
	for i := range large {
		large[i] = strings.Replace(first, strings.Repeat("a", 32), fmt.Sprintf("%032x", i+1), 1)
	}
	for _, line := range []string{
		good, album(large...), good + strings.Repeat(" ", (64<<10)-len(good)),
		strings.NewReplacer(".jpg", ".mp4", ".png", ".MP4", "image", "video").Replace(good),
	} {
		req, ok := parse([]byte(line))
		var q inboxCommand
		if !ok || !req.fileTransfer || req.op != "album" || json.Unmarshal(req.raw, &q) != nil ||
			len(q.Items) < 2 || q.Account != "10" || q.Chat != "20" || q.Data != nil || q.Transfer != "" {
			t.Fatal("invalid album routing")
		}
	}
	for i, line := range []string{
		album(), album(first), album(first, first),
		album(first, strings.Replace(second, "image", "document", 1)),
		album(first, strings.NewReplacer(".png", ".mp4", "image", "video").Replace(second)),
		strings.Replace(good, `"items":`, `"items":null,"items":`, 1),
		strings.Replace(good, `"name":`, `"name":"x.jpg","name":`, 1),
		strings.Replace(good, `"transfer":`, `"Transfer":`, 1),
		strings.Replace(good, `"transfer":`, `"data":"YQ==","transfer":`, 1),
		strings.Replace(good, `"transfer":`, `"path":"a.jpg","transfer":`, 1),
		strings.Replace(good, `"items":`, `"transfer":"`+strings.Repeat("c", 32)+`","items":`, 1),
		strings.Replace(good, `"items":`, `"media_kind":"image","items":`, 1),
		strings.Replace(good, `"album"`, `"document"`, 1),
		strings.Replace(good, `"account":"10",`, "", 1),
		strings.Replace(good, `"chat":"20",`, "", 1),
		good + strings.Repeat(" ", (64<<10)-len(good)+1),
	} {
		if _, ok := parse([]byte(line)); ok {
			t.Fatal("accepted invalid album", i)
		}
	}
}

func TestMessengerAlbumFailure(t *testing.T) {
	for _, tc := range []struct {
		err      error
		count    int
		expected string
	}{
		{libhermes.ErrMediaInput, 0, "format"}, {libhermes.ErrAlbumStorage, 0, "media_storage"},
		{libhermes.ErrMediaKind, 0, "media_kind_unsupported"}, {libhermes.ErrMedia, 0, "media_response"},
		{libhermes.ErrAccount, 0, "unavailable"}, {context.Canceled, 0, "unavailable"},
		{context.DeadlineExceeded, 0, "timeout"}, {libhermes.ErrAlbumUncertain, 0, "uncertain"},
		{libhermes.ErrAlbumUncertain, 2, "uncertain"}, {libhermes.ErrAccount, 1, "uncertain"},
	} {
		got := albumFailure(tc.err, tc.count)
		if got["ok"] != false || got["error"] != tc.expected {
			t.Fatal(tc.expected, got)
		}
		if count, ok := got["confirmed_count"]; ok != (tc.expected == "uncertain") || ok && count != tc.count {
			t.Fatal("wrong confirmation count", got)
		}
	}
}
