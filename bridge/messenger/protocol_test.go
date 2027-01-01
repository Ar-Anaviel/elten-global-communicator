package main

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"egc.local/sessionvault/messagetext"
)

func TestMessengerDeleteProtocol(t *testing.T) {
	const base = `{"op":"delete","account":"10","chat":"20","id":"one"`
	const revision = `,"delete_revision":"0123456789abcdef0123456789abcdef"`
	for _, scope := range []string{"me", "everyone"} {
		line := []byte(base + revision + `,"scope":"` + scope + `"}`)
		req, ok := parse(line)
		var q inboxCommand
		if !ok || json.Unmarshal(req.raw, &q) != nil || q.Op != "delete" || q.Scope != scope ||
			q.Account != "10" || q.Chat != "20" || q.ID != "one" || q.DeleteRevision != "0123456789abcdef0123456789abcdef" {
			t.Fatal("invalid deletion command", scope)
		}
	}
	for _, extra := range []string{``, revision, `,"scope":"me"`, revision + `,"scope":"all"`,
		revision + `,"scope":false`, revision + `,"scope":"me","scope":"everyone"`,
		revision + `,"scope":"everyone","text":"x"`, `,"scope":"me","delete_revision":"abc"`,
		`,"scope":"everyone","delete_revision":"0123456789ABCDEF0123456789ABCDEF"`} {
		if _, ok := parse([]byte(base + extra + "}")); ok {
			t.Fatal("ambiguous deletion accepted")
		}
	}
}

func TestMessengerCaption(t *testing.T) {
	const document = `{"op":"document","account":"10","chat":"20","name":"video.mp4"`
	const transfer = `,"transfer":"0123456789abcdef0123456789abcdef"`
	const inline = `,"data":"eA=="`
	const items = `"items":[{"name":"a.mp4","media_kind":"video"` + transfer + `},{"name":"b.mp4","media_kind":"video","transfer":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]`
	const album = `{"op":"album","account":"10","chat":"20",` + items
	maxText := strings.Repeat(`\ud83c\udfac`, messagetext.Messenger/2)
	for _, prefix := range []string{document + transfer, document + inline, document + transfer + `,"media_kind":"video"`, album} {
		for _, raw := range []string{"", `Dwa słowa\n@everyone`, maxText} {
			line := []byte(prefix + `,"text":"` + raw + `"}`)
			req, ok := parse(line)
			var q inboxCommand
			if !ok || json.Unmarshal(req.raw, &q) != nil || !messagetext.ValidCaption(q.Text, messagetext.Messenger) ||
				raw == maxText && q.Text != strings.Repeat("🎬", messagetext.Messenger/2) {
				t.Fatal("valid caption rejected or altered")
			}
		}
		for _, suffix := range []string{`null`, `123`, `["x"]`, `"first","text":"second"`} {
			if _, ok := parse([]byte(prefix + `,"text":` + suffix + `}`)); ok {
				t.Fatal("ambiguous caption accepted")
			}
		}
		for _, invalid := range []string{maxText + "x", `\u0000`, ` \t\n`} {
			line := []byte(prefix + `,"text":"` + invalid + `"}`)
			if req, ok := parse(line); !ok || (&personalInbox{}).Handle(t.Context(), req.raw)["error"] != "format" {
				t.Fatal("invalid caption reached connection or upload")
			}
		}
	}
	for _, invalid := range []string{
		album + `,"text":""}` + strings.Repeat(" ", 64<<10),
		strings.Replace(album, `"name":`, `"text":"per-item","name":`, 1) + "}",
		`{"op":"send_voice","account":"10","chat":"20","data":"eA==","text":"x"}`,
		`{"op":"media","account":"10","chat":"20","id":"message","text":"x"}`,
	} {
		if _, ok := parse([]byte(invalid)); ok {
			t.Fatal("caption allowed outside the document or album envelope")
		}
	}
}

type blockedTransport struct{ calls int }

func (t *blockedTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	t.calls++
	return &http.Response{Request: req, StatusCode: 429, Body: http.NoBody, Header: make(http.Header)}, nil
}

