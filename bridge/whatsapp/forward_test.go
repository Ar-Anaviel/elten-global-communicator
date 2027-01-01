package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"math"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"
)

func TestForwardInput(t *testing.T) {
	srv := &server{}
	for _, line := range []string{
		`{"op":"forward","chat":"a","target":"b","id":"c","text":"Hello"}`,
		`{"op":"forward","chat":"a","target":"b","id":"c","text":"","forward_token":"0123456789abcdef0123456789abcdef"}`,
	} {
		r, ok := parseRequest([]byte(line))
		if !ok || srv.execute(r)["error"] != "offline" {
			t.Fatal("valid forward refused")
		}
	}
	for _, line := range []string{
		`{"op":"forward","chat":"a","target":"a","id":"c","text":"same"}`,
		`{"op":"forward","chat":"a","target":"b","id":"c","text":" "}`,
		`{"op":"forward","chat":"a","target":"b","id":"c","forward_token":"abc"}`,
		`{"op":"forward","chat":"a","target":"b","id":"c","text":"abc","reply_to":"x"}`,
		`{"op":"forward","chat":"a","target":"b","id":"c","text":"abc\u2066"}`,
		`{"op":"forward","chat":"a","target":"b","id":"c","text":"` + strings.Repeat("ą", 65_537) + `"}`,
		`{"op":"send","chat":"a","target":"b","text":"abc"}`,
	} {
		r, ok := parseRequest([]byte(line))
		if !ok || srv.execute(r)["error"] != "format" {
			t.Fatal("invalid forward accepted")
		}
	}
}

func TestForwardText(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	from := types.NewJID("3456", types.GroupServer)
	event := sampleEvent(from, "source", 75)
	event.Info.Sender = types.NewJID("111", types.DefaultUserServer)
	event.Message = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
		Text: new("Dzień dobry!"), MatchedText: new("private preview"),
		ContextInfo: &waE2E.ContextInfo{
			StanzaID: new("reply"), Participant: new("hidden"), QuotedMessage: &waE2E.Message{Conversation: new("original")},
			MentionedJID: []string{"hidden"}, ForwardingScore: new(uint32(2)), IsForwarded: new(true),
		},
	}}
	s.incoming(event)
	source := s.book.lookup(from)
	source.ReadOnly = true
	dest := s.book.ensure(types.NewJID("5678", types.DefaultUserServer), 10)
	e := source.byID["source"]
	req := request{Op: "forward", Chat: source.ID, ID: e.ID, Target: dest.ID, Text: e.Text}
	info := s.execute(t.Context(), request{Op: "info", Chat: source.ID, ID: e.ID})["message"].(message)
	if !info.Forwardable || info.ForwardToken != "" || info.CanReact {
		t.Fatal("read-only sender should not block forwarding")
	}
	ack := whatsmeow.SendResponse{ID: "forward1", Sender: self, Timestamp: time.Unix(95, 0), Chat: dest.chat}
	var sent int
	var during func()
	run := func() response {
		return s.forwardMessage(t.Context(), source, req, nil, nil, func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
			sent++
			want := &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &req.Text, ContextInfo: &waE2E.ContextInfo{
				IsForwarded: new(true), ForwardingScore: new(uint32(3)),
			}}}
			if to != dest.chat || !proto.Equal(want, m) {
				t.Fatal("wrong recipient or leaked original metadata")
			}
			if during != nil {
				during()
			}
			return ack, nil
		})
	}
	reject := func() {
		t.Helper()
		if run()["ok"] != false || sent != 0 {
			t.Fatal("unexpected send")
		}
	}
	req.Text = "another"
	reject()
	req.Text = e.Text
	for _, flag := range []*bool{&source.sharingLimited, &source.privateHistory, &source.archived, &source.disappearing,
		&dest.ReadOnly, &dest.archived, &dest.disappearing, &e.forward.Restricted} {
		*flag = true
		reject()
		*flag = false
	}
	s.book.locked[dest.chat] = true
	reject()
	delete(s.book.locked, dest.chat)
	e.forward.Score = math.MaxUint32
	reject()
	e.forward.Score = 5
	req.Target = s.book.ensure(types.NewJID("234", types.GroupServer), 80).ID
	reject()
	req.Target, e.forward.Score = dest.ID, 2
	if out := run(); out["ok"] != true || out["id"] != ack.ID || sent != 1 {
		t.Fatal("failed to forward", out)
	}
	forwarded := dest.byID[ack.ID]
	if !forwarded.Mine || !forwarded.sent || forwarded.forward.Score != 3 || forwarded.author != self ||
		forwarded.ReplyTo != nil || forwarded.Text != e.Text || !e.Unread || e.ReplyTo == nil {
		t.Fatal("history of forward")
	}
	restored, _ := historyCycle(t, &s.book)
	if restored.lookup(dest.chat).byID[ack.ID].forward.Score != 3 || restored.lookup(source.chat).byID[e.ID].forward.Score != 2 {
		t.Fatal("lost forwarding count")
	}
	ack.ID = "forward2"
	ack.Chat = from
	if run()["error"] != "uncertain" || len(dest.messages) != 1 {
		t.Fatal("wrong acknowledgement")
	}
	ack.Chat = dest.chat
	during = func() { source.discard(e) }
	if run()["error"] != "uncertain" || len(dest.messages) != 1 || sent != 3 {
		t.Fatal("source removed during send")
	}
}

