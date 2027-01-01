package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

type fakeLibrary struct {
	starts   int
	queries  []string
	timeouts []time.Duration
	events   []json.RawMessage
}

func (*fakeLibrary) Execute(query string) json.RawMessage {
	if query != `{"@type":"getOption","name":"version"}` {
		panic("unexpected execute")
	}
	return json.RawMessage(`{"@type":"optionValueString","value":"1.8.68"}`)
}

func (l *fakeLibrary) Create() int32 {
	l.starts++
	return 42
}

func (l *fakeLibrary) Send(id int32, query json.RawMessage) {
	if id != 42 {
		panic("wrong client")
	}
	l.queries = append(l.queries, string(query))
	if string(query) == `{"@type":"logOut"}` {
		l.events = append(l.events, json.RawMessage(`{"@client_id":42,"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateClosed"}}`))
	}
}

func (l *fakeLibrary) Receive(timeout time.Duration) json.RawMessage {
	l.timeouts = append(l.timeouts, timeout)
	if len(l.events) == 0 {
		return nil
	}
	data := l.events[0]
	l.events = l.events[1:]
	return data
}

func TestOptionalVoiceDirectory(t *testing.T) {
	dir := t.TempDir()
	opt := []string{"--stdio", "--voice-dir", dir}
	if mediaDirectory("installed", opt, true) != "installed" {
		t.Fatal("Windows must keep its bundled library")
	}
	if mediaDirectory("installed", opt, false) != dir {
		t.Fatal("trusted directory rejected")
	}
	for _, args := range [][]string{nil, {"--stdio"}, {"--stdio", "--voice-dir", "."},
		{"--stdio", "--voice-dir", filepath.Join(dir, "absent")}, {"--stdio", "--other", dir},
		append(opt, "extra")} {
		if mediaDirectory("installed", args, false) != "" {
			t.Fatal("unexpected media directory")
		}
	}
	s := server{lib: new(fakeLibrary)}
	if reply := s.hello(); reply["live_pcm"] != nil || reply["live_group_audio"] != nil || reply["ok"] != true {
		t.Fatal("messaging requires neither a media directory nor a call")
	}
}

func TestOfflineHello(t *testing.T) {
	lib := new(fakeLibrary)
	var out bytes.Buffer
	(&server{lib: lib}).serve(strings.NewReader("{\"op\":\"hello\"}\n"), &out)
	if lib.starts != 0 || len(lib.queries) != 0 || !strings.Contains(out.String(), `"version":"1.8.68"`) {
		t.Fatal("hello must not create a client")
	}
}

func TestMacVersionCheckBeforeClientCreation(t *testing.T) {
	for product, expected := range map[string]error{
		"14.0": errMacOSVersion, "15.2.1": errMacOSVersion, "25": errMacOSVersion,
		"26": nil, "26.0.1": nil, "27.0": nil, "": errLibrary, "unknown": errLibrary, "0.0": errLibrary,
	} {
		if got := checkMacOSVersion(product); got != expected {
			t.Errorf("%q: %v", product, got)
		}
	}
	var out bytes.Buffer
	s := server{loadErr: errMacOSVersion}
	s.serve(strings.NewReader("{\"op\":\"hello\"}\n{\"op\":\"start\"}\n"), &out)
	if strings.Count(out.String(), `"error":"macos_version"`) != 2 || s.work != nil {
		t.Fatal("incompatible systems must report the required macOS version")
	}
}

