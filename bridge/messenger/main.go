package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"egc.local/messenger/libhermes"
	"egc.local/sessionvault"
	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/notify"
	"egc.local/sessionvault/transfer"
	"egc.local/sessionvault/voiceipc"
	"go.mau.fi/mautrix-meta/pkg/messagix"
)

const attemptLifetime = 5 * time.Minute
const maxMediaFrame = (8 << 20) + (512 << 10)

type response map[string]any

// The decoder validates JSON syntax. Inspect the kind without keeping an
// additional copy of the history PIN, message text or attachment.
type fieldKind struct {
	first byte
	size  int
}

func (k *fieldKind) UnmarshalJSON(raw []byte) error {
	k.first, k.size = raw[0], len(raw)
	return nil
}

func (k fieldKind) valid(name string) bool {
	switch name {
	case "single", "opening", "refresh", "value", "e2ee":
		return k.first == 't' || k.first == 'f'
	case "cursor", "reply_to":
		return k.first == '"' || k.first == 'n'
	case "options", "muted":
		return k.first == '['
	default:
		return k.first == '"'
	}
}

// Each operation admits only the fields it consumes. In particular a PIN
// must never enter a command other than restore_history.
func validInboxFields(op string, seen map[string]bool) bool {
	switch op {
	case "snapshot":
		return seen["limit"] && (len(seen) == 2 || (len(seen) == 4 && seen["account"] && seen["chat"]))
	case "restore_history":
		return len(seen) == 3 && seen["account"] && seen["pin"]
	}
	if !seen["account"] || !seen["chat"] {
		return false
	}
	extra := len(seen) - 3 // op, account, chat
	if (op == "document" || op == "album") && seen["text"] {
		extra--
	}
	switch op {
	case "schedule_target":
		return extra == 0
	case "history":
		if seen["cursor"] {
			extra--
		}
		return extra == 0 || extra == 1 && (seen["opening"] || seen["refresh"])
	case "info":
		return extra == 1 && seen["id"]
	case "send":
		return seen["text"] && (extra == 1 || (extra == 2 && seen["reply_to"]))
	case "send_poll":
		return extra == 2 && seen["text"] && seen["options"]
	case "read":
		return seen["id"] && (extra == 1 || (extra == 2 && seen["single"]))
	case "react":
		return extra == 2 && seen["id"] && seen["emoji"]
	case "edit":
		return extra == 2 && seen["id"] && seen["text"]
	case "delete":
		return extra == 3 && seen["id"] && seen["scope"] && seen["delete_revision"]
	case "mute":
		return seen["value"] && (extra == 1 || extra == 2 && seen["seconds"])
	case "media":
		if seen["transfer"] {
			extra--
		}
		return seen["id"] && (extra == 1 || (extra == 2 && seen["attachment_token"]))
	case "document":
		if seen["media_kind"] {
			extra--
		}
		return extra == 2 && seen["name"] && (seen["data"] || seen["transfer"])
	case "album":
		return extra == 1 && seen["items"]
	case "send_voice":
		return seen["data"] != seen["transfer"] && (extra == 1 || extra == 2 && seen["media_kind"])
	default:
		return false
	}
}

func failure(code string) response { return response{"ok": false, "error": code} }
func next(step string) response    { return response{"ok": true, "step": step} }

type request struct {
	op, method, profile, username string
	code, password                secretField
	fileTransfer                  bool
	raw                           []byte
	voice                         *voiceCommand
	approveSend                   func(context.Context) bool
}

var validToken = regexp.MustCompile(`^[a-f0-9]{64}$`)
var validDeleteRevision = regexp.MustCompile(`^[a-f0-9]{32}$`)

