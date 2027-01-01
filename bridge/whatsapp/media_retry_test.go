package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waMmsRetry"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"go.mau.fi/whatsmeow/util/gcmutil"
	"go.mau.fi/whatsmeow/util/hkdfutil"
	"google.golang.org/protobuf/proto"
)

func retryEvent(t *testing.T, info *types.MessageInfo, key []byte, notice *waMmsRetry.MediaRetryNotification) *events.MediaRetry {
	t.Helper()
	event := &events.MediaRetry{ChatID: info.Chat, MessageID: info.ID, FromMe: info.IsFromMe}
	if info.IsGroup {
		event.SenderID = info.Sender
	}
	body, err := proto.Marshal(notice)
	if err != nil {
		t.Fatal(err)
	}
	event.IV = make([]byte, 12)
	rand.Read(event.IV)
	cipherKey := hkdfutil.SHA256(key, nil, []byte("WhatsApp Media Retry Notification"), 32)
	event.Ciphertext, err = gcmutil.Encrypt(cipherKey, event.IV, body, []byte(info.ID))
	if err != nil {
		t.Fatal(err)
	}
	return event
}

func mediaStatus(status int) error {
	return whatsmeow.DownloadHTTPError{Response: &http.Response{StatusCode: status}}
}

func TestVideoPhoneRecoveryWithSeparateDeadlines(t *testing.T) {
	for _, mode := range []string{"video", "animation", "cancel"} {
		t.Run(mode, func(t *testing.T) {
			temp := t.TempDir()
			for _, k := range []string{"TEMP", "TMP", "TMPDIR"} {
				t.Setenv(k, temp)
			}
			dir := filepath.Join(os.TempDir(), "egk-transfer-"+transferFixture)
			if err := os.Mkdir(dir, 0700); err != nil {
				t.Fatal(err)
			}
			s, thread, req, original, get := restoredMedia(t, false)
			req.Transfer = transferFixture
			v := original.Message.ImageMessage
			original.Message = &waE2E.Message{VideoMessage: &waE2E.VideoMessage{
				Mimetype: new("video/mp4"), GifPlayback: new(mode == "animation"), FileLength: v.FileLength,
				DirectPath: new("/v/expired?private=original"), MediaKey: v.MediaKey, FileSHA256: v.FileSHA256, FileEncSHA256: v.FileEncSHA256}}
			thread.discard(thread.byID[req.ID])
			entry := decode(original)
			entry.cachedMedia, entry.download = true, nil
			thread.insert(entry, false)
			if !entry.Media.isVideo() {
				t.Fatal("not a native video")
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			s.sendPeer = func(c context.Context, _ *waE2E.Message) (whatsmeow.SendResponse, error) {
				deadline, ok := c.Deadline()
				if !ok || time.Until(deadline) <= mediaPhoneTimeout || time.Until(deadline) > videoCopyTimeout {
					t.Fatal("wrong copy window")
				}
				s.event(original)
				return whatsmeow.SendResponse{ID: "request"}, nil
			}
			s.retryFile = func(c context.Context, info *types.MessageInfo, key []byte) error {
				deadline, ok := c.Deadline()
				if !ok || time.Until(deadline) < time.Minute || time.Until(deadline) > videoRetryTimeout {
					t.Fatal("wrong upload window")
				}
				if mode == "cancel" {
					cancel()
					return c.Err()
				}
				s.event(retryEvent(t, info, key, &waMmsRetry.MediaRetryNotification{
					StanzaID: &info.ID, Result: waMmsRetry.MediaRetryNotification_SUCCESS.Enum(), DirectPath: new(samplePath)}))
				return nil
			}
			fetch := func(c context.Context, file whatsmeow.DownloadableMessage, dst whatsmeow.File) error {
				if file.GetDirectPath() != samplePath {
					return mediaStatus(http.StatusGone)
				}
				data, err := get(c, file)
				if err != nil {
					return err
				}
				_, err = dst.Write(data)
				return err
			}
			got := s.downloadWithRecovery(ctx, thread, req, nil, fetch)
			data, err := os.ReadFile(filepath.Join(dir, "payload"))
			if got["media_trace"].(mediaTrace).Recovery != "copy_retry" || s.mediaRetry != nil || s.mediaReplies != nil {
				t.Fatal("incorrect recovery", got)
			}
			if mode == "cancel" {
				if got["error"] != "media_phone" || !os.IsNotExist(err) {
					t.Fatal("cancelled file left behind", got)
				}
			} else if err != nil || got["transfer"] != transferFixture || !bytes.Equal(data, []byte(voiceSample())) {
				t.Fatal("missing verified video", got, err)
			}
		})
	}
}

func TestMediaRetryAfterCDNExpiry(t *testing.T) {
	for _, mode := range []string{"voice", "group", "metadata", "live", "alias"} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, original, get := restoredMedia(t, mode == "voice" || mode == "metadata")
			if mode == "group" {
				thread = s.book.ensure(types.NewJID("111-222", types.GroupServer), 100)
				req.Chat = thread.ID
			}
			if mode != "metadata" {
				thread.insert(decode(original), mode == "live")
			}
			entry := thread.byID[req.ID]
			if mode == "live" {
				thread.discard(entry)
				entry = decode(original)
				thread.insert(entry, true)
			}
			const expired = "/v/unavailable?private=expired"
			beforeUnread := thread.Unread
			wantRecovery, wantOrigin := "retry", "stored"
			switch mode {
			case "metadata":
				wantRecovery, wantOrigin = "copy_retry", "metadata"
				original.Message.AudioMessage.DirectPath = new(expired)
			case "group", "live":
				wantOrigin = "live"
			}
			if entry.download != nil {
				thread.size += len(expired) - len(entry.download.path)
				entry.download.path = expired
			}
			status := http.StatusNotFound
			if mode == "voice" || mode == "group" {
				status = http.StatusGone
			}
			copies, retries, downloads := 0, 0, 0
			s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
				copies++
				s.event(original)
				return whatsmeow.SendResponse{ID: "request"}, nil
			}
			s.retryFile = func(ctx context.Context, info *types.MessageInfo, key []byte) error {
				retries++
				deadline, ok := ctx.Deadline()
				if !ok || time.Until(deadline) > mediaPhoneTimeout || info.ID != entry.ID || info.Chat != thread.chat ||
					info.IsGroup != (mode == "group") || info.Sender != entry.author || info.IsFromMe != entry.Mine {
					t.Fatal("wrong media request metadata")
				}
				event := retryEvent(t, info, key, &waMmsRetry.MediaRetryNotification{
					StanzaID: &info.ID, Result: waMmsRetry.MediaRetryNotification_SUCCESS.Enum(), DirectPath: new(samplePath),
				})
				for _, field := range []string{"id", "chat", "sender", "direction"} {
					other := *event
					other.Ciphertext = nil
					switch field {
					case "id":
						other.MessageID = "elsewhere"
					case "chat":
						other.ChatID = types.NewJID("321", info.Chat.Server)
					case "sender":
						other.SenderID = types.NewJID("911", types.DefaultUserServer)
					case "direction":
						other.FromMe = !other.FromMe
					}
					s.event(&other)
				}
				if mode == "alias" {
					event.ChatID = types.NewJID("912", types.HiddenUserServer)
					s.book.link(thread.chat, event.ChatID)
				}
				s.event(event)
				return nil
			}
			response := s.downloadAttachment(t.Context(), thread, req, func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
				downloads++
				if file.GetDirectPath() == expired {
					return nil, mediaStatus(status)
				}
				return get(ctx, file)
			})
			trace := response["media_trace"].(mediaTrace)
			if response["ok"] != true || retries != 1 || downloads != 2 || copies > 1 || (copies == 1) != (mode == "metadata") ||
				trace.HTTP != status || trace.Origin != wantOrigin || trace.Recovery != wantRecovery || trace.ErrorType != "" ||
				entry.download.path != samplePath || thread.size != entry.contentSize() || s.mediaRetry != nil || thread.Unread != beforeUnread {
				t.Fatal("unexpected media recovery", response["error"], copies, retries, downloads, trace)
			}
			if again := s.downloadAttachment(t.Context(), thread, req, get); again["ok"] != true || retries != 1 {
				t.Fatal("did not keep verified path")
			}
		})
	}
}

