// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func callFixture(t *testing.T) (*Core, events.FBCallEvent) {
	t.Helper()
	c := rowFixture(t)
	c.cli = &messagix.Client{}
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	jid := waTypes.NewJID("20", waTypes.MessengerServer)
	return c, events.FBCallEvent{
		ID: "private-token", Actor: jid, Chat: jid, Timestamp: time.Now().Add(-time.Second),
		EventType: callStarted, CallType: "video", ServerInfoData: "private-data",
	}
}

func TestEGKCallMuteIsOnlySentWhenKnownAndCurrent(t *testing.T) {
	now := time.Now()
	for _, until := range []int64{0, now.UnixMilli(), -1, now.UnixMilli() + 1} {
		c, start := callFixture(t)
		c.store.SetThreadMute("20", until)
		var got []CallEvent
		c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
		c.forwardCall(&start, now)
		end := start
		end.ParentID, end.ID, end.EventType = start.ID, "terminal", callMissed
		c.forwardCall(&end, now)
		if len(got) != 2 || got[1].State != callMissed || !got[1].Video {
			t.Fatal("muted video call missing from history")
		}
		for _, frame := range got {
			raw, err := json.Marshal(frame)
			want := until == -1 || until > now.UnixMilli()
			if err != nil || frame.Muted != want || strings.Contains(string(raw), `"muted"`) != want {
				t.Fatal("incorrect mute metadata")
			}
		}
	}
}

func TestEGKCallDurationAfterAnswerOnAnotherDevice(t *testing.T) {
	c, start := callFixture(t)
	start.CallType = "voice"
	var got []CallEvent
	c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
	c.forwardCall(&start, start.Timestamp)
	if len(got) != 1 || !got[0].Voice || got[0].Duration != 0 {
		t.Fatal("voice invitation missing")
	}
	end := start
	end.ParentID, end.ID, end.EventType = start.ID, "second", "answered"
	end.Actor.User, end.Timestamp = "10", start.Timestamp.Add(10*time.Second)
	c.forwardCall(&end, end.Timestamp)
	end.EventType, end.Timestamp = callEnded, end.Timestamp.Add(time.Hour)
	end.Duration = time.Hour
	c.forwardCall(&end, end.Timestamp)
	c.forwardCall(&end, end.Timestamp)
	end.EventType = callMissed
	c.forwardCall(&end, end.Timestamp)
	if len(got) != 3 || got[1].Voice || got[1].State != "answered" || got[1].Duration != 0 ||
		got[2].State != "answered" || got[2].Duration != 3600 || got[2].ID != got[0].ID ||
		got[2].Voice || got[2].Time != end.Timestamp.Unix() {
		t.Fatalf("bad device handoff or lost duration: %+v", got)
	}
}

func TestEGKMessengerMissedWithoutStart(t *testing.T) {
	c, start := callFixture(t)
	start.CallType = "voice"
	c.store.SetThreadMute("20", -1)
	var got []CallEvent
	c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
	end := start
	end.ParentID, end.ID, end.EventType = start.ID, "second", callMissed
	end.Duration = 14 * time.Second
	for _, invalid := range []func(*events.FBCallEvent){
		func(e *events.FBCallEvent) { e.Actor.User = "10" },
		func(e *events.FBCallEvent) { e.Timestamp = e.Timestamp.Add(-25 * time.Hour) },
		func(e *events.FBCallEvent) { e.CallType = "unknown" },
		func(e *events.FBCallEvent) { e.ParentID = "" },
		func(e *events.FBCallEvent) { e.Actor.User = "60" },
		func(e *events.FBCallEvent) { e.Chat.User, e.Actor.User = "30", "30" },
	} {
		bad := end
		bad.ParentID = "unused"
		invalid(&bad)
		c.forwardCall(&bad, start.Timestamp)
	}
	c.forwardCall(&end, start.Timestamp.Add(90*time.Second))
	c.forwardCall(&end, start.Timestamp.Add(90*time.Second))
	c.forwardCall(&start, start.Timestamp)
	if len(got) != 1 || got[0].State != callMissed || !got[0].Muted || got[0].Voice ||
		got[0].Duration != 0 || got[0].Video {
		t.Fatalf("unexpected missed-call event: %+v", got)
	}
}

