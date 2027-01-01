package main

import (
	"encoding/json"
	"testing"

	"egc.local/messenger/libhermes"
)

func TestMessengerPollIsSeparateFromLoginPolling(t *testing.T) {
	prefix := `{"op":"send_poll","account":"10","chat":"50","text":"Dokąd?"`
	valid := prefix + `,"options":["Łódź","Kraków"]}`
	if req, ok := parse([]byte(valid)); !ok || string(req.raw) != valid || req.op != "send_poll" {
		t.Fatal("valid poll")
	}
	if req, ok := parse([]byte(`{"op":"poll"}`)); !ok || req.raw != nil {
		t.Fatal("login poll routed to the inbox")
	}
	for _, extra := range []string{`}`, `,"options":null}`, `,"options":"yes"}`, `,"options":[],"pin":"123456"}`,
		`,"options":[],"e2ee":false}`, `,"options":[],"options":[]}`, `,"options":[],"reply_to":"m"}`} {
		if _, ok := parse([]byte(prefix + extra)); ok {
			t.Fatal("accepted incorrect poll fields")
		}
	}
	// Malformed values must fail before touching a session or waiting for it.
	p := personalInbox{}
	for _, options := range []string{`["a","A"]`, `["a",null]`, `["a",2]`, `["a",{}]`, `[]`} {
		if got := p.Handle(t.Context(), []byte(prefix+`,"options":`+options+`}`)); got["error"] != "format" {
			t.Fatal("accepted malformed answers")
		}
	}
}

func TestMessengerReactionCommands(t *testing.T) {
	ctx := t.Context()
	db, err := memorySQL(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	keys, err := memorySQL(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer keys.Close()
	core, err := libhermes.Embedded(ctx, db, keys)
	if err != nil {
		t.Fatal(err)
	}
	p := personalInbox{engine: core}
	check := func(body, want string) {
		t.Helper()
		var q inboxCommand
		if err := json.Unmarshal([]byte(body), &q); err != nil {
			t.Fatal(err)
		}
		if got := p.chat(ctx, &q); got["error"] != want || got["ok"] != false {
			t.Errorf("%s: got %v, want %s", body, got, want)
		}
	}
	// Accepted choices reach the target check. The empty store has no target.
	for _, emoji := range []string{"❤️", "❤", "😆", "😮", "😢", "😡", "👍", "👎", "😂", "🙏", ""} {
		check(`{"op":"react","chat":"20","id":"one","emoji":"`+emoji+`"}`, "unavailable")
	}
	for _, body := range []string{
		`{"op":"react"}`, `{"op":"react","emoji":null}`, `{"op":"react","emoji":"👍👍"}`,
		`{"op":"react","emoji":"🔥"}`, `{"op":"react","emoji":" "}`, `{"op":"react","emoji":"text"}`,
	} {
		check(body, "format")
	}
	var count int
	if err := db.QueryRow("SELECT (SELECT count(*) FROM messages) + (SELECT count(*) FROM reactions)").Scan(&count); err != nil || count != 0 {
		t.Fatal("invalid command changed the inbox", count, err)
	}
}
