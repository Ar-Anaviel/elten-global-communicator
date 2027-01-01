package main

import (
	"errors"
	"reflect"
	"testing"
	"time"

	"egc.local/messenger/libhermes"
)

func TestReadReasonProtocol(t *testing.T) {
	q := inboxCommand{Op: "read", Account: "10", Chat: "20", ID: "selected"}
	check := func(got, want response) {
		t.Helper()
		if !reflect.DeepEqual(got, want) {
			t.Fatal(got, want)
		}
	}
	check(q.readResponse(0, "", nil), response{"ok": true, "unread": 0, "id": q.ID})
	check(q.readResponse(1, "same_second", nil), response{"ok": true, "unread": 1, "id": q.ID, "read_reason": "same_second"})
	check(q.readResponse(0, "last_changed", libhermes.ErrAccount),
		response{"ok": false, "error": "unavailable", "read_reason": "last_changed"})
	err := errors.New("private transport details")
	check(q.readResponse(0, "read_transport", err),
		response{"ok": false, "error": "uncertain", "read_reason": "read_transport"})
	q.Single = true
	check(q.readResponse(0, "read_transport", err),
		response{"ok": false, "error": "unavailable", "read_reason": "read_transport"})
	check(q.readResponse(0, "", nil), response{"ok": true, "unread": 0})
	c := &testInboxConnection{owner: "11"}
	check(withConnection(t.Context(), c, &q, time.Now(), nil, nil),
		response{"ok": false, "error": "unavailable", "read_reason": "account_changed"})
	q.Op = "send"
	check(withConnection(t.Context(), c, &q, time.Now(), nil, nil), failure("unavailable"))
}