func TestEGKMessengerEndedAndMissedOrder(t *testing.T) {
	for _, duration := range []time.Duration{0, time.Minute, -time.Second, 25 * time.Hour} {
		c, start := callFixture(t)
		var got []CallEvent
		c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
		c.forwardCall(&start, start.Timestamp)
		end := start
		end.ParentID, end.ID, end.EventType = start.ID, "other", callEnded
		end.Timestamp = start.Timestamp.Add(time.Minute)
		end.Duration = duration
		c.forwardCall(&end, end.Timestamp)
		end.EventType = callMissed
		c.forwardCall(&end, end.Timestamp)
		c.forwardCall(&end, end.Timestamp)
		if duration == time.Minute {
			if len(got) != 2 || got[1].Duration != 60 || got[1].State != callEnded {
				t.Fatal("successful call was reclassified as missed")
			}
		} else if len(got) != 3 || got[1].Duration != 0 || got[2].State != callMissed || got[2].Duration != 0 {
			t.Fatalf("missed after end: %+v", got)
		}
	}
}

func TestEGKMessengerCallCardSummary(t *testing.T) {
	c := rowFixture(t)
	c.store.SetThreadType("20", table.ONE_TO_ONE)
	row := c.store.GetMessage("two")
	row.Text = "Audio call"
	card := &apiCall{Outcome: callEnded, DurationText: "9 min"}
	row.Attachments = []storedAttachment{{apiAttachment: apiAttachment{
		ID: "cl.1", Kind: kindCall, Call: card, Title: row.Text, URL: "private-web-link",
	}}}
	if err := c.store.PutMessage(row); err != nil {
		t.Fatal(err)
	}
	rows, _ := c.RowList(40)
	fields, _, _, err := c.MessageDetails("20", "two")
	if err != nil || len(rows) == 0 {
		t.Fatal("missing call or chat")
	}
	for _, entry := range []Fields{fields, rows[0]} {
		data, err := json.Marshal(entry)
		call, ok := entry["call"].(Fields)
		if !ok || call["state"] != callEnded || call["video"] != false || call["duration_text"] != "9 min" ||
			entry["attachment"] == true || entry["can_react"] == true || entry["forwardable"] == true ||
			err != nil || strings.Contains(string(data), "private-web-link") {
			t.Errorf("unexpected call summary: %+v", entry)
		}
	}
	card.Duration = 123
	item := row.toAPI(c.selfID(), nil)
	if item.callCard()["duration"] != 123 || item.callCard()["duration_text"] != nil {
		t.Fatal("precise duration was ignored")
	}
	card.Outcome, card.IsVideo = callMissed, true
	if missed := item.callCard(); missed["duration"] != nil || missed["duration_text"] != nil || missed["video"] != true {
		t.Fatal("missed video call has a duration")
	}
	item.IsUnsent = true
	if item.callCard() != nil {
		t.Fatal("withdrawn content in call summary")
	}
	item.IsUnsent = false
	item.Attachments = append(item.Attachments, apiAttachment{Kind: kindFile})
	if item.callCard() != nil {
		t.Fatal("call dominated a mixed attachment")
	}
}

func TestEGKCallStream(t *testing.T) {
	for _, outcome := range []string{"answered", "declined", callEnded, callMissed} {
		t.Run(outcome, func(t *testing.T) {
			c, start := callFixture(t)
			c.store.SetThreadFBKey("20", "881")
			c.store.SetThreadName("20", "Anna\n\u202e Kowalska")
			var got []CallEvent
			c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
			start.Actor.Device = 2
			c.handleWAEvent(&start)
			c.handleWAEvent(&start)
			end := start
			end.ParentID, end.ID, end.EventType = start.ID, "other-token", outcome
			end.Actor.User, end.CallType, end.Timestamp = "10", "", time.Now()
			c.handleWAEvent(&end)
			c.handleWAEvent(&end)
			c.handleWAEvent(&start)
			if len(got) != 2 || len(got[0].ID) != 64 {
				t.Fatalf("unexpected call sequence: %+v", got)
			}
			want := CallEvent{
				Event: "call", ID: got[0].ID, Chat: "20", Name: "Anna Kowalska",
				State: "incoming", Video: true, Time: start.Timestamp.Unix(), ThreadPath: "/messages/e2ee/t/881/",
				Voice: true, Rejectable: true,
			}
			if got[0] != want {
				t.Fatalf("wrong invite: %+v", got[0])
			}
			want.State, want.Time = outcome, end.Timestamp.Unix()
			want.Voice, want.Rejectable = false, false
			if got[1] != want {
				t.Fatalf("wrong finish: %+v", got[1])
			}
			data, err := json.Marshal(got)
			if err != nil || strings.Contains(string(data), "private-") || strings.Contains(string(data), "@msgr") {
				t.Fatal("private call data escaped")
			}
		})
	}
}

