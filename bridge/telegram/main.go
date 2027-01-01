package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

type library interface {
	Execute(string) json.RawMessage
	Create() int32
	Send(int32, json.RawMessage)
	Receive(time.Duration) json.RawMessage
}

var errLibrary = errors.New("tdjson unavailable")
var errMacOSVersion = errors.New("Elten requires macOS 26 or newer")

// Match the minimum supported Elten host, even if TDLib can load on older systems.
func checkMacOSVersion(product string) error {
	major, _, _ := strings.Cut(product, ".")
	version, err := strconv.ParseUint(major, 10, 16)
	if err != nil || version == 0 {
		return errLibrary
	}
	if version < 26 {
		return errMacOSVersion
	}
	return nil
}

// Keep TDLib loaded for the life of the process. Its workers may still
// be running after the final response.
func disableLogging(lib library) error {
	for _, query := range []string{`{"@type":"setLogVerbosityLevel","new_verbosity_level":0}`, `{"@type":"setLogStream","log_stream":{"@type":"logStreamEmpty"}}`} {
		var ack struct {
			Type string `json:"@type"`
		}
		if json.Unmarshal(lib.Execute(query), &ack) != nil || ack.Type != "ok" {
			return errLibrary
		}
	}
	return nil
}

type request struct {
	Op        string          `json:"op"`
	Query     json.RawMessage `json:"query"`
	TimeoutMS *int            `json:"timeout_ms"`
}

type response map[string]any

type server struct {
	media     liveCalls
	lib       library
	loadErr   error
	client    int32
	work      *workspace
	closed    bool
	online    bool
	loggedOut bool
}

func failure(reason string) response {
	return response{"ok": false, "error": reason}
}

func (s *server) hello() response {
	result := response{"ok": true, "protocol": 1}
	if ntgPCMSupported && s.media.dir != "" {
		result["live_pcm"] = "pcm48"
		result["live_group_audio"] = true
		result["live_group_channel"] = true
		result["live_group_create"] = true
	}
	var option struct {
		Type  string `json:"@type"`
		Value string `json:"value"`
	}
	if json.Unmarshal(s.lib.Execute(`{"@type":"getOption","name":"version"}`), &option) == nil &&
		option.Type == "optionValueString" && option.Value != "" && len(option.Value) <= 80 {
		result["version"] = option.Value
	}
	return result
}

func (s *server) start() response {
	if s.client != 0 || s.work != nil {
		return failure("busy")
	}
	work, err := newWorkspace()
	if err != nil {
		return failure("td_storage")
	}
	s.work = work
	id := s.lib.Create()
	if id <= 0 {
		s.close()
		return failure("service")
	}
	s.client = id
	return response{"ok": true, "client_id": id, "directory": work.path}
}

func (s *server) receive(timeout time.Duration) response {
	s.flushMedia()
	event := s.lib.Receive(timeout)
	if event == nil {
		return response{"ok": true, "event": nil}
	}
	var envelope struct {
		Client int32           `json:"@client_id"`
		Type   string          `json:"@type"`
		Extra  json.RawMessage `json:"@extra"`
		State  json.RawMessage `json:"state"`
		Auth   struct {
			Type string `json:"@type"`
		} `json:"authorization_state"`
	}
	if !utf8.Valid(event) || json.Unmarshal(event, &envelope) != nil || envelope.Type == "" ||
		envelope.Client != s.client {
		clear(event)
		return failure("format")
	}
	s.closed = envelope.Type == "updateAuthorizationState" && envelope.Auth.Type == "authorizationStateClosed"
	if envelope.Type == "updateConnectionState" {
		var state struct {
			Type string `json:"@type"`
		}
		s.online = json.Unmarshal(envelope.State, &state) == nil && state.Type == "connectionStateReady"
	}
	if envelope.Type == "ok" && string(envelope.Extra) == `"egk-logout"` {
		s.loggedOut = true
	}
	if replacement := s.consumeMedia(event, envelope.Type, envelope.Extra); replacement != nil {
		clear(event)
		return response{"ok": true, "event": replacement}
	}
	if s.closed || envelope.Auth.Type == "authorizationStateLoggingOut" || envelope.Auth.Type == "authorizationStateClosing" {
		s.releaseMedia("ended", false)
	}
	return response{"ok": true, "event": event}
}

func (s *server) close() response {
	return s.stop(false)
}

func (s *server) stop(explicit bool) response {
	s.releaseMedia("ended", true)
	if s.work == nil {
		if explicit {
			return failure("offline")
		}
		return response{"ok": true}
	}
	online := s.online
	forced := false
	if s.client > 0 && !s.closed {
		if explicit {
			s.lib.Send(s.client, json.RawMessage(`{"@type":"logOut","@extra":"egk-logout"}`))
		} else {
			s.lib.Send(s.client, json.RawMessage(`{"@type":"logOut"}`))
		}
		start := time.Now()
		stop := start.Add(5 * time.Second)
		for !s.closed && time.Now().Before(stop) {
			if !forced && time.Since(start) >= 3*time.Second {
				s.lib.Send(s.client, json.RawMessage(`{"@type":"close"}`))
				forced = true
			}
			s.receive(min(250*time.Millisecond, max(0, time.Until(stop))))
		}
	}
	work := s.work
	s.work = nil
	if work.remove() != nil {
		return failure("td_storage")
	}
	if s.client > 0 && !s.closed {
		return failure("timeout")
	}
	// AuthorizationStateClosed alone also occurs after a local close.
	if explicit && (!online || forced || !s.loggedOut) {
		return failure("offline")
	}
	return response{"ok": true}
}

