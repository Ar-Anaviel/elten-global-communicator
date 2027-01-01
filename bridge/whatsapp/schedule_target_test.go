package main

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
)

func TestScheduleTargetIsIndependentOfPageAndSelection(t *testing.T) {
	for _, group := range []bool{false, true} {
		s, target, _, _ := deleteFixture(t, group)
		target.Title = "Próba"
		active := s.book.ensure(parseAddress("456@lid"), target.Time+1)
		page := s.book.snapshot(s.account, 1, active.ID)
		if rows := page["items"].([]summary); len(rows) != 1 || rows[0].ID != active.ID {
			t.Fatal("target should be outside the page")
		}
		s.book.reactionQueue = []reactionRef{{chat: active.ID}}
		s.storageFailed.Store(true)
		srv := server{active: s}
		wire := fmt.Sprintf(`{"op":"schedule_target","account":"%s","chat":"%s"}`, s.account, target.ID)
		req, ok := parseRequest([]byte(wire))
		want := response{"ok": true, "account": s.account, "chat": target.ID, "title": target.Title, "group": group}
		if got := srv.execute(req); !ok || !reflect.DeepEqual(got, want) {
			t.Fatal(got)
		}
		if s.book.typing.active != active.ID || len(s.book.reactionQueue) != 1 || !s.storageFailed.Load() || s.snapshotReady {
			t.Fatal("lookup consumed inbox state")
		}
		for _, extra := range []string{`"value":null`, `"chat":"456@lid"`, `"text":""`, `"Account":"x"`} {
			if _, valid := parseRequest([]byte(wire[:len(wire)-1] + "," + extra + "}")); valid {
				t.Fatal("extra field accepted", extra)
			}
		}
		other := req
		other.Account = strings.Repeat("a", 32)
		if srv.execute(other)["error"] != "unavailable" {
			t.Fatal("different account")
		}
		other = req
		other.Chat = "999@lid"
		if srv.execute(other)["error"] != "unavailable" {
			t.Fatal("unknown thread")
		}
		for _, field := range []*bool{&target.ReadOnly, &target.archived, &target.disappearing, &target.privateHistory} {
			*field = true
			if got := srv.execute(req); got["error"] != "unavailable" {
				t.Fatal(got)
			}
			*field = false
		}
		locked := target.chat
		if !group {
			locked = parseAddress("111@lid")
			s.book.link(target.chat, locked)
		}
		s.book.locked[locked] = true
		if got := srv.execute(req); got["error"] != "unavailable" {
			t.Fatal(got)
		}
	}
}
