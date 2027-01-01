package main

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"egc.local/messenger/libhermes"
)

type fakeRecipientClient struct {
	account, query string
	tries          int
	sendError      error
}

func (f *fakeRecipientClient) Owner() string { return f.account }
func (f *fakeRecipientClient) Recipients(_ context.Context, query string) ([]libhermes.Recipient, error) {
	f.query = query
	return []libhermes.Recipient{{ID: "44444444", Name: "Anna", Detail: "Warszawa"}}, nil
}
func (f *fakeRecipientClient) StartChat(_ context.Context, self string, person libhermes.Recipient, text string) (string, error) {
	f.tries++
	if self != "10" || person.ID != "44444444" || text != "Cześć!" {
		return "", errors.New("wrong recipient or text")
	}
	return "mid.example", f.sendError
}

func TestRecipientProtocol(t *testing.T) {
	for _, line := range []string{
		`{"op":"contacts","account":"10","query":""}`,
		`{"op":"start_chat","account":"10","recipient":"` + strings.Repeat("a", 64) + `","text":"Cześć!"}`,
	} {
		if req, ok := parse([]byte(line)); !ok || string(req.raw) != line {
			t.Fatal("valid request rejected")
		}
	}
	for _, line := range []string{
		`{"op":"contacts","account":"10"}`,
		`{"op":"contacts","account":"10","query":"","query":"anna"}`,
		`{"op":"start_chat","account":"10","chat":"44444444","text":"X"}`,
		`{"op":"start_chat","account":"10","recipient":"A","text":"X","chat":"44444444"}`,
	} {
		if _, ok := parse([]byte(line)); ok {
			t.Fatal("accepted invalid request")
		}
	}
}

func choosePerson(t *testing.T, f *fakeRecipientClient, list *recipientList) inboxCommand {
	t.Helper()
	query := " Anna "
	list.take()
	result := list.search(t.Context(), f, &inboxCommand{Account: "10", Query: &query})
	raw, err := json.Marshal(result)
	if err != nil || strings.Contains(string(raw), `"44444444"`) || f.query != "Anna" {
		t.Fatal("unexpected recipient fields")
	}
	row := result["items"].([]response)[0]
	token := row["recipient"].(string)
	if !validToken.MatchString(token) || row["title"] != "Anna" || row["detail"] != "Warszawa" || row["chat"] != nil || row["chat_unavailable"] != nil {
		t.Fatal("result lacks a token or a user-readable label")
	}
	return inboxCommand{Account: "10", Recipient: token, Text: "Cześć!"}
}

func TestRecipientOneShot(t *testing.T) {
	for sendError, reason := range map[error]string{
		nil: "", libhermes.ErrEncryption: "encryption", libhermes.ErrAccount: "unavailable",
		context.DeadlineExceeded: "uncertain", errors.New("transport"): "uncertain",
	} {
		f := &fakeRecipientClient{account: "10", sendError: sendError}
		var list recipientList
		q := choosePerson(t, f, &list)
		result := list.take().start(t.Context(), f, &q)
		if reason == "" {
			if result["chat"] != "44444444" || result["id"] != "mid.example" || result["ok"] != true {
				t.Fatal("missing chat or message ID")
			}
		} else if result["error"] != reason {
			t.Fatalf("want %s, got %v", reason, result)
		}
		if list.take().start(t.Context(), f, &q)["error"] != "unavailable" || f.tries != 1 {
			t.Fatal("token reused after an attempt")
		}
	}
}

func TestRecipientStaleAndInvalid(t *testing.T) {
	for _, change := range []string{"account", "owner", "expired", "replaced", "raw", "blank", "long"} {
		f := &fakeRecipientClient{account: "10"}
		var list recipientList
		q := choosePerson(t, f, &list)
		switch change {
		case "account":
			q.Account = "11"
		case "owner":
			f.account = "11"
		case "expired":
			list.expires = time.Now().Add(-time.Second)
		case "replaced":
			choosePerson(t, f, &list)
		case "raw":
			q.Recipient = "44444444"
		case "blank":
			q.Text = " \n"
		case "long":
			q.Text = strings.Repeat("ł", 20_001)
		}
		if list.take().start(t.Context(), f, &q)["ok"] != false || f.tries != 0 {
			t.Fatalf("unsafe attempt for %s", change)
		}
	}
	f := &fakeRecipientClient{account: "10"}
	var list recipientList
	for _, query := range []string{"a\nb", strings.Repeat("ł", 121)} {
		if list.search(t.Context(), f, &inboxCommand{Account: "10", Query: &query})["error"] != "format" || f.query != "" {
			t.Fatal("unvalidated search")
		}
	}
}

func TestLongFirstMessageFrame(t *testing.T) {
	f := &fakeRecipientClient{account: "10"}
	var list recipientList
	q := choosePerson(t, f, &list)
	q.Text = strings.Repeat("🥨", 10_000)
	line := []byte("{\"op\":\"start_chat\",\"account\":\"10\",\"recipient\":\"" + q.Recipient +
		"\",\"text\":\"" + strings.Repeat("\\ud83e\\udd68", 10_000) + "\"}")
	if _, ok := parse(line); !ok {
		t.Fatal("UTF-16 JSON text frame rejected")
	}
	list.take().start(t.Context(), f, &q)
	if f.tries != 1 {
		t.Fatal("valid first message refused")
	}
	q = choosePerson(t, f, &list)
	q.Text = strings.Repeat("🥨", 10_000) + "a"
	if list.take().start(t.Context(), f, &q)["error"] != "format" || f.tries != 1 {
		t.Fatal("oversized first message accepted")
	}
}
