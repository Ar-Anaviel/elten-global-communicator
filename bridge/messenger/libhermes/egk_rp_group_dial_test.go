// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/types"
)

func rpOutgoingFixture(t *testing.T) (*Core, *rpGroup) {
	t.Helper()
	c, _ := callFixture(t)
	c.store.PutThread(&threadRow{ID: "50", FBKey: "888", Name: "Family", Folder: folderInbox, Type: table.ENCRYPTED_OVER_WA_GROUP, LastActivity: 5000})
	c.store.Set(kvThreadMap+"888", "50")
	for _, id := range []string{"30", "10", "20"} {
		c.store.AddParticipant("50", id, "", 0)
	}
	g := c.outgoingGroup("10", c.store.GetThread("50"))
	if g == nil || len(g.members) != 2 || len(g.dialID("10")) != 64 {
		t.Fatal("encrypted group not found")
	}
	return c, g
}

func TestRPGroupDialSelection(t *testing.T) {
	c, g := rpOutgoingFixture(t)
	id := g.dialID("10")
	if !c.voiceTarget("10", "50", id, "dial_group") || c.voiceTarget("10", "50", "", "dial") ||
		c.voiceTarget("10", "20", id, "dial_group") || c.voiceTarget("11", "50", id, "dial_group") ||
		c.voiceTarget("10", "50", strings.Repeat("0", 64), "dial_group") || c.voiceTarget("10", "50", "", "dial_group") {
		t.Fatal("wrong selection accepted")
	}
	for _, tc := range []struct {
		name   string
		change func(*Core)
	}{
		{"missing self", func(c *Core) { c.store.RemoveParticipant("50", "10") }},
		{"private", func(c *Core) { c.store.SetThreadType("50", table.ENCRYPTED_OVER_WA_ONE_TO_ONE) }},
		{"plaintext", func(c *Core) { c.store.SetThreadType("50", table.GROUP_THREAD) }},
		{"archived", func(c *Core) { c.store.SetThreadFolder("50", folderArchived) }},
		{"foreign mapping", func(c *Core) { c.store.Set(kvThreadMap+"888", "20") }},
		{"ambiguous mapping", func(c *Core) { c.store.Set(kvWebMap+"888", "20") }},
		{"pending ring", func(c *Core) {
			c.calls.seen = map[string]callRecord{"ring": {group: true, start: time.Now(), event: CallEvent{Chat: "50", State: "incoming"}}}
		}},
		{"invalid user", func(c *Core) { c.store.AddParticipant("50", "009", "", 0) }},
		{"two people", func(c *Core) { c.store.RemoveParticipant("50", "30") }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, _ := rpOutgoingFixture(t)
			tc.change(c)
			if c.outgoingGroup("10", c.store.GetThread("50")) != nil {
				t.Fatal("unsafe or unavailable group")
			}
		})
	}
	c.calls.seen = map[string]callRecord{"other": {group: true, start: time.Now(), event: CallEvent{Chat: "51", State: "incoming"}}}
	for _, user := range []string{"40", "60", "70", "80", "90"} {
		c.store.AddParticipant("50", user, "", 0)
	}
	if c.voiceTarget("10", "50", id, "dial_group") || c.outgoingGroup("10", c.store.GetThread("50")) == nil {
		t.Fatal("expired selection or wrong eight-person limit")
	}
	c.store.AddParticipant("50", "100", "", 0)
	if c.outgoingGroup("10", c.store.GetThread("50")) != nil {
		t.Fatal("silently truncated a nine-person group")
	}
}