func TestLibrarySignInOffline(t *testing.T) {
	transport := &blockedTransport{}
	c := mobileLoginClient(transport)
	a := beginLogin(t.Context(), c.MessengerLite)
	defer a.cancel()
	r, client := a.advance(request{op: "credentials", username: "demo@example.invalid", password: secretField(`"synthetic"`)})
	if client != nil || r["error"] != "rate_limited" || transport.calls != 1 {
		t.Fatalf("expected one blocked request: %v count %d", r, transport.calls)
	}
	for _, url := range []string{"http://graph.facebook.com/graphql", "https://example.invalid/graphql", "https://graph.facebook.com/other"} {
		req, _ := http.NewRequestWithContext(t.Context(), "POST", url, nil)
		if _, err := c.GetHTTP().GetHTTPClient().Do(req); err == nil {
			t.Fatal("unexpected auth redirect")
		}
	}
	if transport.calls != 1 {
		t.Fatal("external auth request escaped")
	}
}

func TestResumeAndRouting(t *testing.T) {
	box := &mockInbox{}
	saved := true
	s := server{ops: operations{
		saved:  func(profile string) (bool, error) { return saved, nil },
		forget: func(profile string) error { saved = false; return nil },
		resume: func(ctx context.Context, p string) (inbox, error) {
			if p != sampleProfile {
				t.Fatal("wrong profile")
			}
			return box, nil
		},
		login: func() loginDriver { t.Fatal("resume invoked login"); return nil },
	}}
	cmd := func(op string) response { return requestServer(t, &s, `{"op":"`+op+`","profile":"`+sampleProfile+`"}`) }
	if cmd("status")["saved"] != true || cmd("start")["error"] != "busy" || cmd("resume")["step"] != "ready" {
		t.Fatal("wrong session state")
	}
	if cmd("forget")["error"] != "busy" {
		t.Fatal("removed active session")
	}
	for _, line := range []string{
		`{"op":"snapshot","limit":40}`,
		`{"op":"snapshot","limit":40,"account":"123","chat":"456"}`,
		`{"op":"history","account":"123","chat":"456","cursor":null,"opening":true}`,
		`{"op":"history","account":"123","chat":"456","cursor":null}`,
		`{"op":"history","account":"123","chat":"456","cursor":null,"refresh":true}`,
		`{"op":"history","account":"123","chat":"456","cursor":"1200"}`,
		`{"op":"info","account":"123","chat":"456","id":"abc"}`,
		`{"op":"send","account":"123","chat":"456","text":"hello","reply_to":null}`,
		`{"op":"send","account":"123","chat":"456","text":"reply","reply_to":"def"}`,
		`{"op":"read","account":"123","chat":"456","id":"abc"}`,
		`{"op":"read","account":"123","chat":"456","id":"abc","single":true}`,
		`{"op":"react","account":"123","chat":"456","id":"abc","emoji":""}`,
		`{"op":"edit","account":"123","chat":"456","id":"abc","text":"hello"}`,
		`{"op":"mute","account":"123","chat":"456","value":false}`,
		`{"op":"mute","account":"123","chat":"456","value":true,"seconds":900}`,
		`{"op":"media","account":"123","chat":"456","id":"abc","attachment_token":"part"}`,
		`{"op":"document","account":"123","chat":"456","name":"a.txt","data":"eA=="}`,
		`{"op":"send_voice","account":"123","chat":"456","data":"eA=="}`,
		`{"op":"restore_history","account":"123","pin":"123456"}`,
	} {
		if requestServer(t, &s, line)["length"] != len(line) {
			t.Fatal("inbox command not routed")
		}
		for _, field := range []string{`"pin":"123456"`, `"code":"123456"`, `"data":"eA=="`, `"other":"extra"`} {
			if _, ok := parse([]byte(strings.TrimSuffix(line, "}") + "," + field + "}")); ok {
				t.Fatal("unexpected or repeated field accepted")
			}
		}
	}
	thread := `{"op":"call_thread","account":"123","chat":"456"`
	for _, line := range []string{thread + "}", thread + `,"id":"` + strings.Repeat("a", 64) + `"}`} {
		if requestServer(t, &s, line)["length"] != len(line) {
			t.Fatal("call thread lookup not routed")
		}
	}
	for _, invalid := range []string{
		`{"op":"call_thread","chat":"456"}`, `{"op":"call_thread","account":"123"}`,
		thread + `,"id":null}`, thread + `,"id":""}`, thread + `,"id":"abc"}`,
		thread + `,"thread_path":"/messages/e2ee/t/42/"}`, thread + `,"text":"no"}`,
	} {
		if _, ok := parse([]byte(invalid)); ok {
			t.Fatal("accepted ambiguous call thread request")
		}
	}
	forward := `{"op":"forward","account":"123","chat":"456","id":"abc","target":"789","text":"a","forward_token":"0123456789abcdef0123456789abcdef","e2ee":true}`
	if requestServer(t, &s, forward)["length"] != len(forward) {
		t.Fatal("forward not routed")
	}
	for _, invalid := range []string{
		strings.Replace(forward, `,"target":"789"`, "", 1),
		strings.Replace(forward, `"e2ee"`, `"unknown"`, 1),
		strings.Replace(forward, `"forward_token"`, `"credentials"`, 1),
	} {
		if _, ok := parse([]byte(invalid)); ok {
			t.Fatal("accepted incomplete forward request")
		}
	}
	var out strings.Builder
	s.serve(strings.NewReader(""), &out)
	if box.closed != 1 || cmd("forget")["ok"] != true || cmd("status")["saved"] != false {
		t.Fatal("EOF cleanup or removal")
	}
}