func TestTDJSONVersionOffline(t *testing.T) {
	dir := os.Getenv("EGC_TEST_TDJSON_DIR")
	if dir == "" {
		t.Skip("no local TDLib folder requested")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	lib, err := loadNative(dir)
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	(&server{lib: lib}).serve(strings.NewReader("{\"op\":\"hello\"}\n"), &out)
	expected := "1.8.73"
	if runtime.GOOS == "windows" && runtime.GOARCH == "arm64" {
		expected = "1.8.72"
	}
	var result response
	if json.Unmarshal(out.Bytes(), &result) != nil || result["ok"] != true || result["protocol"] != float64(1) ||
		result["version"] != expected || result["live_av"] != nil || result["video_capture"] != nil || result["video_display"] != nil {
		t.Fatal("unexpected TDLib hello")
	}
	t.Logf("offline hello protocol 1, TDLib %s", result["version"])
}

func TestWorkspaceCheckWithoutLogin(t *testing.T) {
	lib := new(fakeLibrary)
	s := server{lib: lib}
	reply := s.handle(request{Op: "check_workspace"})
	if reply["ok"] != true || len(reply) != 1 || s.work != nil || lib.starts != 0 || len(lib.queries) != 0 {
		t.Fatal("workspace check must not start a client, return paths or send queries")
	}
}

func TestProtocolNoRealClient(t *testing.T) {
	query := `{"@type":"mock","integer":9223372036854775807,"@extra":{"id":-9223372036854775807},"token":"keep private"}`
	event := `{"@type":"mock","@client_id":42,"id":9007199254740993}`
	lines := []string{
		`{"op":"send","query":{}}`,
		`{"op":"start"}`, `{"op":"start"}`,
		`{"op":"send","query":` + query + `}`,
		`{"op":"receive","timeout_ms":0}`, `{"op":"receive"}`, `{"op":"receive","timeout_ms":251}`,
		`{"op":"receive","timeout_ms":-1}`, `{"op":"send","query":[]}`, `{"op":"close"}`,
		`{"op":"start"}`,
	}
	var out bytes.Buffer
	lib := &fakeLibrary{events: []json.RawMessage{json.RawMessage(event)}}
	(&server{lib: lib}).serve(strings.NewReader(strings.Join(lines, "\n")), &out)
	if lib.starts != 1 || len(lib.queries) != 2 || lib.queries[0] != query || lib.queries[1] != `{"@type":"logOut"}` {
		t.Fatal("bad client lifecycle or altered query")
	}
	if strings.Contains(out.String(), "keep private") || !strings.Contains(out.String(), "9007199254740993") {
		t.Fatal("input echoed or event rounded")
	}
	expected := []string{"offline", "", "busy", "", "", "", "format", "format", "format", ""}
	result := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(result) != len(expected) {
		t.Fatal("wrong number of responses")
	}
	for i, line := range result {
		var data response
		if json.Unmarshal([]byte(line), &data) != nil || data["ok"] != (expected[i] == "") || (expected[i] != "" && data["error"] != expected[i]) {
			t.Fatalf("bad response at %d", i)
		}
		if i == 1 {
			dir := data["directory"].(string)
			base, err := tempDirectory()
			if data["client_id"] != float64(42) || !filepath.IsAbs(dir) || err != nil || filepath.Dir(dir) != base {
				t.Fatal("bad workspace")
			}
			if _, err := os.Stat(dir); !os.IsNotExist(err) {
				t.Fatal("workspace not removed")
			}
		}
		if i == 5 && data["event"] != nil {
			t.Fatal("unexpected event")
		}
	}
	if len(lib.timeouts) != 3 || lib.timeouts[0] != 0 || lib.timeouts[1] != 250*time.Millisecond {
		t.Fatal("invalid receive timeout")
	}
}

func TestExplicitLogoutNeedsConfirmationAndCleansUp(t *testing.T) {
	for _, test := range []struct {
		name      string
		online    bool
		reply     string
		confirmed bool
	}{
		{"confirmed", true, `{"@client_id":42,"@type":"ok","@extra":"egk-logout"}`, true},
		{"offline", false, `{"@client_id":42,"@type":"ok","@extra":"egk-logout"}`, false},
		{"unrelated", true, `{"@client_id":42,"@type":"ok","@extra":"other"}`, false},
		{"failed", true, `{"@client_id":42,"@type":"error","@extra":"egk-logout"}`, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			lib := new(fakeLibrary)
			s := server{lib: lib}
			if s.start()["ok"] != true {
				t.Fatal("cannot create test workspace")
			}
			path := s.work.path
			if test.online {
				lib.events = append(lib.events, json.RawMessage(`{"@client_id":42,"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}`))
				s.receive(0)
			}
			lib.events = append(lib.events, json.RawMessage(test.reply), json.RawMessage(`{"@client_id":42,"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateClosed"}}`))
			result := s.handle(request{Op: "logout"})
			if result["ok"] != test.confirmed || (!test.confirmed && result["error"] != "offline") {
				t.Fatalf("unexpected confirmation: %v", result)
			}
			if len(lib.queries) != 1 || lib.queries[0] != `{"@type":"logOut","@extra":"egk-logout"}` {
				t.Fatal("explicit logout was not requested")
			}
			if _, err := os.Stat(path); !os.IsNotExist(err) {
				t.Fatal("workspace not removed")
			}
		})
	}
}

func TestEOFAndPrivateTemp(t *testing.T) {
	a, err := newWorkspace()
	if err != nil {
		t.Fatal(err)
	}
	defer a.remove()
	child := filepath.Join(a.path, "keep")
	if err = os.WriteFile(child, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	lib := new(fakeLibrary)
	(&server{lib: lib}).serve(strings.NewReader(`{"op":"start"}`), &out)
	if len(lib.queries) != 1 || lib.queries[0] != `{"@type":"logOut"}` {
		t.Fatal("EOF skipped logout")
	}
	if _, err = os.Stat(child); err != nil {
		t.Fatal("unrelated directory affected")
	}
}

func TestBadInputAndMissingLibrary(t *testing.T) {
	if _, err := loadNative(t.TempDir()); err == nil {
		t.Fatal("unexpected fallback library")
	}
	var out bytes.Buffer
	new(server).serve(strings.NewReader("{bad}\n{\"op\":\"hello\"}{}\n{\"op\":\"hello\",\"unknown\":true}\n{\"op\":\"hello\"}"), &out)
	if strings.Count(out.String(), `"error":"format"`) != 3 || strings.Count(out.String(), `"error":"binary"`) != 1 {
		t.Fatal("unsafe malformed request handling")
	}
}

func TestWorkspaceCleanupAndIdentity(t *testing.T) {
	work, err := newWorkspace()
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"database", "files"} {
		if err := work.owned.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
		if err := work.owned.WriteFile(filepath.Join(path, "fixture"), []byte("sample"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := work.remove(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(work.path); !os.IsNotExist(err) {
		t.Fatal("workspace not removed")
	}

	// Substitution must fail before any recursive operation, even under the same TEMP.
	a, err := newWorkspace()
	if err != nil {
		t.Fatal(err)
	}
	b, err := newWorkspace()
	if err != nil {
		t.Fatal(err)
	}
	defer b.remove()
	if err := b.owned.WriteFile("untouched", []byte("sample"), 0600); err != nil {
		t.Fatal(err)
	}
	original := a.path
	defer os.Remove(original)
	a.path = b.path
	if err := a.remove(); err == nil {
		t.Fatal("substituted folder accepted")
	}
	if _, err := b.owned.Stat("untouched"); err != nil {
		t.Fatal("unrelated file affected")
	}
}