func TestRPGroupDialRemoteMembership(t *testing.T) {
	_, g := rpOutgoingFixture(t)
	for _, tc := range []struct {
		name   string
		change func(*types.GroupInfo)
		want   error
	}{
		{"same roster", func(*types.GroupInfo) {}, nil},
		{"wrong chat", func(i *types.GroupInfo) { i.JID.User = "51" }, ErrGroupUnavailable},
		{"missing self", func(i *types.GroupInfo) { i.Participants = i.Participants[1:]; i.ParticipantCount-- }, ErrGroupChanged},
		{"changed membership", func(i *types.GroupInfo) { i.Participants[2].JID.User = "40" }, ErrGroupChanged},
		{"duplicate member", func(i *types.GroupInfo) { i.Participants[2].JID.User = "20" }, ErrGroupUnavailable},
		{"wrong service", func(i *types.GroupInfo) { i.Participants[2].JID.Server = types.DefaultUserServer }, ErrGroupUnavailable},
		{"partial", func(i *types.GroupInfo) { i.ParticipantCount++ }, ErrGroupUnavailable},
		{"unavailable", func(i *types.GroupInfo) { i.Participants[2].Error = 404 }, ErrGroupUnavailable},
		{"suspended", func(i *types.GroupInfo) { i.Suspended = true }, ErrGroupUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var count int
			lookup := func(ctx context.Context, jid types.JID) (*types.GroupInfo, error) {
				count++
				if jid != types.NewJID("50", types.GroupServer) {
					t.Fatal("wrong group address")
				}
				info := &types.GroupInfo{JID: jid, ParticipantCount: 3}
				for _, user := range []string{"10", "20", "30"} {
					info.Participants = append(info.Participants, types.GroupParticipant{JID: types.NewJID(user, types.MessengerServer)})
				}
				tc.change(info)
				return info, nil
			}
			if got := g.verify(t.Context(), "10", lookup); got != tc.want || count != 1 {
				t.Fatalf("got %v, want %v", got, tc.want)
			}
			cancelled, cancel := context.WithCancel(t.Context())
			cancel()
			if g.verify(cancelled, "10", lookup) == nil || count != 1 {
				t.Fatal("lookup after cancellation")
			}
		})
	}
}

func TestRPGroupOutgoingFlow(t *testing.T) {
	for _, scenario := range []string{"dial", "changed", "cancel", "ambiguous", "missing"} {
		t.Run(scenario, func(t *testing.T) {
			c, g := rpOutgoingFixture(t)
			id := g.dialID("10")
			m := &rpTestMedia{end: make(chan struct{})}
			var invite string
			var want error
			switch scenario {
			case "changed":
				m.prepare = func() { c.store.RemoveParticipant("50", "30"); c.store.AddParticipant("50", "40", "", 0) }
				want = ErrGroupChanged
			case "cancel":
				m.prepare = func() { close(m.end) }
			case "ambiguous":
				invite = id
				want = ErrAccount
			case "missing":
				id = ""
				want = ErrAccount
			}
			feed := make(chan rpSignal, 2)
			sent := 0
			f := rpFeed{incoming: feed, transmit: func(_ context.Context, b []byte) error {
				s, err := parseRPSignal(b)
				if err != nil {
					t.Fatal(err)
				}
				defer s.erase()
				sent++
				if scenario != "dial" || s.op != 1 || s.head.text(2) != "" || s.body.fields(17).number(1) != 2 || s.body.number(19) != 1 {
					t.Fatal("unexpected ring or protection")
				}
				users := s.body[3].([]any)
				if len(users) != 2 || string(users[0].([]byte)) != "20" || string(users[1].([]byte)) != "30" {
					t.Fatal("wrong recipients")
				}
				message := s.body[9].([]any)[0].(rpFields)
				data := message.fields(3).fields(1)
				var fields map[string]any
				if data.text(1) != "joining_context" || json.Unmarshal(data.binary(2), &fields) != nil || fields["group_thread_id"] != "888" || fields["peer_id"] != nil || fields["calling_tags"] != float64(2) {
					t.Fatal("wrong group context")
				}
				close(feed)
				return nil
			}}
			if scenario == "dial" {
				want = ErrPending
			}
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			err := c.exchangeRPVoice(ctx, f, "10", "50", invite, id, m)
			if err != want || (scenario == "dial") != (sent == 1) || ctx.Err() != nil {
				t.Fatalf("err=%v sent=%d", err, sent)
			}
		})
	}
}

func TestRPGroupDialStatuses(t *testing.T) {
	for _, tc := range []struct {
		a, b    int64
		want    string
		settled bool
	}{
		{6, 0, "dialling", false}, {7, 3, "ringing", false}, {2, 3, "missed", false}, {3, 11, "declined", false},
		{4, 5, "failed", false}, {8, 9, "connecting", false}, {7, 9, "connecting", false}, {9, 9, "connecting", true}, {9, 3, "connecting", true},
	} {
		g := newRPGroup("50", map[string]string{"20": "Anna", "30": "Ola"})
		g.called = make(map[string]int64)
		m := newRPMedia(nil, false)
		m.keys = &rpKeys{owner: "10"}
		m.group = g
		s := &rpSignal{op: 11, body: rpFields{2: rpMap{"20": rpFields{1: tc.a}, "30": rpFields{1: tc.b}}}}
		if _, err := m.update(t.Context(), s); err != nil {
			t.Fatal(err)
		}
		status, _, _, _ := m.status()
		if state, settled := g.dialState(); state != tc.want || status != tc.want || settled != tc.settled {
			t.Fatalf("states %d %d: %s %s settled %v", tc.a, tc.b, state, status, settled)
		}
		m.close()
		g.close()
	}
}