func TestBridgeRejectsAmbiguousRequests(t *testing.T) {
	if _, ok := parse([]byte(`{"op":"snapshot","Op":"send"}`)); ok {
		t.Fatal("mixed-case collision")
	}
	for _, line := range []string{`{"op":"start"}`, `{"op":"start","profile":"../a"}`, `{"op":"start","simulation":true}`, `{"op":"hello","op":"close"}`, `{"op":"resume","profile":"` + sampleProfile + `","simulation":true}`, `{"op":"code","code":12}`, `{"op":"send","password":"x"}`, `{"op":"hello"} {}`} {
		if _, ok := parse([]byte(line)); ok {
			t.Fatal("unsafe request accepted")
		}
	}
	for _, line := range []string{
		`{"op":"snapshot","limit":10,"account":"123"}`,
		`{"op":"snapshot","limit":1.5}`,
		`{"op":"restore_history","account":"123","chat":"456","pin":"123456"}`,
		`{"op":"restore_history","account":"123","pin":123456}`,
		`{"op":"history","account":"123","chat":"456","refresh":"true"}`,
		`{"op":"history","account":"123","chat":"456","opening":"true"}`,
		`{"op":"history","account":"123","chat":"456","opening":null}`,
		`{"op":"history","account":"123","chat":"456","opening":true,"refresh":true}`,
		`{"op":"history","account":"123","chat":"456","cursor":null,"opening":true,"refresh":true}`,
		`{"op":"history","account":"123","chat":"456","opening":true,"opening":true}`,
		`{"op":"read","account":"123","chat":"456","id":"abc","opening":true}`,
		`{"op":"react","account":"123","chat":"456","id":"abc","emoji":null}`,
		`{"op":"read","account":"123","chat":"456","id":null}`,
		`{"op":"mute","account":"123","chat":"456","value":0}`,
		`{"op":"mute","account":"123","chat":"456","value":true,"seconds":-1}`,
		`{"op":"mute","account":"123","chat":"456","value":true,"seconds":777}`,
		`{"op":"read","account":"123","chat":"456","seconds":900}`,
		`{"op":"document","account":"123","chat":"456","data":"eA=="}`,
		`{"op":"send_voice","account":"123","chat":"456","data":[1,2]}`,
	} {
		if _, ok := parse([]byte(line)); ok {
			t.Fatal("accepted malformed inbox operation")
		}
	}
	// parse checks the encoded frame. The decoded UTF-16 length is checked
	// by dispatch, after the operation is decoded.
	data := strings.Repeat("x", messagetext.FrameLimit("send", messagetext.Messenger))
	if _, ok := parse([]byte(`{"op":"send","account":"123","chat":"456","text":"` + data + `"}`)); ok {
		t.Fatal("oversized text frame")
	}
	if _, ok := parse([]byte(`{"op":"document","account":"123","chat":"456","name":"a.txt","data":"` + data + `"}`)); !ok {
		t.Fatal("rejected media frame")
	}
}

