package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"runtime/debug"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"egc.local/sessionvault"
	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/transfer"
	"egc.local/sessionvault/voiceipc"
	"go.mau.fi/whatsmeow/store"
)

type request struct {
	Op             string          `json:"op"`
	Account        string          `json:"account"`
	Action         string          `json:"action"`
	Ticket         string          `json:"ticket"`
	Audio          *documentBytes  `json:"audio"`
	Profile        string          `json:"profile"`
	Phone          string          `json:"phone"`
	Recipient      string          `json:"recipient"`
	Chat           string          `json:"chat"`
	Target         string          `json:"target"`
	ForwardToken   string          `json:"forward_token"`
	Scope          string          `json:"scope"`
	DeleteRevision string          `json:"delete_revision"`
	ID             string          `json:"id"`
	Text           string          `json:"text"`
	Name           string          `json:"name"`
	MediaKind      string          `json:"media_kind"`
	Items          *transfer.Album `json:"items"`
	Data           *documentBytes  `json:"data"`
	Transfer       string          `json:"transfer"`
	Seconds        uint32          `json:"seconds"`
	Emoji          *string         `json:"emoji"`
	ReplyTo        *string         `json:"reply_to"`
	Cursor         *string         `json:"cursor"`
	Limit          int             `json:"limit"`
	Value          *bool           `json:"value"`
	Options        *[]string       `json:"options"`
}

type response map[string]any

func fail(reason string) response {
	return response{"ok": false, "error": reason}
}

var internationalNumber = regexp.MustCompile(`^[1-9][0-9]{6,14}$`)
var validRecipient = regexp.MustCompile(`^[0-9a-f]{64}$`)

type server struct {
	channel      voiceipc.Channel
	active       *session
	localAppData string
	write        func(response) error
}

func (srv *server) close(logout bool) response {
	srv.channel.Bind(nil)
	current := srv.active
	srv.active = nil
	if current != nil {
		if reason := current.finish(logout); reason != "" {
			return fail(reason)
		}
	}
	return response{"ok": true}
}

func (srv *server) storage(req request) response {
	if !sessionvault.ValidProfile(req.Profile) {
		return fail("format")
	}
	if s := srv.active; s != nil && s.vault != nil && s.vault.profile == req.Profile {
		if req.Op == "saved" {
			return response{"ok": true, "saved": s.saved()}
		}
		return fail("busy")
	}
	v, reason := openVault(srv.localAppData, req.Profile)
	if reason != "" {
		return fail(reason)
	}
	defer v.close()
	if req.Op == "forget" {
		if v.forget() != nil {
			return fail("storage")
		}
		return response{"ok": true}
	}
	saved, err := v.exists()
	if err != nil {
		return fail("storage")
	}
	return response{"ok": true, "saved": saved}
}

func (srv *server) start(req request) response {
	restore := req.Op == "restore"
	if !restore && !internationalNumber.MatchString(req.Phone) {
		return fail("format")
	}
	if (restore || req.Profile != "") && !sessionvault.ValidProfile(req.Profile) {
		return fail("format")
	}
	if s := srv.active; s != nil {
		if restore && s.vault != nil && s.vault.profile == req.Profile {
			if phase := s.status(); terminalPhase(phase) {
				return fail(phase)
			}
		}
		return fail("busy")
	}
	var v *vault
	var data []byte
	if req.Profile != "" {
		var reason string
		v, reason = openVault(srv.localAppData, req.Profile)
		if reason != "" {
			return fail(reason)
		}
		defer func() {
			if srv.active == nil {
				v.close()
			}
		}()
		saved, err := v.exists()
		if err != nil || (restore && !saved) {
			return fail("storage")
		}
		if !restore && saved {
			return fail("busy")
		}
		if restore {
			data, err = v.read()
			if err != nil {
				return fail("storage")
			}
		}
	}
	s, err := openSession(data)
	if err != nil {
		if restore {
			return fail("storage")
		}
		return fail("service")
	}
	srv.active = s
	s.calls.setWriter(srv.write)
	s.vault = v
	var result response
	if restore {
		s.remembered = true
		result = s.restore()
	} else {
		result = s.pair(req.Phone)
	}
	// Authentication events are asynchronous and can precede the return
	// from ConnectContext or PairPhone. Later failures surface via status.
	if phase := s.status(); terminalPhase(phase) {
		result = fail(phase)
	}
	if result["ok"] != true {
		srv.close(false)
	}
	return result
}

