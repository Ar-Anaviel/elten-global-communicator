package main

import (
	"encoding/json"
	"testing"
	"time"
)

func TestScheduleTargetIsOnlyALocalLookup(t *testing.T) {
	const wire = `{"op":"schedule_target","account":"10","chat":"20"}`
	req, ok := parse([]byte(wire))
	var q inboxCommand
	if !ok || json.Unmarshal(req.raw, &q) != nil || q.Op != "schedule_target" || q.Account != "10" || q.Chat != "20" {
		t.Fatal("invalid lookup")
	}
	for _, invalid := range []string{
		`{"op":"schedule_target","account":"10"}`, `{"op":"schedule_target","chat":"20"}`,
		`{"op":"schedule_target","account":"10","chat":null}`,
		wire[:len(wire)-1] + `,"id":"m"}`, wire[:len(wire)-1] + `,"chat":"30"}`,
		wire[:len(wire)-1] + `,"limit":1}`, wire[:len(wire)-1] + `,"text":""}`,
	} {
		if _, ok := parse([]byte(invalid)); ok {
			t.Fatal("unexpected fields accepted")
		}
	}
	c := &testInboxConnection{owner: "10"}
	if got := withConnection(t.Context(), c, &q, time.Now(), nil, func() response { return response{"ok": true} }); got["ok"] != true {
		t.Fatal(got)
	}
	c.owner = "11"
	if got := withConnection(t.Context(), c, &q, time.Now(), nil, nil); got["error"] != "unavailable" {
		t.Fatal(got)
	}
}