func TestMediaRetryRejectsInvalidOrStaleReplies(t *testing.T) {
	for mode, want := range map[string]string{
		"request": "media_request", "timeout": "media_phone", "cancel": "media_phone", "not_found": "media_missing",
		"error": "media_missing", "unknown": "media_response", "tag": "media_mismatch", "id": "media_mismatch",
		"invalid_iv": "media_mismatch", "path": "media_mismatch", "wrong_hash": "media_response", "still_gone": "media_missing",
		"revoked": "unavailable", "blocked": "unavailable", "account": "unavailable", "during_download": "unavailable",
	} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, original, get := restoredMedia(t, false)
			thread.insert(decode(original), false)
			entry := thread.byID[req.ID]
			first := entry.download
			const expired = "/v/expired?private=original"
			first.path = expired
			ctx, cancel := context.WithCancel(t.Context())
			if mode == "timeout" {
				cancel()
				ctx, cancel = context.WithTimeout(t.Context(), 80*time.Millisecond)
			}
			defer cancel()
			s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
				t.Fatal("requested a message copy for a missing file")
				return whatsmeow.SendResponse{}, nil
			}
			retries, downloads := 0, 0
			s.retryFile = func(ctx context.Context, info *types.MessageInfo, key []byte) error {
				retries++
				notice := &waMmsRetry.MediaRetryNotification{Result: waMmsRetry.MediaRetryNotification_SUCCESS.Enum(), DirectPath: new(samplePath)}
				switch mode {
				case "request":
					return errors.New("private reason")
				case "timeout":
					return nil
				case "cancel":
					cancel()
					return nil
				case "not_found":
					notice.Result = waMmsRetry.MediaRetryNotification_NOT_FOUND.Enum()
				case "path":
					notice.DirectPath = new("https://example.invalid/?private")
				case "id":
					notice.StanzaID = new("other")
				}
				event := retryEvent(t, info, key, notice)
				switch mode {
				case "error", "unknown":
					event.Ciphertext, event.IV = nil, nil
					event.Error = &events.MediaRetryError{Code: 2}
					if mode == "unknown" {
						event.Error.Code = 90
					}
				case "invalid_iv":
					event.IV = nil
				case "tag":
					event.Ciphertext[0] ^= 1
				}
				s.event(event)
				switch mode {
				case "revoked":
					thread.discard(entry)
				case "blocked":
					s.book.block(thread.chat)
				case "account":
					s.client.Store.ID = new(types.NewJID("999", types.DefaultUserServer))
				}
				return nil
			}
			result := s.downloadAttachment(ctx, thread, req, func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
				downloads++
				if file == first || mode == "still_gone" {
					return nil, mediaStatus(http.StatusGone)
				}
				if mode == "during_download" {
					thread.discard(entry)
				}
				data, err := get(ctx, file)
				if mode == "wrong_hash" {
					data[0] ^= 1
				}
				return data, err
			})
			trace := result["media_trace"].(mediaTrace)
			raw, _ := json.Marshal(trace)
			if result["error"] != want || retries != 1 || downloads > 2 || entry.download != first || first.path != expired ||
				s.mediaRetry != nil || trace.HTTP != http.StatusGone || trace.ErrorType == "" || trace.Source == "" ||
				strings.ContainsAny(trace.Source, "\\/") || bytes.Contains(raw, []byte("private")) || bytes.Contains(raw, []byte(req.Chat)) {
				t.Fatal("unexpected failed recovery", result["error"], retries, downloads, trace)
			}
		})
	}
}