func (srv *server) execute(req request) (out response) {
	if req.Op == "album" {
		defer func() {
			if out != nil && out["ok"] != true && out["confirmed_count"] == nil {
				out["confirmed_count"] = 0
			}
		}()
	} else if req.Items != nil {
		return fail("format")
	}
	if req.MediaKind != "" && req.Op != "document" && req.Op != "send_voice" {
		return fail("format")
	}
	if req.Transfer != "" && (req.Op != "download" && req.Op != "document" && req.Op != "forward" &&
		req.Op != "send_voice" && req.Op != "voice" || !transfer.Valid(req.Transfer)) {
		return fail("format")
	}
	if req.Options != nil && req.Op != "send_poll" {
		return fail("format")
	}
	if req.Op == "voice_call" {
		if !req.validVoiceCall() {
			return fail("format")
		}
		if srv.active == nil {
			return fail("offline")
		}
		active := srv.active
		reply := active.handleVoiceCall(req)
		if reply["ok"] == true && req.startsVoiceCall() {
			account, ticket := req.Account, req.Ticket
			srv.channel.Bind(func(line []byte) map[string]any {
				q, ok := parseRequest(line)
				if q.Audio != nil {
					defer clear(*q.Audio)
				}
				if q.Data != nil {
					defer clear(*q.Data)
				}
				if !ok || q.Account != account || q.Ticket != ticket || !q.validVoiceCall() || !voiceipc.Control(q.Action) {
					return fail("format")
				}
				return active.handleVoiceCall(q)
			})
			reply["voice_lane"] = true
		}
		return reply
	}
	if req.Op != "group_change" && (req.Ticket != "" || req.Action != "") || req.Audio != nil {
		return fail("format")
	}
	if req.Op != "delete" && req.Op != "delete_scopes" && (req.Scope != "" || req.DeleteRevision != "" ||
		req.Account != "" && req.Op != "call_desktop" && req.Op != "played" && req.Op != "recording" && req.Op != "presence" &&
			req.Op != "schedule_target" && !req.groupOperation()) {
		return fail("format")
	}
	if req.Op != "forward" && (req.Target != "" || req.ForwardToken != "") {
		return fail("format")
	}
	if req.Op != "send_voice" && (req.Op != "mute" && req.Seconds != 0 || req.Op != "document" && (req.Data != nil || req.Name != "")) {
		return fail("format")
	}
	switch req.Op {
	case "group_members", "group_change":
		if !req.validGroupRequest() {
			return fail("format")
		}
	case "delete", "delete_scopes":
		if !req.validDelete() {
			return fail("format")
		}
	case "forward":
		if !req.validForward() {
			return fail("format")
		}
	case "call_desktop":
		if !callToken.MatchString(req.Account) || (req.Chat == "") == (req.ID == "") ||
			(req.Chat != "" && !validID(req.Chat)) || (req.ID != "" && !callToken.MatchString(req.ID)) ||
			req != (request{Op: req.Op, Account: req.Account, Chat: req.Chat, ID: req.ID}) {
			return fail("format")
		}
	case "reject_call":
		if !callToken.MatchString(req.ID) || req != (request{Op: req.Op, ID: req.ID}) {
			return fail("format")
		}
	case "download":
		if !validID(req.ID) || !validID(req.Chat) || req != (request{Op: req.Op, Chat: req.Chat, ID: req.ID, Transfer: req.Transfer}) {
			return fail("format")
		}
	case "send_voice":
		if !req.validVoice() {
			return fail("format")
		}
	case "document":
		if !req.validDocument() {
			return fail("format")
		}
	case "album":
		if !req.validAlbum() {
			return fail("format")
		}
	case "hello":
		return response{"ok": true, "protocol": 1, "desktop": desktopAvailable(), "voice_call": voiceCodec,
			"voice_group_dial": voiceCodec == "pcm48", "voice_group_join": voiceCodec == "pcm48", "group_management": true}
	case "logout":
		return srv.close(true)
	case "close":
		return srv.close(false)
	case "saved", "forget":
		return srv.storage(req)
	case "pair", "restore":
		return srv.start(req)
	case "remember":
		if srv.active == nil {
			return fail("offline")
		}
		return srv.active.remember(req.Profile)
	case "status":
		if srv.active != nil {
			return srv.active.pairingStatus()
		}
		return response{"ok": true, "state": "offline", "saved": false}
	case "reconnect":
		if req != (request{Op: "reconnect"}) {
			return fail("format")
		}
		if srv.active == nil {
			return fail("offline")
		}
		result := srv.active.reconnectPairing()
		if phase := srv.active.status(); terminalPhase(phase) {
			return fail(phase)
		}
		return result
	case "react":
		if !validID(req.ID) || !validID(req.Chat) || req.Emoji == nil || !supportedReaction(*req.Emoji) {
			return fail("format")
		}
	case "probe_phone":
		if !internationalNumber.MatchString(req.Phone) || req.Chat != "" || req.Text != "" || req.Recipient != "" {
			return fail("format")
		}
	case "send_poll":
		if !req.validPoll() {
			return fail("format")
		}
	case "send", "edit", "start_chat":
		if req.Op == "start_chat" && (!validRecipient.MatchString(req.Recipient) || req.Phone != "" || req.Chat != "" || req.ID != "" || req.ReplyTo != nil) {
			return fail("format")
		}
		if req.Op == "edit" && (!validID(req.ID) || !validID(req.Chat) || req.ReplyTo != nil) {
			return fail("format")
		}
		if strings.TrimSpace(req.Text) == "" || !messagetext.Fits(req.Text, messagetext.WhatsApp) ||
			(req.ReplyTo != nil && *req.ReplyTo == "") {
			return fail("format")
		}
	case "snapshot":
		if req.Limit < 1 || req.Limit > 200 {
			return fail("format")
		}
	case "played":
		if !callToken.MatchString(req.Account) || !validID(req.Chat) || !validID(req.ID) ||
			req != (request{Op: req.Op, Account: req.Account, Chat: req.Chat, ID: req.ID}) {
			return fail("format")
		}
	case "schedule_target":
		if !callToken.MatchString(req.Account) || historyAddress(req.Chat).IsEmpty() ||
			req != (request{Op: req.Op, Account: req.Account, Chat: req.Chat}) {
			return fail("format")
		}
	case "presence":
		if !req.validPresence() {
			return fail("format")
		}
	case "recording":
		if !callToken.MatchString(req.Account) || !validID(req.Chat) || req.Value == nil ||
			req != (request{Op: req.Op, Account: req.Account, Chat: req.Chat, Value: req.Value}) {
			return fail("format")
		}
	case "typing":
		if !validID(req.Chat) || req != (request{Op: "typing", Chat: req.Chat, Value: req.Value}) {
			return fail("format")
		}
	case "voice":
		if !validID(req.ID) || !validID(req.Chat) || req.Transfer != "" && req.Value != nil ||
			req != (request{Op: req.Op, Chat: req.Chat, ID: req.ID, Value: req.Value, Transfer: req.Transfer}) {
			return fail("format")
		}
	case "read_empty":
		if !validID(req.Chat) || len(req.ID) != 26 || !validID(req.ID) || req != (request{Op: req.Op, Chat: req.Chat, ID: req.ID}) {
			return fail("format")
		}
	case "read", "read_message", "info":
		if !validID(req.ID) || !validID(req.Chat) {
			return fail("format")
		}
	case "mute":
		if !validID(req.Chat) || req.Value == nil || !validMuteDuration(*req.Value, req.Seconds) ||
			req != (request{Op: "mute", Chat: req.Chat, Value: req.Value, Seconds: req.Seconds}) {
			return fail("format")
		}
	case "pin":
		if !validID(req.Chat) || req.Value == nil || req != (request{Op: "pin", Chat: req.Chat, Value: req.Value}) {
			return fail("format")
		}
	case "older", "recover_unread":
		if !validID(req.Chat) || req != (request{Op: req.Op, Chat: req.Chat}) {
			return fail("format")
		}
	case "history", "unread":
	default:
		return fail("unsupported")
	}
	s := srv.active
	if s == nil {
		return fail("offline")
	}
	phase := s.status()
	if terminalPhase(phase) {
		return fail(phase)
	}
	switch phase {
	case "ready":
	case "waiting":
		return fail("busy")
	default:
		return fail("offline")
	}
	timeout := 12 * time.Second
	if req.Op == "recover_unread" {
		timeout = 17 * time.Second
	} else if req.prefetchVoice() {
		timeout = 4 * time.Second
	} else if req.Op == "voice" && req.Transfer == "" {
		// Leave room for a phone lookup and the transfer before the 35s IPC deadline.
		timeout = 30 * time.Second
	} else if req.Transfer != "" || req.Op == "album" || req.Op == "forward" && req.ForwardToken != "" {
		timeout = time.Hour
	} else if req.Op == "document" || req.Op == "send_voice" || req.Op == "download" || req.Op == "forward" {
		timeout = 45 * time.Second
	}
	ctx, cancel := context.WithTimeout(s.ctx, timeout)
	defer cancel()
	if req.Transfer != "" {
		watched, stop := transfer.Watch(ctx, req.Transfer)
		defer stop()
		if watched.Err() != nil {
			return fail("unavailable")
		}
		ctx = watched
	}
	if req.Op == "snapshot" && s.storageFailed.Swap(false) {
		return fail("storage")
	}
	result := s.execute(ctx, req)
	// Cancellation by a permanent disconnect can look like an ordinary
	// transport failure. Preserve confirmed and uncertain sends, partial
	// album counts and diagnostic fields.
	switch result["error"] {
	case "offline", "timeout", "service", "busy":
		if phase := s.status(); terminalPhase(phase) {
			result["error"] = phase
		}
	}
	if req.Op == "snapshot" && result["ok"] == true {
		s.snapshotReady = true
	}
	return result
}