func TestForwardPolicy(t *testing.T) {
	s, source, req, _, _ := restoredMedia(t, false)
	limit := &waCommon.LimitSharing{SharingLimited: new(true)}
	acp := &waCommon.ACP2Setting{Enabled: new(true)}
	for _, c := range []*waE2E.MessageContextInfo{{LimitSharing: limit}, {LimitSharingV2: limit}, {Acp2Setting: acp}} {
		ev := sampleEvent(source.chat, "restricted", 110)
		ev.RawMessage = &waE2E.Message{MessageContextInfo: c}
		if e := decode(ev); e == nil || s.canForward(source, e) {
			t.Fatal("ignored sharing policy")
		}
	}
	eligible := func() bool {
		return s.execute(t.Context(), request{Op: "info", Chat: req.Chat, ID: req.ID})["message"].(message).Forwardable
	}
	if !eligible() {
		t.Fatal("initial")
	}
	ev := sampleEvent(source.chat, "privacy", 110)
	p := &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_LIMIT_SHARING.Enum(), LimitSharing: limit}
	ev.Message = &waE2E.Message{ProtocolMessage: p}
	s.incoming(ev)
	if eligible() {
		t.Fatal("limit sharing")
	}
	s.book, _ = historyCycle(t, &s.book)
	limit.SharingLimited = new(false)
	if eligible() {
		t.Fatal("lost chat policy after restore")
	}
	s.incoming(ev)
	if !eligible() {
		t.Fatal("policy lifted")
	}
	ev.Message.ProtocolMessage = &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_ACP2_SETTING.Enum(), Acp2Setting: acp}
	s.incoming(ev)
	if eligible() {
		t.Fatal("advanced chat privacy")
	}
}