func (s *server) handle(req request) response {
	if s.loadErr == errMacOSVersion {
		return failure("macos_version")
	}
	if s.loadErr != nil || s.lib == nil {
		return failure("binary")
	}
	switch req.Op {
	case "hello":
		return s.hello()
	case "check_workspace":
		if checkWorkspace() != nil {
			return failure("td_storage")
		}
		return response{"ok": true}
	case "start":
		return s.start()
	case "close":
		return s.close()
	case "logout":
		return s.stop(true)
	case "send", "receive", "live":
		if s.client <= 0 || s.closed {
			return failure("offline")
		}
	default:
		return failure("unsupported")
	}
	if req.Op == "live" {
		return s.handleMedia(req.Query)
	}
	if req.Op == "receive" {
		ms := 250
		if req.TimeoutMS != nil {
			ms = *req.TimeoutMS
		}
		if ms < 0 || ms > 250 {
			return failure("format")
		}
		return s.receive(time.Duration(ms) * time.Millisecond)
	}
	var query struct {
		Type  string          `json:"@type"`
		Extra json.RawMessage `json:"@extra"`
	}
	if json.Unmarshal(req.Query, &query) != nil || query.Type == "" {
		return failure("format")
	}
	switch query.Type {
	case "createCall", "acceptCall", "sendCallSignalingData", "joinVideoChat", "createVideoChat", "joinGroupCall", "createGroupCall", "joinLiveStory",
		"toggleGroupCallParticipantIsMuted", "toggleGroupCallParticipantIsHandRaised", "getGroupCallStreamSegment", "leaveGroupCall":
		return failure("denied")
	}
	var tag string
	if json.Unmarshal(query.Extra, &tag) == nil && (strings.HasPrefix(tag, "egk-group:") ||
		strings.HasPrefix(tag, "egk-live:") || strings.HasPrefix(tag, "egk-signal:")) {
		return failure("denied")
	}
	// Pass the original bytes, including numeric fields and @extra, unchanged.
	s.lib.Send(s.client, req.Query)
	return response{"ok": true}
}

func readQueries(input io.Reader, requests chan<- request, done <-chan struct{}) {
	defer close(requests)
	lines := bufio.NewScanner(input)
	lines.Buffer(make([]byte, 4096), 1024*1024)
	for lines.Scan() {
		line := lines.Bytes()
		var req request
		decoder := json.NewDecoder(bytes.NewReader(line))
		decoder.DisallowUnknownFields()
		valid := utf8.Valid(line) && decoder.Decode(&req) == nil && req.Op != "" && decoder.Decode(new(any)) == io.EOF
		clear(line)
		if !valid {
			clear(req.Query)
			req = request{}
		}
		select {
		case requests <- req:
		case <-done:
			clear(req.Query)
			return
		}
		if req.Op == "close" || req.Op == "logout" {
			return
		}
	}
}

func (s *server) mediaDeadline() <-chan time.Time {
	if c := s.media.current; c != nil && !c.closed {
		return time.After(time.Until(c.lastControl.Add(mediaLease)))
	}
	return nil
}

func (s *server) writeReply(encoder *json.Encoder, result response, deadline <-chan time.Time) error {
	if audio, ok := result["audio"].([]byte); ok {
		defer clear(audio)
	}
	if deadline == nil {
		return encoder.Encode(result)
	}
	// Only the write may leave the TDLib thread. Keep the same single
	// in-flight response even if the UI resumes after the lease expires.
	written := make(chan error, 1)
	go func() { written <- encoder.Encode(result) }()
	select {
	case err := <-written:
		return err
	case <-deadline:
		s.releaseMedia("failed", true)
		return <-written
	}
}

func (s *server) serve(input io.Reader, output io.Writer) {
	defer s.close()
	// Keep TDLib and the media driver on this one thread. A stalled UI must
	// not leave capture running indefinitely while stdin is still open.
	requests := make(chan request)
	done := make(chan struct{})
	defer close(done)
	go readQueries(input, requests, done)
	encoder := json.NewEncoder(output)
	encoder.SetEscapeHTML(false)
	for {
		var req request
		var ok bool
		select {
		case <-s.mediaDeadline():
			s.releaseMedia("failed", true)
			continue
		case req, ok = <-requests:
			if !ok {
				return
			}
		}
		result := failure("format")
		if req.Op != "" {
			result = s.handle(req)
		}
		clear(req.Query)
		if s.writeReply(encoder, result, s.mediaDeadline()) != nil || req.Op == "close" || req.Op == "logout" {
			return
		}
	}
}

// Only the process owner can select the optional media directory. TDLib
// always stays beside the executable. NTgCalls checks the fixed name and
// digest again on the open file before loading the library.
func mediaDirectory(executableDir string, args []string, windows bool) string {
	if windows {
		return executableDir
	}
	if len(args) != 3 || args[0] != "--stdio" || args[1] != "--voice-dir" {
		return ""
	}
	dir := args[2]
	if !filepath.IsAbs(dir) || filepath.Clean(dir) != dir || !trustedLibraryPath(dir, true) {
		return ""
	}
	return dir
}

func main() {
	log.SetOutput(io.Discard)
	debug.SetTraceback("none")
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	binary, err := os.Executable()
	s := server{loadErr: err}
	if err == nil {
		s.media.dir = mediaDirectory(filepath.Dir(binary), os.Args[1:], runtime.GOOS == "windows")
		s.lib, s.loadErr = loadNative(filepath.Dir(binary))
	}
	s.serve(os.Stdin, os.Stdout)
}