func TestVoicePrefetchRestrictedToNewIncomingVoice(t *testing.T) {
	for _, mode := range []string{"ok", "missing", "old", "future", "sent", "archive", "history", "no_file", "large", "restricted", "private", "sharing", "locked", "changed"} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, original, get := restoredMedia(t, true)
			req.Value = new(true)
			thread.discard(thread.byID[req.ID])
			if mode != "sent" {
				original.Info.Sender, original.Info.IsFromMe = thread.chat, false
			}
			original.Info.Timestamp = time.Now()
			entry := decode(original)
			thread.insert(entry, mode != "history")
			switch mode {
			case "old":
				entry.Time -= 1801
			case "future":
				entry.Time += 180
			case "archive":
				entry.cachedMedia = true
			case "no_file":
				entry.download = nil
			case "large":
				entry.Media.Bytes = (1 << 20) + 1
			case "restricted":
				entry.forward.Restricted = true
			case "private":
				thread.privateHistory = true
			case "sharing":
				thread.sharingLimited = true
			case "locked":
				s.book.block(thread.chat)
			}
			s.retryFile = func(context.Context, *types.MessageInfo, []byte) error {
				t.Fatal("background download called phone")
				return nil
			}
			fetches := 0
			result := s.downloadAttachment(t.Context(), thread, req, func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
				fetches++
				if mode == "missing" {
					return nil, mediaStatus(http.StatusNotFound)
				}
				if mode == "changed" {
					thread.privateHistory = true
				}
				return get(ctx, file)
			})
			if result["ok"] != (mode == "ok") || (mode == "ok" && (result["time"] != entry.Time || !entry.Unread)) ||
				(fetches == 1) != (mode == "ok" || mode == "missing" || mode == "changed") ||
				result["media_trace"].(mediaTrace).Recovery != "" {
				t.Fatal("unexpected prefetch", result["error"], fetches)
			}
		})
	}
}
