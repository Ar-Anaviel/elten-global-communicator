package main

import (
	"context"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type presenceStub struct {
	states        []types.Presence
	subscriptions []types.JID
	subscribe     func(types.JID) error
	start         func()
}

func (c *presenceStub) SendPresence(_ context.Context, state types.Presence) error {
	c.states = append(c.states, state)
	if c.start != nil && state == types.PresenceAvailable {
		c.start()
	}
	return nil
}

func (c *presenceStub) SubscribePresence(_ context.Context, peer types.JID) error {
	c.subscriptions = append(c.subscriptions, peer)
	if c.subscribe != nil {
		return c.subscribe(peer)
	}
	return nil
}

func presenceFixture(t *testing.T) (*session, *presenceStub, request, types.JID, types.JID) {
	t.Helper()
	s, _, _, _ := deleteFixture(t, false)
	pn, lid := parseAddress("12025550144@s.whatsapp.net"), parseAddress("2200@lid")
	s.book.link(pn, lid)
	thread := s.book.ensure(pn, 1)
	return s, new(presenceStub), request{Op: "presence", Account: s.account, Chat: thread.ID, Value: new(true)}, pn, lid
}

func TestPresenceEligibilityOnAndOffPage(t *testing.T) {
	s, _, r, pn, lid := presenceFixture(t)
	thread := s.book.chats[r.Chat]
	thread.Title = "Próba"
	check := func(want bool) {
		t.Helper()
		page := s.execute(t.Context(), request{Op: "snapshot", Limit: 10})
		found := false
		for _, row := range page["items"].([]summary) {
			if row.ID == r.Chat {
				found = true
				if row.CanObserve != want {
					t.Fatalf("snapshot: can_observe = %v, want %v", row.CanObserve, want)
				}
			}
		}
		q := request{Op: "schedule_target", Account: s.account, Chat: r.Chat}
		target := s.execute(t.Context(), q)
		if !found || (target["can_observe"] == true) != want || len(s.online.watches) != 0 {
			t.Fatalf("unexpected eligibility or subscription: %v", target)
		}
	}
	check(true)
	delete(s.book.aliases, pn)
	check(false)
	s.book.aliases[pn] = lid
	thread.disappearing = true
	check(false)
	thread.disappearing = false
	s.book.locked[lid] = true
	check(false)
	s.book.locked[lid] = false
	thread.Title = "+" + pn.User
	check(false)
	thread.Title = "Próba"
	check(true)
	other := s.book.ensure(parseAddress("1234@lid"), time.Now().Add(time.Minute).Unix())
	page := s.execute(t.Context(), request{Op: "snapshot", Chat: other.ID, Limit: 1})
	if rows := page["items"].([]summary); len(rows) != 1 || rows[0].ID != other.ID {
		t.Fatal("test contact must be outside the snapshot")
	}
	if s.scheduleTarget(request{Account: s.account, Chat: r.Chat})["can_observe"] != true {
		t.Fatal("off-page target no longer available")
	}
}

func TestPresenceNeedsFreshEventFromSelectedUser(t *testing.T) {
	s, client, r, pn, lid := presenceFixture(t)
	check := func(want bool) {
		t.Helper()
		if got := s.presence(t.Context(), r, client); len(got) != 2 || got["ok"] != true || got["online"] != want {
			t.Fatal(got)
		}
	}
	s.event(&events.Presence{From: pn})
	client.start = func() { s.event(&events.Presence{From: lid}) }
	check(false)
	w := s.online.watches[r.Chat]
	s.observePresence(&events.Presence{From: lid}, w.started.Add(-time.Millisecond))
	s.event(&events.Presence{From: s.client.Store.GetLID()})
	s.event(&events.Presence{From: parseAddress("333@lid")})
	s.event(&events.ChatPresence{MessageSource: types.MessageSource{Chat: pn, Sender: pn}, State: types.ChatPresenceComposing})
	s.event(&events.Presence{From: pn, Unavailable: true, LastSeen: time.Now()})
	check(false)
	s.event(&events.Presence{From: lid})
	check(true)
	s.event(&events.Presence{From: pn, Unavailable: true})
	check(false)
	s.event(&events.Presence{From: pn})
	check(true)
	w.observed = time.Now().Add(-onlineFreshness)
	check(false)
	if !slices.Equal(client.subscriptions, []types.JID{lid}) || !slices.Equal(client.states, []types.Presence{types.PresenceAvailable}) {
		t.Fatal("unexpected subscription")
	}
	w.subscribed = time.Now().Add(-20 * time.Second)
	client.subscribe = func(peer types.JID) error { s.event(&events.Presence{From: peer}); return nil }
	check(true)
	r.Value = new(false)
	check(false)
	check(false)
	s.event(&events.Presence{From: pn})
	if len(s.online.watches) != 0 || len(client.subscriptions) != 2 || !slices.Equal(client.states, []types.Presence{types.PresenceAvailable, types.PresenceUnavailable}) {
		t.Fatal("stale watch")
	}
}

func TestPresenceLimitExpiryAndConcurrentPolling(t *testing.T) {
	s, client, r, _, _ := presenceFixture(t)
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			if got := s.presence(t.Context(), r, client); got["ok"] != true {
				t.Error(got)
			}
		})
	}
	wg.Wait()
	if len(client.states) != 1 || len(client.subscriptions) != 1 {
		t.Fatal("repeated global availability")
	}
	for i := 1; i <= maxOnlineChats; i++ {
		q := r
		q.Chat = s.book.ensure(types.NewJID(strconv.Itoa(400+i), types.HiddenUserServer), 1).ID
		got := s.presence(t.Context(), q, client)
		if i < maxOnlineChats && got["ok"] != true || i == maxOnlineChats && got["error"] != "busy" {
			t.Fatal(got)
		}
	}
	original := s.online.watches[r.Chat]
	s.expirePresence(r.Chat, original)
	if len(s.online.watches) != maxOnlineChats {
		t.Fatal("expired a renewed watch")
	}
	r.Value = new(false)
	if s.presence(t.Context(), r, client)["ok"] != true || len(client.states) != 1 {
		t.Fatal("changed another active subscription")
	}
	for chat, w := range s.online.watches {
		w.expires = time.Now().Add(-time.Second)
		s.expirePresence(chat, w)
	}
	if len(s.online.watches) != 0 || !slices.Equal(client.states, []types.Presence{types.PresenceAvailable, types.PresenceUnavailable}) {
		t.Fatal("missing expiry cleanup")
	}
}