func parse(line []byte) (request, bool) {
	var req request
	if len(line) > maxMediaFrame || !utf8.Valid(line) {
		return req, false
	}
	d := json.NewDecoder(bytes.NewReader(line))
	if tok, err := d.Token(); err != nil || tok != json.Delim('{') {
		return req, false
	}
	seen := map[string]bool{}
	var mediaKind string
	hasText := false
	for d.More() {
		key, err := d.Token()
		name, ok := key.(string)
		if err != nil || !ok || seen[name] || len(seen) > 32 || name != strings.ToLower(name) {
			return req, false
		}
		seen[name] = true
		var target *string
		switch name {
		case "op":
			target = &req.op
		case "method":
			target = &req.method
		case "code":
			if d.Decode(&req.code) != nil {
				return req, false
			}
		case "username":
			target = &req.username
		case "password":
			if d.Decode(&req.password) != nil {
				return req, false
			}
		case "profile":
			target = &req.profile
		case "scope":
			var scope string
			if d.Decode(&scope) != nil || (scope != "me" && scope != "everyone") {
				return req, false
			}
		case "delete_revision":
			var revision string
			if d.Decode(&revision) != nil || !validDeleteRevision.MatchString(revision) {
				return req, false
			}
		case "media_kind":
			if d.Decode(&mediaKind) != nil || (mediaKind != "document" && mediaKind != "image" && mediaKind != "video" && mediaKind != "audio") {
				return req, false
			}
		case "items":
			var items transfer.Album
			if len(line) > messagetext.AttachmentFrameLimit("album", true, messagetext.Messenger) || d.Decode(&items) != nil {
				return req, false
			}
			req.fileTransfer = true
		case "transfer":
			var id string
			if d.Decode(&id) != nil || !transfer.Valid(id) {
				return req, false
			}
			req.fileTransfer = true
		case "seconds":
			var seconds uint32
			if d.Decode(&seconds) != nil || !validMuteSeconds(seconds) {
				return req, false
			}
		case "limit":
			var limit int
			if d.Decode(&limit) != nil || limit <= 0 {
				return req, false
			}
		default:
			var kind fieldKind
			if d.Decode(&kind) != nil || !kind.valid(name) {
				return req, false
			}
			if name == "text" {
				hasText = kind.size > 2 // Exclude the two JSON quotes.
			}
		}
		if target != nil && (d.Decode(target) != nil || *target == "") {
			return req, false
		}
	}
	if tok, err := d.Token(); err != nil || tok != json.Delim('}') {
		return req, false
	}
	if _, err := d.Token(); err != io.EOF {
		return req, false
	}
	if mediaKind != "" && (req.op == "send_voice") != (mediaKind == "audio") {
		return req, false
	}
	if len(line) > messagetext.AttachmentFrameLimit(req.op, hasText, messagetext.Messenger) && !(seen["data"] && (req.op == "document" || req.op == "send_voice")) {
		return req, false
	}
	if req.op != "voice_call" && (seen["ticket"] || seen["action"] || seen["audio"] || seen["muted"]) {
		return req, false
	}
	profile := sessionvault.ValidProfile(req.profile)
	switch req.op {
	case "hello", "close", "poll":
		return req, len(seen) == 1
	case "start":
		return req, len(seen) == 2 && profile
	case "resume", "status", "forget":
		return req, len(seen) == 2 && profile
	case "method":
		return req, len(seen) == 2 && len(req.method) <= 20 && seen["method"]
	case "code":
		return req, len(seen) == 2 && len(req.code) <= 12 && seen["code"]
	case "credentials":
		return req, len(seen) == 3 && seen["username"] && seen["password"]
	case "contacts":
		req.raw = line
		return req, len(seen) == 3 && seen["account"] && seen["query"]
	case "start_chat":
		req.raw = line
		return req, len(seen) == 4 && seen["account"] && seen["recipient"] && seen["text"]
	case "voice_call":
		req.voice = parseVoiceCall(line, seen)
		return req, req.voice != nil
	case "call_thread":
		req.raw = line
		if !seen["account"] || !seen["chat"] {
			return req, false
		}
		if !seen["id"] {
			return req, len(seen) == 3
		}
		// An invalid invitation must never become an outgoing thread lookup.
		var call struct{ ID string }
		return req, len(seen) == 4 && json.Unmarshal(line, &call) == nil && validToken.MatchString(call.ID)
	case "forward":
		req.raw = line
		return req, (len(seen) == 8 || len(seen) == 9 && seen["transfer"]) &&
			seen["account"] && seen["chat"] && seen["id"] && seen["target"] &&
			seen["text"] && seen["forward_token"] && seen["e2ee"]
	default:
		if !validInboxFields(req.op, seen) {
			return req, false
		}
		req.raw = line
		return req, true
	}
}