func TestAttachmentTransfers(t *testing.T) {
	const id = "0123456789abcdef0123456789abcdef"
	const media = `{"op":"media","account":"123","chat":"456","id":"abc"`
	const document = `{"op":"document","account":"123","chat":"456","name":"video.mp4"`
	const forward = `{"op":"forward","account":"123","chat":"456","id":"abc","target":"789","text":"","forward_token":"0123456789abcdef0123456789abcdef","e2ee":true`
	const field = `,"transfer":"` + id + `"`
	const voice = `{"op":"send_voice","account":"123","chat":"456"`
	for _, line := range []string{media + field + "}", media + `,"attachment_token":"part"` + field + "}", document + field + "}", forward + field + "}",
		voice + field + "}", voice + `,"media_kind":"audio"` + field + "}"} {
		if q, ok := parse([]byte(line)); !ok || !q.fileTransfer || string(q.raw) != line {
			t.Fatal("transfer was not routed")
		}
	}
	for _, line := range []string{
		media + `,"transfer":null}`, media + `,"transfer":"../payload"}`, media + `,"transfer":"` + strings.ToUpper(id) + `"}`,
		media + field + field + "}", document + field + `,"data":"eA=="}`, document + `,"transfer":""}`,
		forward + field + `,"data":"eA=="}`, strings.Replace(forward, `,"target":"789"`, "", 1) + field + "}",
		`{"op":"send_voice","account":"123","chat":"456","data":"eA=="` + field + "}",
		`{"op":"info","account":"123","chat":"456","id":"abc"` + field + "}",
		strings.Replace(document, "video.mp4", strings.Repeat("x", messagetext.FrameLimit("document", messagetext.Messenger)), 1) + field + "}",
	} {
		if _, ok := parse([]byte(line)); ok {
			t.Fatal("accepted ambiguous or invalid transfer")
		}
	}
}

func TestMessengerMediaKind(t *testing.T) {
	const audio = `"media_kind":"audio","op":"send_voice","account":"123","chat":"456","data":"eA=="`
	if _, ok := parse([]byte("{" + audio + "}")); !ok {
		t.Fatal("audio metadata before op rejected")
	}
	for _, invalid := range []string{
		audio + `,"name":"track.ogg"`, audio + `,"text":"caption"`, audio + `,"seconds":5`,
		audio + `,"media_kind":"audio"`, strings.Replace(audio, `"audio"`, `"voice"`, 1),
		strings.Replace(audio, `"send_voice"`, `"document","name":"track.ogg"`, 1),
	} {
		if _, ok := parse([]byte("{" + invalid + "}")); ok {
			t.Fatal("invalid audio command accepted")
		}
	}
	const command = `{"op":"document","account":"123","chat":"456","name":"video.mp4"`
	for _, field := range []string{`,"transfer":"0123456789abcdef0123456789abcdef"`, `,"data":"eA=="`} {
		for _, kind := range []string{"", `,"media_kind":"document"`, `,"media_kind":"image"`, `,"media_kind":"video"`} {
			raw := command + field + kind + "}"
			if q, ok := parse([]byte(raw)); !ok || string(q.raw) != raw {
				t.Fatal("lost file presentation", kind)
			}
		}
		for _, kind := range []string{`null`, `""`, `"photo"`, `"voice"`, `true`, `"video","media_kind":"image"`} {
			if _, ok := parse([]byte(command + field + `,"media_kind":` + kind + "}")); ok {
				t.Fatal("ambiguous media kind", kind)
			}
		}
	}
	for _, raw := range []string{
		`{"op":"send_voice","account":"123","chat":"456","data":"eA==","media_kind":"document"}`,
		`{"op":"media","account":"123","chat":"456","id":"7","media_kind":"video"}`,
		command + `,"media_kind":"image","data":"eA==","transfer":"0123456789abcdef0123456789abcdef"}`,
	} {
		if _, ok := parse([]byte(raw)); ok {
			t.Fatal("unexpected media kind or second input")
		}
	}
}