func TestForwardAttachment(t *testing.T) {
	for _, scenario := range []string{"photo", "voice", "new-token", "privacy", "tamper", "stale", "readonly", "wrong-host", "upload-failure", "unconfirmed"} {
		t.Run(scenario, func(t *testing.T) {
			voice := scenario == "voice"
			s, source, base, ev, get := restoredMedia(t, voice)
			e := source.byID[base.ID]
			dest := s.book.ensure(types.NewJID("2222", types.DefaultUserServer), 100)
			info := func() message {
				return s.execute(t.Context(), request{Op: "info", Chat: base.Chat, ID: base.ID})["message"].(message)
			}
			view := s.execute(t.Context(), request{Op: "history", Chat: base.Chat})["items"].([]message)[0]
			if !view.Forwardable || len(view.ForwardToken) != 32 {
				t.Fatal("no attachment token")
			}
			if voice {
				e.readReceipt("5678", "Reader", 114)
			}
			s.incoming(sampleEvent(source.chat, "new", 120))
			if view.ForwardToken != info().ForwardToken {
				t.Fatal("selection changed")
			}
			_, cached := historyCycle(t, &s.book)
			if bytes.Contains(cached, []byte(view.ForwardToken)) {
				t.Fatal("token persisted")
			}
			req := request{Op: "forward", Chat: base.Chat, ID: base.ID, Target: dest.ID, Text: e.Text, ForwardToken: view.ForwardToken}
			asks, uploads, sends := 0, 0, 0
			if scenario == "new-token" {
				s.book, _ = historyCycle(t, &s.book)
				source, dest = s.book.lookup(source.chat), s.book.lookup(dest.chat)
				if info().ForwardToken == req.ForwardToken {
					t.Fatal("token reused")
				}
			}
			s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
				asks++
				if scenario == "privacy" {
					ev.Message.MessageContextInfo = &waE2E.MessageContextInfo{LimitSharing: &waCommon.LimitSharing{SharingLimited: new(true)}}
				}
				s.event(ev)
				return whatsmeow.SendResponse{ID: "request"}, nil
			}
			var data []byte
			fetch := func(ctx context.Context, file whatsmeow.DownloadableMessage) ([]byte, error) {
				data, _ = get(ctx, file)
				if scenario == "tamper" {
					data[0]++
				}
				if scenario == "stale" {
					source.discard(e)
				}
				return data, nil
			}
			upload := func(ctx context.Context, b []byte, kind whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
				uploads++
				if !bytes.Equal(b, voiceSample()) || ctx.Value(uploadContext{}) != kind || voice != (kind == whatsmeow.MediaAudio) {
					t.Fatal("bad upload")
				}
				if scenario == "upload-failure" {
					return whatsmeow.UploadResponse{}, context.DeadlineExceeded
				}
				if scenario == "readonly" {
					dest.ReadOnly = true
				}
				host := "https://mmg.whatsapp.net"
				if scenario == "wrong-host" {
					host = "https://invalid.example"
				}
				hash := sha256.Sum256(b)
				return whatsmeow.UploadResponse{URL: host + "/v/fresh.enc", DirectPath: "/v/fresh.enc?token=abc", MediaKey: bytes.Repeat([]byte{9}, 32),
					FileSHA256: hash[:], FileEncSHA256: bytes.Repeat([]byte{8}, 32), FileLength: uint64(len(b))}, nil
			}
			send := func(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
				sends++
				_, media, ctx := content(m)
				if to != dest.chat || !ctx.GetIsForwarded() || ctx.GetForwardingScore() != 1 || media == nil || *media != *e.Media ||
					downloadMetadata(m, media).path == samplePath || m.GetAudioMessage().GetPTT() != voice {
					t.Fatal("bad envelope")
				}
				if scenario == "unconfirmed" {
					return whatsmeow.SendResponse{}, context.DeadlineExceeded
				}
				return whatsmeow.SendResponse{ID: "newcopy", Chat: to, Sender: s.client.Store.GetJID(), Timestamp: time.Unix(112, 0)}, nil
			}
			got := s.forwardMessage(t.Context(), source, req, fetch, upload, send)
			if !bytes.Equal(data, make([]byte, len(data))) {
				t.Fatal("retained plaintext")
			}
			switch scenario {
			case "voice", "photo":
				trace := got["media_trace"].(mediaTrace)
				if trace.DownloadMS == nil || trace.UploadMS == nil || trace.AckMS == nil || trace.SendMS == nil || trace.VerifyMS == nil || trace.Recovery != "copy" {
					t.Fatal("incomplete media forwarding trace")
				}
				fresh := dest.byID["newcopy"]
				if got["ok"] != true || asks != 1 || uploads != 1 || sends != 1 || fresh == nil || !fresh.Mine || fresh.download == nil ||
					bytes.Equal(fresh.download.key, e.download.key) || fresh.ReplyTo != nil || fresh.forward.Score != 1 {
					t.Fatal(got)
				}
				raw, _ := json.Marshal(fresh.info())
				if bytes.Contains(raw, []byte("fresh.enc")) {
					t.Fatal("file address leak")
				}
			case "unconfirmed":
				trace := got["media_trace"].(mediaTrace)
				if trace.AckMS != nil || trace.SendMS == nil || trace.ErrorType != "uncertain" {
					t.Fatal("reported unavailable response timings")
				}
				if got["error"] != "uncertain" || sends != 1 || len(dest.messages) != 0 {
					t.Fatal(got)
				}
			default:
				if got["ok"] != false || sends != 0 || len(dest.messages) != 0 || scenario == "new-token" && asks != 0 ||
					(scenario == "privacy" || scenario == "tamper" || scenario == "stale") && uploads != 0 {
					t.Fatal(got)
				}
			}
		})
	}
}