type inbox interface {
	Handle(context.Context, []byte) response
	HandleVoice(*voiceCommand) response
	SetCallHandler(func(libhermes.CallEvent))
	Close() error
}

type operations struct {
	open   func(context.Context, *messagix.Client, string) (inbox, error)
	resume func(context.Context, string) (inbox, error)
	saved  func(string) (bool, error)
	forget func(string) error
	why    func(error) string
	login  func() loginDriver
}

type server struct {
	channel  voiceipc.Channel
	ops      operations
	box      inbox
	delivery *notify.Delivery[libhermes.CallEvent]
	attempt  *loginAttempt
	profile  string
	expiry   time.Time
	expired  bool
}

func (s *server) reset() {
	if s.attempt != nil {
		s.attempt.cancel()
	}
	s.attempt = nil
	s.profile = ""
	s.expiry = time.Time{}
}

func (s *server) close() error {
	s.channel.Bind(nil)
	s.reset()
	if s.box != nil {
		box := s.box
		s.box = nil
		s.delivery.Release()
		defer s.delivery.Wait()
		s.delivery = nil
		box.SetCallHandler(nil)
		return box.Close()
	}
	return nil
}

func (s *server) connected(box inbox, err error) response {
	if err != nil {
		if box != nil {
			box.Close()
		}
		return failure(s.ops.why(err))
	}
	if box == nil {
		return failure("service")
	}
	s.box = box
	return next("ready")
}

func (s *server) handle(req request, now time.Time) response {
	defer req.clearCredentials()
	if req.op == "hello" {
		return diagnostic()
	}
	if req.op == "close" {
		if s.close() != nil {
			return failure("storage")
		}
		return response{"ok": true}
	}
	if !s.expiry.IsZero() && !now.Before(s.expiry) {
		s.reset()
		s.expired = true
	}
	if req.voice != nil {
		defer clear(req.voice.Audio)
		if s.box == nil {
			return failure("offline")
		}
		box := s.box
		reply := box.HandleVoice(req.voice)
		if reply["ok"] == true && reply["state"] != "failed" && req.voice.startsCall() {
			account, ticket := req.voice.Account, req.voice.Ticket
			s.channel.Bind(func(line []byte) map[string]any {
				q, ok := parse(line)
				defer q.clearCredentials()
				if q.voice != nil {
					defer clear(q.voice.Audio)
				}
				if !ok || q.voice == nil || q.voice.Account != account || q.voice.Ticket != ticket || !voiceipc.Control(q.voice.Action) {
					return failure("format")
				}
				return box.HandleVoice(q.voice)
			})
			reply["voice_lane"] = true
		}
		return reply
	}
	if req.raw != nil {
		if s.box == nil {
			return failure("offline")
		}
		timeout := 45 * time.Second
		if req.fileTransfer || req.op == "forward" {
			timeout = time.Hour
		}
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		if req.approveSend != nil {
			ctx = context.WithValue(ctx, sendApprovalKey{}, req.approveSend)
		}
		return s.box.Handle(ctx, req.raw)
	}
	switch req.op {
	case "start", "status", "resume", "forget":
		if s.box != nil || !s.expiry.IsZero() {
			return failure("busy")
		}
		if req.op == "status" {
			saved, err := s.ops.saved(req.profile)
			if err != nil {
				return failure(s.ops.why(err))
			}
			return response{"ok": true, "saved": saved}
		}
		if req.op == "forget" {
			if err := s.ops.forget(req.profile); err != nil {
				return failure(s.ops.why(err))
			}
			return response{"ok": true}
		}
		if diagnostic()["ok"] != true {
			return failure("binary")
		}
		s.expired = false
		if req.op == "resume" {
			ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
			defer cancel()
			return s.connected(s.ops.resume(ctx, req.profile))
		}
		if s.ops.saved != nil {
			saved, err := s.ops.saved(req.profile)
			if err != nil {
				return failure(s.ops.why(err))
			}
			if saved {
				return failure("busy")
			}
		}
		s.expiry = now.Add(attemptLifetime)
		s.profile = req.profile
		s.attempt = beginLogin(context.Background(), s.ops.login())
		return next("credentials")
	}
	if s.expired {
		return failure("expired")
	}
	if s.attempt == nil {
		return failure("offline")
	}
	result, client := s.attempt.advance(req)
	if client == nil {
		if result["ok"] != true || result["step"] == "browser" {
			s.reset()
		}
		return result
	}
	profile := s.profile
	s.reset()
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	return s.connected(s.ops.open(ctx, client, profile))
}

