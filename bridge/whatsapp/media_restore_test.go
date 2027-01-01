package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"net/http"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func restoredMedia(t *testing.T, voice bool) (*session, *conversation, request, *events.Message, fetchMedia) {
	t.Helper()
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	s.markRead = func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		t.Fatal("sent a read receipt")
		return nil
	}
	peer := types.NewJID("1234", types.DefaultUserServer)
	event := sampleEvent(peer, "asset", 100)
	data := []byte(voiceSample())
	hash := sha256.Sum256(data)
	key := bytes.Repeat([]byte{7}, 32)
	enc := bytes.Repeat([]byte{3}, 32)
	req := request{Op: "download", Chat: peer.String(), ID: event.Info.ID}
	if voice {
		req.Op = "voice"
		event.Info.IsFromMe, event.Info.Sender = true, self
		event.Message = &waE2E.Message{AudioMessage: &waE2E.AudioMessage{
			Mimetype: new("audio/ogg; codecs=opus"), Seconds: new(uint32(4)), PTT: new(true),
			FileLength: new(uint64(len(data))), DirectPath: new(samplePath), MediaKey: key, FileSHA256: hash[:], FileEncSHA256: enc}}
	} else {
		event.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{
			Mimetype: new("image/jpeg"), FileLength: new(uint64(len(data))), DirectPath: new(samplePath),
			MediaKey: key, FileSHA256: hash[:], FileEncSHA256: enc}}
	}
	s.incoming(event)
	if voice {
		s.book.lookup(peer).byID[req.ID].deliveryReceipt(peer.String(), "Reader", 102)
		s.book.lookup(peer).byID[req.ID].readReceipt(peer.String(), "Reader", 110)
	}
	// Old releases only stored the display metadata.
	s.book.lookup(peer).byID[req.ID].download = nil
	s.book, _ = historyCycle(t, &s.book)
	thread := s.book.lookup(peer)
	if thread.byID[req.ID].download != nil {
		t.Fatal("persisted media credentials")
	}
	event.UnavailableRequestID = "request"
	get := func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
		if !bytes.Equal(file.GetMediaKey(), key) || file.GetDirectPath() != samplePath {
			t.Fatal("wrong media credentials")
		}
		ctx.Value(voiceContext{}).(*voicePolicy).started.Store(true)
		return bytes.Clone(data), nil
	}
	return s, thread, req, event, get
}

func TestRestoredMediaOnDemand(t *testing.T) {
	for _, voice := range []bool{false, true} {
		s, thread, req, event, get := restoredMedia(t, voice)
		asked := 0
		s.sendPeer = func(ctx context.Context, message *waE2E.Message) (whatsmeow.SendResponse, error) {
			asked++
			key := message.GetProtocolMessage().GetPeerDataOperationRequestMessage().GetPlaceholderMessageResendRequest()[0].GetMessageKey()
			if key.GetID() != req.ID || key.GetRemoteJID() != req.Chat || key.GetFromMe() != voice {
				t.Fatal("wrong message requested")
			}
			late := *event
			late.UnavailableRequestID, late.Info.ID = "earlier", "other"
			s.event(&late)
			s.event(event)
			return whatsmeow.SendResponse{ID: "request"}, nil
		}
		before, _ := s.book.historyBytes()
		view := s.execute(t.Context(), request{Op: "history", Chat: req.Chat})["items"].([]message)[0]
		if !view.Downloadable || view.Voice != voice || voice && view.Duration != 4 || asked != 0 {
			t.Fatal("history view")
		}
		for range 2 {
			if result := s.downloadAttachment(t.Context(), thread, req, get); result["ok"] != true || asked != 1 {
				t.Fatal("transfer", result["error"], asked)
			}
		}
		after, _ := s.book.historyBytes()
		raw, _ := json.Marshal(thread.history(nil))
		reopened, err := parseHistory(after)
		if err != nil || bytes.Equal(before, after) || bytes.Contains(raw, []byte(samplePath)) ||
			reopened.lookup(thread.chat).byID[req.ID].download == nil ||
			thread.size != thread.byID[req.ID].contentSize() || len(thread.messages) != 1 {
			t.Fatal("lost recovered download or exposed file metadata")
		}
	}
}