func parseRequest(data []byte) (request, bool) {
	var req request
	if len(data) > captionedFrameLimit {
		return req, false
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	valid := utf8.Valid(data) && decoder.Decode(&req) == nil && req.Op != "" && decoder.Decode(new(any)) == io.EOF
	if valid && (req.Op == "delete" || req.Op == "delete_scopes") {
		valid = unambiguousDelete(data, req.Op)
	}
	if valid && req.groupOperation() {
		valid = exactFields(json.NewDecoder(bytes.NewReader(data)), req.groupFields())
	}
	if valid && (req.Op == "presence" || req.Op == "schedule_target") {
		fields := map[string]bool{"op": true, "account": true, "chat": true}
		if req.Op == "presence" {
			fields["value"] = true
		}
		valid = exactFields(json.NewDecoder(bytes.NewReader(data)), fields)
	}
	limit := messagetext.FrameLimit(req.Op, messagetext.WhatsApp)
	switch req.Op {
	case "group_change":
		if req.Action == "mention" {
			limit = messagetext.FrameLimit("send", messagetext.WhatsApp)
		}
	case "document", "album":
		limit = messagetext.AttachmentFrameLimit(req.Op, req.Text != "", messagetext.WhatsAppCaption)
		if req.Op == "document" && req.Transfer == "" && req.Data != nil {
			limit += 8 << 20
		}
	case "send_voice":
		if req.Transfer == "" && req.Data != nil {
			limit = documentFrameLimit
		}
	}
	return req, valid && len(data) <= limit
}

// Signals and command replies share stdout. Keep even large media frames indivisible.
func frameWriter(output io.Writer) func(response) error {
	encoder := json.NewEncoder(output)
	encoder.SetEscapeHTML(false)
	var mu sync.Mutex
	return func(frame response) error {
		mu.Lock()
		defer mu.Unlock()
		if audio, ok := frame["audio"].([]byte); ok {
			return voiceipc.WriteMedia(output, frame, audio)
		}
		if data, ok := frame["data"].([]byte); ok {
			return voiceipc.WriteMedia(output, frame, data)
		}
		return encoder.Encode(frame)
	}
}

func serve(input io.Reader, output io.Writer) {
	srv := &server{write: frameWriter(output)}
	if len(os.Args) == 3 && os.Args[1] == "--data-dir" && filepath.IsAbs(os.Args[2]) {
		srv.localAppData = filepath.Clean(os.Args[2])
	}
	defer srv.close(false)
	stream := srv.channel.Split(input, os.Stderr)
	defer stream.Close()
	reader := bufio.NewReaderSize(stream, normalFrameLimit)
	for {
		frame, more := readFrame(reader)
		if !more {
			return
		}
		req, valid := parseRequest(frame)
		clear(frame)
		result := fail("format")
		if valid {
			result = srv.execute(req)
		}
		if req.Data != nil {
			clear(*req.Data)
		}
		if req.Audio != nil {
			clear(*req.Audio)
		}
		err := srv.write(result)
		if audio, ok := result["audio"].([]byte); ok {
			clear(audio)
		}
		if data, ok := result["data"].([]byte); ok {
			clear(data)
		}
		if err != nil || (valid && (req.Op == "logout" || req.Op == "close")) {
			return
		}
	}
}

func main() {
	store.DeviceProps.Os = new("Elten Global Communicator")
	log.SetOutput(io.Discard)
	debug.SetTraceback("none")
	serve(os.Stdin, os.Stdout)
}