func (s *server) scan(scanner *bufio.Scanner) bool {
	if s.expiry.IsZero() {
		return scanner.Scan()
	}
	expired := make(chan struct{})
	timer := time.AfterFunc(time.Until(s.expiry), func() {
		s.reset()
		s.expired = true
		close(expired)
	})
	ok := scanner.Scan()
	if !timer.Stop() {
		<-expired
	}
	return ok
}

func (s *server) serve(input io.Reader, output io.Writer) {
	defer s.close()
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 4096), maxMediaFrame+2)
	readingApproval := false
	scanner.Split(func(data []byte, atEOF bool) (int, []byte, error) {
		// ScanLines normally accepts a final, unterminated line on EOF.
		// A partial write from a closing caller must never approve a send.
		if readingApproval && (atEOF || len(data) > maxApprovalFrame) && bytes.IndexByte(data, '\n') < 0 {
			return 0, nil, io.ErrUnexpectedEOF
		}
		return bufio.ScanLines(data, atEOF)
	})
	encoder := json.NewEncoder(output)
	// A media reply can span many pipe writes. Never splice a call into it.
	var writes sync.Mutex
	write := func(frame any) error {
		writes.Lock()
		defer writes.Unlock()
		if reply, ok := frame.(response); ok {
			if audio, ok := reply["audio"].([]byte); ok {
				return voiceipc.WriteMedia(output, reply, audio)
			}
			if data, ok := reply["data"].([]byte); ok {
				return voiceipc.WriteMedia(output, reply, data)
			}
		}
		return encoder.Encode(frame)
	}
	for s.scan(scanner) {
		line := scanner.Bytes()
		req, valid := parse(line)
		if req.raw == nil {
			clear(line)
		}
		stop := false
		if valid && req.raw != nil {
			req.approveSend = func(ctx context.Context) bool {
				// Handle has already decoded the request. Release the scanner
				// buffer before reading a second frame from the same stream.
				clear(line)
				line = nil
				readingApproval = true
				approved, keep := confirmWaitingSend(ctx, input, scanner, write)
				readingApproval = false
				stop = !keep
				return approved
			}
		}
		result := failure("format")
		if valid {
			result = s.handle(req, time.Now())
		} else {
			req.clearCredentials()
		}
		clear(line)
		if write(result) != nil || stop || valid && req.op == "close" {
			return
		}
		if result["step"] == "ready" && s.box != nil {
			s.delivery = notify.New(func(event libhermes.CallEvent) { _ = write(event) })
			s.box.SetCallHandler(s.delivery.Send)
		}
	}
}