func TestNewHistorySupportsPlaybackWithoutPhone(t *testing.T) {
	for _, mode := range []string{"received", "sent", "photo"} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, event, get := restoredMedia(t, mode != "photo")
			if mode == "received" {
				event.Info.IsFromMe, event.Info.Sender = false, thread.chat
			}
			thread.discard(thread.byID[req.ID])
			thread.insert(decode(event), true)
			s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
				t.Fatal("requested the phone despite a valid download")
				return whatsmeow.SendResponse{}, nil
			}
			for range 2 {
				s.book, _ = historyCycle(t, &s.book)
				thread = s.book.lookup(thread.chat)
				e := thread.byID[req.ID]
				if e == nil || e.download == nil || e.Mine != (mode == "sent") {
					t.Fatal("lost file metadata after restart")
				}
				if result := s.downloadAttachment(t.Context(), thread, req, get); result["ok"] != true {
					t.Fatal("download", result["error"])
				}
				view, _ := json.Marshal(thread.history(nil))
				if bytes.Contains(view, []byte(samplePath)) || bytes.Contains(view, []byte("Digest")) ||
					bytes.Contains(view, []byte("BwcHBwcHBwcHBw")) {
					t.Fatal("private file fields exposed to the UI")
				}
			}
		})
	}
}

func TestExpiredDownloadRefreshIsBoundedAndChecksContent(t *testing.T) {
	for _, mode := range []string{"success", "wrong_hash", "missing_again", "request_failed", "network", "revoked"} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, event, get := restoredMedia(t, true)
			thread.insert(decode(event), false)
			old := thread.byID[req.ID].download
			old.path = "/v/expired?x=2"
			asked, fetched := 0, 0
			s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
				asked++
				if mode == "request_failed" {
					return whatsmeow.SendResponse{}, errors.New("private reason")
				}
				if mode == "wrong_hash" {
					event.Message.AudioMessage.FileSHA256[0] ^= 1
				}
				if mode == "revoked" {
					thread.discard(thread.byID[req.ID])
				}
				s.event(event)
				return whatsmeow.SendResponse{ID: "request"}, nil
			}
			fetch := func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
				fetched++
				if mode == "network" {
					return nil, context.DeadlineExceeded
				}
				if file == old || mode == "missing_again" {
					return nil, whatsmeow.DownloadHTTPError{Response: &http.Response{StatusCode: http.StatusForbidden}}
				}
				return get(ctx, file)
			}
			result := s.downloadAttachment(t.Context(), thread, req, fetch)
			want := map[string]string{"wrong_hash": "media_mismatch", "missing_again": "media_missing",
				"request_failed": "media_request", "network": "timeout", "revoked": "unavailable"}
			if mode == "success" && result["ok"] != true || mode != "success" && result["error"] != want[mode] ||
				asked > 1 || mode == "network" && asked != 0 || fetched > 2 || mode == "wrong_hash" && fetched != 1 {
				t.Fatal("unexpected retry or status", result["error"], asked, fetched)
			}
		})
	}
}