func TestEGKCallFiltersAndLifetime(t *testing.T) {
	c, start := callFixture(t)
	got := 0
	c.handleWAEvent(&start)
	c.SetCallHandler(func(CallEvent) { got++ })
	c.store.SetThreadType("90", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	for _, alter := range []func(*events.FBCallEvent){
		func(e *events.FBCallEvent) { e.Actor.User = "10" },
		func(e *events.FBCallEvent) { e.Actor.User = "30" },
		func(e *events.FBCallEvent) { e.Actor.Server = waTypes.DefaultUserServer },
		func(e *events.FBCallEvent) { e.Chat.Server = waTypes.GroupServer },
		func(e *events.FBCallEvent) { e.Chat.User, e.Actor.User = "90", "90" },
		func(e *events.FBCallEvent) { e.Chat.User, e.Actor.User = "45", "45" },
		func(e *events.FBCallEvent) { e.ID = strings.Repeat("X", 257) },
		func(e *events.FBCallEvent) { e.ParentID = "another" },
		func(e *events.FBCallEvent) { e.ID = "" },
		func(e *events.FBCallEvent) { e.Timestamp = time.Now().Add(-time.Minute) },
		func(e *events.FBCallEvent) { e.Timestamp = time.Now().Add(time.Minute) },
		func(e *events.FBCallEvent) { e.CallType = "other" },
		func(e *events.FBCallEvent) { e.EventType = "other" },
		func(e *events.FBCallEvent) { e.EventType = "missed" },
	} {
		bad := start
		alter(&bad)
		c.handleWAEvent(&bad)
	}
	if got != 0 {
		t.Fatal("unrelated invitation")
	}
	c.handleWAEvent(&start)
	end := start
	end.EventType, end.ParentID = callEnded, "unrelated"
	c.handleWAEvent(&end)
	end.ParentID, end.Timestamp = start.ID, start.Timestamp.Add(-time.Second)
	c.handleWAEvent(&end)
	end.Timestamp, end.Chat.User, end.Actor.User = time.Now(), "30", "30"
	c.handleWAEvent(&end)
	start.ID = "unrelated"
	c.handleWAEvent(&start)
	start.ID = "later"
	c.invalidated.Store(true)
	c.handleWAEvent(&start)
	c.invalidated.Store(false)
	c.SetCallHandler(nil)
	c.handleWAEvent(&start)
	if got != 1 {
		t.Fatalf("unrelated finish, late invite or stale session: %d", got)
	}
}

func TestEGKGroupCallAndWebMapping(t *testing.T) {
	c, start := callFixture(t)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	start.Chat.Server, start.Actor.User, start.CallType = waTypes.GroupServer, "30", "voice"
	var got CallEvent
	c.SetCallHandler(func(e CallEvent) { got = e })
	c.handleWAEvent(&start)
	if got.Video || got.Voice || got.Chat != "20" || got.ThreadPath != "" {
		t.Fatalf("invalid group invite or guessed browser route: %+v", got)
	}
	for _, key := range []string{"0", "-1", "abc", "23/?token", "1/../12", "0002", "99999999999999999999"} {
		c.store.SetThreadFBKey("20", key)
		if c.callThreadPath("20") != "" {
			t.Fatal("unsafe web key")
		}
	}
	c.store.SetThreadFBKey("20", "99")
	c.store.Set(kvThreadMap+"99", "30")
	if c.callThreadPath("20") != "" {
		t.Fatal("conflicting web key")
	}
	c.store.SetThreadFBKey("20", "")
	c.store.Set(kvWebID+"20", "88")
	if c.callThreadPath("20") != "" {
		t.Fatal("one way alias")
	}
	c.store.Set(kvWebMap+"88", "20")
	if c.callThreadPath("20") != "/messages/e2ee/t/88/" {
		t.Fatal("reciprocal alias")
	}
}

func TestEGKCallThreadLookup(t *testing.T) {
	c, start := callFixture(t)
	want := func(account, chat, id, path string, group bool) {
		t.Helper()
		if got, isGroup := c.CallThread(account, chat, id); got != path || isGroup != group {
			t.Fatalf("got %q group %t, want %q group %t", got, isGroup, path, group)
		}
	}
	var ring CallEvent
	c.SetCallHandler(func(e CallEvent) { ring = e })
	c.handleWAEvent(&start)
	if ring.State != "incoming" || ring.ThreadPath != "" {
		t.Fatal("unexpected invitation")
	}
	id := ring.ID
	want("10", "20", "", "", false)
	want("10", "20", id, "", false)
	c.store.SetThreadFBKey("20", "881")
	want("11", "20", "", "", false)
	want("10", "20", "unrelated", "", false)
	want("10", "20", id, "/messages/e2ee/t/881/", false)
	want("10", "20", "", "/messages/e2ee/t/881/", false)
	c.store.EnsureParticipant("20", "30")
	want("10", "20", id, "", false)
	c.store.RemoveParticipant("20", "30")
	c.store.SetThreadFBKey("90", "881")
	want("10", "20", "", "", false)
	c.store.SetThreadFBKey("90", "")
	want("10", "20", id, "/messages/e2ee/t/881/", false)
	c.store.Set(kvWebMap+"881", "42")
	want("10", "20", "", "", false)
	c.store.Delete(kvWebMap + "881")
	c.store.SetThreadFBKey("20", "882")
	want("10", "20", id, "", false)
	want("10", "20", "", "/messages/e2ee/t/882/", false)
	c.store.SetThreadFBKey("20", "881")
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
	want("10", "20", id, "", false)
	want("10", "20", "", "/messages/e2ee/t/881/", true)
	c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
	c.store.SetThreadFolder("20", folderRequests)
	want("10", "20", id, "", false)
	c.store.SetThreadFolder("20", folderInbox)
	for _, key := range []string{"10", "21"} {
		c.store.EnsureThread(key, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
		c.store.SetThreadFBKey(key, "997")
	}
	want("10", "10", "", "", false)
	want("10", "21", id, "", false)
	c.store.SetThreadType("21", table.ONE_TO_ONE)
	want("10", "21", "", "", false)
	r := c.calls.seen[id]
	r.start = time.Now().Add(-time.Minute)
	c.calls.seen[id] = r
	want("10", "20", id, "", false)
	c.invalidated.Store(true)
	want("10", "20", "", "", false)
}

func TestEGKOtherParticipantsCannotAnswerOrDeclineForMe(t *testing.T) {
	for _, action := range []string{"answered", "declined"} {
		t.Run(action, func(t *testing.T) {
			c, start := callFixture(t)
			c.store.SetThreadType("20", table.ENCRYPTED_OVER_WA_GROUP)
			c.store.SetThreadFBKey("20", "881")
			start.Chat.Server, start.Actor.User = waTypes.GroupServer, "30"
			var got []CallEvent
			c.SetCallHandler(func(e CallEvent) { got = append(got, e) })
			end := start
			end.ParentID, end.ID, end.EventType = start.ID, "terminal", action
			end.Actor.User = "40"
			c.handleWAEvent(&end)
			c.handleWAEvent(&start)
			c.handleWAEvent(&end)
			if len(got) != 1 || got[0].State != "incoming" {
				t.Fatal("another participant ended our own invitation")
			}
			id := got[0].ID
			if path, group := c.CallThread("10", "20", id); path != "/messages/e2ee/t/881/" || !group {
				t.Fatal("cannot resolve group thread")
			}
			end.Actor.User = "10"
			c.handleWAEvent(&end)
			if len(got) != 2 || got[1].State != action {
				t.Fatal("own device did not dismiss invitation")
			}
			if path, _ := c.CallThread("10", "20", id); path != "" {
				t.Fatal("stale invitation can still open a browser")
			}
			if path, group := c.CallThread("10", "20", ""); path == "" || !group {
				t.Fatal("completed invitation blocked a new outgoing lookup")
			}
		})
	}
}