func TestForwardMediaPayloads(t *testing.T) {
	file := whatsmeow.UploadResponse{
		URL: "https://mmg.whatsapp.net/v/file.enc", DirectPath: samplePath, FileLength: 80,
		MediaKey: bytes.Repeat([]byte{7}, 32), FileSHA256: bytes.Repeat([]byte{1}, 32),
		FileEncSHA256: bytes.Repeat([]byte{2}, 32), StreamingSidecar: []byte{5},
	}
	c := &waE2E.ContextInfo{IsForwarded: new(true), ForwardingScore: new(uint32(4))}
	for _, spec := range []struct {
		kind, mime, name, text string
		duration               uint32
		mediaType              whatsmeow.MediaType
	}{
		{"photo", "image/jpeg", "", "caption", 0, whatsmeow.MediaImage},
		{"document", "application/pdf", "résumé.pdf", "details", 0, whatsmeow.MediaDocument},
		{"video", "video/mp4", "", "video", 2, whatsmeow.MediaVideo},
		{"video", "video/3gpp", "", "video", 2, whatsmeow.MediaVideo},
		{"video", "video/x-egk-test", "", "video", 2, whatsmeow.MediaVideo},
		{"animation", "video/mp4", "", "", 5, whatsmeow.MediaVideo},
		{"animation", "video/quicktime", "", "", 5, whatsmeow.MediaVideo},
		{"audio", "audio/mpeg", "", "", 4, whatsmeow.MediaAudio},
		{"audio", "audio/ogg", "", "", 5, whatsmeow.MediaAudio},
		{"voice", "audio/ogg", "", "", 5, whatsmeow.MediaAudio},
	} {
		meta := &mediaInfo{Kind: spec.kind, Bytes: file.FileLength, Name: spec.name, Seconds: spec.duration}
		m := mediaEnvelope(file, meta, spec.mime, spec.text, c)
		text, display, ctx := content(m)
		if text != spec.text || display == nil || *display != *meta || !proto.Equal(c, ctx) {
			t.Fatal("lost file metadata", spec.kind)
		}
		ref := downloadMetadata(m, display)
		if ref == nil || ref.kind != spec.mediaType || ref.mime != spec.mime || !bytes.Equal(ref.digest, file.FileSHA256) {
			t.Fatal("invalid credentials", spec.kind)
		}
		if spec.mediaType == whatsmeow.MediaVideo && !bytes.Equal(m.GetVideoMessage().GetStreamingSidecar(), file.StreamingSidecar) {
			t.Fatal("streaming metadata")
		}
	}
}

func TestForwardProtectedBody(t *testing.T) {
	peer := types.NewJID("456", types.DefaultUserServer)
	for _, reason := range []string{"view-once", "ephemeral", "expired", "inner-view-once", "raw-ephemeral"} {
		ev := sampleEvent(peer, "secret", 100)
		switch reason {
		case "view-once":
			ev.IsViewOnceV2 = true
		case "ephemeral":
			ev.IsEphemeral = true
		case "expired":
			ev.Message = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
				Text: new("hidden"), ContextInfo: &waE2E.ContextInfo{Expiration: new(uint32(60))},
			}}
		case "inner-view-once":
			ev.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: new("hidden"), ViewOnce: new(true)}}
		case "raw-ephemeral":
			ev.RawMessage = &waE2E.Message{EphemeralMessage: &waE2E.FutureProofMessage{Message: ev.Message}}
		}
		if decode(ev) != nil {
			t.Fatal("private message in forwarding selection", reason)
		}
	}
}