func TestHistoryMediaRestrictionsAndRevalidation(t *testing.T) {
	for _, mode := range []string{"private", "sharing", "restricted", "edited", "bad_path", "bad_key", "mime", "deleted"} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, event, _ := restoredMedia(t, false)
			thread.insert(decode(event), false)
			e := thread.byID[req.ID]
			switch mode {
			case "private":
				thread.privateHistory = true
			case "sharing":
				thread.sharingLimited = true
			case "restricted":
				e.forward.Restricted = true
			case "edited":
				e.Edited = true
			case "bad_path":
				e.download.path = "https://example.invalid/x"
			case "bad_key":
				e.download.key = make([]byte, 12)
			case "mime":
				e.download.mime = "text/html"
			case "deleted":
				thread.discard(e)
			}
			restored, raw := historyCycle(t, &s.book)
			if mode == "deleted" || mode == "sharing" || mode == "restricted" || mode == "private" || mode == "edited" {
				if bytes.Contains(raw, []byte(samplePath)) || bytes.Contains(raw, []byte("BwcHBwcHBwcHBw")) {
					t.Fatal("persisted restricted file details")
				}
			}
			if item := restored.lookup(thread.chat).byID[req.ID]; item != nil && item.download != nil {
				t.Fatal("unsafe download restored")
			}
		})
	}
}

func TestRestoredMediaRejectsMismatchedOrProtectedCopies(t *testing.T) {
	for _, reason := range []string{"sender", "chat", "id", "timestamp", "size", "type", "view-once", "deleted", "locked", "timeout"} {
		t.Run(reason, func(t *testing.T) {
			s, thread, req, event, _ := restoredMedia(t, false)
			entry := thread.byID[req.ID]
			s.sendPeer = func(ctx context.Context, _ *waE2E.Message) (whatsmeow.SendResponse, error) {
				switch reason {
				case "sender":
					event.Info.Sender = types.NewJID("333", types.DefaultUserServer)
				case "chat":
					event.Info.Chat = types.NewJID("333", types.DefaultUserServer)
				case "id":
					event.Info.ID = "other"
				case "timestamp":
					event.Info.Timestamp = time.Unix(99, 0)
				case "size":
					event.Message.ImageMessage.FileLength = new(uint64(48))
				case "type":
					event.Message.ImageMessage.Mimetype = new("application/octet-stream")
				case "view-once":
					event.Message.ImageMessage.ViewOnce = new(true)
				case "deleted":
					thread.discard(entry)
				case "locked":
					s.book.block(thread.chat)
				case "timeout":
					return whatsmeow.SendResponse{ID: "request"}, nil
				}
				s.event(event)
				return whatsmeow.SendResponse{ID: "request"}, nil
			}
			ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
			defer cancel()
			result := s.downloadAttachment(ctx, thread, req, nil)
			if entry.download != nil || s.mediaReplies != nil || result["ok"] != false ||
				(reason == "timeout" && result["error"] != "media_phone") {
				t.Fatal("accepted invalid response")
			}
			// A delayed phone reply must not resurrect a message or a chat.
			thread.discard(entry)
			s.event(event)
			if len(thread.messages) != 0 || reason == "locked" && s.book.lookup(thread.chat) != nil {
				t.Fatal("late reply inserted")
			}
		})
	}
}

func TestRestoredMediaSyncDuplicateAndLimits(t *testing.T) {
	s, thread, req, event, get := restoredMedia(t, false)
	entry := thread.byID[req.ID]
	s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
		t.Fatal("unexpected phone request")
		return whatsmeow.SendResponse{}, nil
	}
	original := entry.Media
	for _, invalid := range []*mediaInfo{{Kind: "photo", Bytes: maxInlineBytes + 1}, {Kind: "voice", Bytes: maxInlineBytes + 1}, {Kind: "document", Bytes: 5, Name: "bad.exe"}, {Kind: "other", Bytes: 5}} {
		entry.Media = invalid
		if s.downloadAttachment(t.Context(), thread, req, nil)["error"] != "unavailable" {
			t.Fatal("offered unsupported media")
		}
	}
	entry.Media = original
	thread.acknowledge(entry)
	thread.insert(decode(event), false)
	if s.downloadAttachment(t.Context(), thread, req, get)["ok"] != true || entry.Unread || thread.Unread != 0 {
		t.Fatal("failed to restore metadata from synchronisation")
	}
}