func TestPresenceScopeAndDisconnect(t *testing.T) {
	for _, mode := range []string{"account", "self", "self alias", "ambiguous", "missing", "locked", "readonly", "group", "changed", "disconnect", "failure", "close"} {
		t.Run(mode, func(t *testing.T) {
			s, client, r, pn, lid := presenceFixture(t)
			switch mode {
			case "account":
				r.Account = strings.Repeat("b", 32)
			case "self":
				r.Chat = s.book.ensure(s.client.Store.GetLID(), 1).ID
			case "self alias":
				s.client.Store.LID = lid
			case "ambiguous":
				s.book.aliases[lid] = parseAddress("12025550145@s.whatsapp.net")
			case "missing":
				delete(s.book.aliases, pn)
			case "locked":
				s.book.locked[lid] = true
			case "readonly":
				s.book.chats[r.Chat].ReadOnly = true
			case "group":
				r.Chat = s.book.ensure(parseAddress("456@g.us"), 1).ID
			case "changed":
				client.subscribe = func(peer types.JID) error {
					s.event(&events.Presence{From: peer})
					s.book.forget(s.book.lookup(pn))
					s.book.ensure(pn, 2)
					return nil
				}
			case "disconnect":
				client.subscribe = func(peer types.JID) error {
					s.event(&events.Presence{From: peer})
					s.event(&events.Disconnected{})
					return nil
				}
			case "failure":
				client.subscribe = func(peer types.JID) error {
					s.event(&events.Presence{From: peer})
					return context.DeadlineExceeded
				}
			case "close":
				if got := s.presence(t.Context(), r, client); got["ok"] != true {
					t.Fatal(got)
				}
				s.closePresence()
				s.closePresence()
				if len(client.states) != 2 || client.states[1] != types.PresenceUnavailable {
					t.Fatal("cleanup failed")
				}
				return
			}
			got := s.presence(t.Context(), r, client)
			if got["ok"] == true || got["online"] == true || len(s.online.watches) != 0 {
				t.Fatal(got)
			}
			switch mode {
			case "changed", "failure":
				if len(client.states) != 2 || client.states[1] != types.PresenceUnavailable {
					t.Fatal("did not end failed watch")
				}
			case "disconnect":
				if s.status() != "offline" || s.online.client != nil {
					t.Fatal("retained offline watch")
				}
			default:
				if len(client.states) != 0 || len(client.subscriptions) != 0 {
					t.Fatal("contacted invalid user")
				}
			}
		})
	}
}

func TestPresenceProtocol(t *testing.T) {
	srv := new(server)
	raw := `{"op":"presence","account":"11111111111111111111111111111111","chat":"456@lid","value":true}`
	if r, ok := parseRequest([]byte(raw)); !ok || srv.execute(r)["error"] != "offline" {
		t.Fatal("valid presence rejected")
	}
	for _, value := range []string{`null`, `"true"`, `true,"value":false`, `false,"Value":true`, `true,"text":""`, `true,"chat":"789@lid"`} {
		if r, ok := parseRequest([]byte(strings.Replace(raw, "true", value, 1))); ok && srv.execute(r)["error"] != "format" {
			t.Fatal("ambiguous presence", value)
		}
	}
}
