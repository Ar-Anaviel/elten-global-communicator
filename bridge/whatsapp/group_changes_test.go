package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type groupStub struct {
	calls              int
	action, name       string
	chat, target, self types.JID
	ack                []types.GroupParticipant
	blocked            []types.BlocklistItem
	message            *waE2E.Message
	err                error
}

func (c *groupStub) GetBlocklist(context.Context, string) (*types.Blocklist, error) {
	return &types.Blocklist{Items: c.blocked}, nil
}

func (c *groupStub) CreateGroup(_ context.Context, req whatsmeow.ReqCreateGroup) (*types.GroupInfo, error) {
	c.calls++
	c.name, c.action, c.target = req.Name, "create", req.Participants[0]
	return &types.GroupInfo{JID: c.chat, OwnerJID: c.self, GroupName: types.GroupName{Name: c.name}, Participants: c.ack}, c.err
}

func (c *groupStub) LeaveGroup(_ context.Context, chat types.JID) error {
	c.calls++
	c.action, c.chat = "leave", chat
	return c.err
}

func (c *groupStub) SetGroupName(_ context.Context, chat types.JID, name string) error {
	c.calls++
	c.action, c.chat, c.name = "rename", chat, name
	return c.err
}

func (c *groupStub) UpdateGroupParticipants(_ context.Context, chat types.JID, peers []types.JID, action whatsmeow.ParticipantChange) ([]types.GroupParticipant, error) {
	c.calls++
	c.action, c.chat, c.target = string(action), chat, peers[0]
	return c.ack, c.err
}

func (c *groupStub) SendMessage(_ context.Context, chat types.JID, message *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
	c.calls++
	c.action, c.chat, c.message = "mention", chat, message
	return whatsmeow.SendResponse{ID: "mention", Chat: chat, Sender: c.self, Timestamp: time.Now()}, c.err
}

func groupFixture(t *testing.T, admin bool) (*session, *conversation, *types.GroupInfo, *groupStub) {
	t.Helper()
	s, c, _, _ := deleteFixture(t, true)
	s.book.setGroupName(c.chat, "Zespół")
	me := s.client.Store.GetLID()
	peer := types.GroupParticipant{JID: parseAddress("1673@lid"), PhoneNumber: parseAddress("12025550144@s.whatsapp.net")}
	s.book.put(peer.JID, profile{saved: "Zośka"})
	info := &types.GroupInfo{JID: c.chat, GroupName: types.GroupName{Name: c.Title}, ParticipantCount: 2,
		Participants: []types.GroupParticipant{{JID: me, IsAdmin: admin}, peer}}
	s.groupInfo = func(ctx context.Context, j types.JID) (*types.GroupInfo, error) {
		if ctx.Err() != nil || j != c.chat || !s.mu.TryLock() {
			t.Fatal("invalid group query")
		}
		s.mu.Unlock()
		return info, nil
	}
	return s, c, info, &groupStub{self: me, ack: []types.GroupParticipant{peer}}
}

func groupCommand(t *testing.T, s *session, c *conversation, action string) request {
	t.Helper()
	page := s.execute(t.Context(), request{Op: "group_members", Account: s.account, Chat: c.ID})
	if page["ok"] != true {
		t.Fatal(page)
	}
	raw, _ := json.Marshal(page)
	if strings.Contains(string(raw), "@lid") || strings.Contains(string(raw), "@s.whatsapp.net") {
		t.Fatal("exposed participant addresses")
	}
	r := request{Op: "group_change", Account: s.account, Chat: c.ID, Action: action, Ticket: page["ticket"].(string)}
	switch action {
	case "rename":
		r.Text = "Inna grupa"
	case "add":
		r.Recipient = validTestPhoneToken
	case "leave":
	default:
		r.ID = page["members"].([]groupMember)[1].ID
		if action == "mention" {
			r.Text = "Cześć!"
		}
	}
	return r
}

func TestGroupChanges(t *testing.T) {
	for _, action := range []string{"remove", "promote", "demote", "rename", "leave", "mention"} {
		t.Run(action, func(t *testing.T) {
			s, c, info, client := groupFixture(t, true)
			info.Participants[1].IsAdmin = action == "demote"
			r := groupCommand(t, s, c, action)
			if got := s.changeGroup(t.Context(), r, client); got["ok"] != true || got["ticket"] != r.Ticket ||
				client.calls != 1 || client.action != action || client.chat != c.chat {
				t.Fatal(got)
			}
			if got := s.changeGroup(t.Context(), r, client); got["ok"] == true || client.calls != 1 {
				t.Fatal("replayed", got)
			}
			switch action {
			case "rename":
				if c.Title != r.Text || client.name != r.Text {
					t.Fatal("rename")
				}
			case "leave":
				if !c.ReadOnly || c.byID["first"] == nil {
					t.Fatal("lost history or kept write access")
				}
			case "mention":
				m := client.message.GetExtendedTextMessage()
				ids := m.GetContextInfo().GetMentionedJID()
				if m.GetText() != "@1673 Cześć!" || len(ids) != 1 || ids[0] != "1673@lid" || c.byID["mention"].view().Text != "@Zośka Cześć!" {
					t.Fatal("missing or incorrect mention")
				}
			default:
				if client.target != info.Participants[1].JID {
					t.Fatal("changed the wrong member")
				}
			}
		})
	}
}

func TestGroupMentionUsesVerifiedPhoneLabelLocally(t *testing.T) {
	s, c, info, client := groupFixture(t, true)
	peer := &info.Participants[1]
	peer.LID = peer.JID
	delete(s.book.people, peer.LID)
	s.book.put(peer.PhoneNumber, profile{saved: "Zośka"})
	r := groupCommand(t, s, c, "mention")
	if got := s.changeGroup(t.Context(), r, client); got["ok"] != true {
		t.Fatal(got)
	}
	msg := client.message.GetExtendedTextMessage()
	ids := msg.GetContextInfo().GetMentionedJID()
	entry := c.byID["mention"]
	if msg.GetText() != "@1673 Cześć!" || len(ids) != 1 || ids[0] != "1673@lid" ||
		entry.view().Text != "@Zośka Cześć!" || !s.book.aliases[peer.LID].IsEmpty() {
		t.Fatal("incorrect local mention or unexpected alias")
	}
	s.book.put(peer.PhoneNumber, profile{saved: "Zofia"})
	s.book.refreshNames()
	if entry.view().Text != "@Zofia Cześć!" {
		t.Fatal("stale phone label")
	}
	s.book.link(peer.PhoneNumber, parseAddress("1674@lid"))
	s.book.refreshNames()
	if entry.view().Text != "@Kontakt Cześć!" {
		t.Fatal("kept a conflicting phone label")
	}
}

func TestGroupRecheck(t *testing.T) {
	for _, mode := range []string{"admin", "owner", "self", "role", "account", "alias", "duplicate", "group", "expired", "removed", "ambiguous", "locked", "changed", "race", "announcement", "rename"} {
		t.Run(mode, func(t *testing.T) {
			s, c, info, client := groupFixture(t, true)
			action := "promote"
			if mode == "announcement" {
				action = "mention"
			}
			if mode == "rename" {
				action = "rename"
			}
			r := groupCommand(t, s, c, action)
			switch mode {
			case "admin":
				info.Participants[0].IsAdmin = false
			case "owner":
				info.OwnerPN = info.Participants[1].PhoneNumber
			case "self":
				r.ID = s.groupChoice.members[0].ID
			case "role":
				info.Participants[1].IsAdmin = true
			case "account":
				r.Account = strings.Repeat("a", 32)
			case "alias":
				s.book.link(info.Participants[1].JID, parseAddress("12025550123@s.whatsapp.net"))
			case "duplicate":
				info.Participants[1] = info.Participants[0]
			case "group":
				info.JID = parseAddress("123@g.us")
			case "expired":
				s.groupChoice.expires = time.Now()
			case "removed":
				info.Participants = info.Participants[:1]
			case "ambiguous":
				info.Participants[1].PhoneNumber = types.EmptyJID
				info.Participants = append(info.Participants, types.GroupParticipant{JID: parseAddress("58@lid")})
				info.ParticipantCount++
				s.book.put(parseAddress("58@lid"), profile{saved: "Zośka"})
			case "locked":
				s.book.locked[info.Participants[1].JID] = true
			case "changed":
				s.book.put(info.Participants[1].JID, profile{saved: "Inna osoba"})
			case "race":
				s.groupInfo = func(context.Context, types.JID) (*types.GroupInfo, error) {
					s.event(&events.GroupInfo{JID: c.chat, Demote: []types.JID{client.self}})
					return info, nil
				}
			case "announcement":
				info.Participants[0].IsAdmin = false
				info.IsAnnounce = true
			case "rename":
				info.Participants[0].IsAdmin = false
				info.IsLocked = true
			}
			if got := s.changeGroup(t.Context(), r, client); got["ok"] == true || client.calls != 0 {
				t.Fatal(got)
			}
		})
	}
}

func TestGroupVerifiedPhone(t *testing.T) {
	for _, mode := range []string{"create", "partial", "add", "all", "blocked", "wrong account", "joined", "denied", "mismatch", "timeout"} {
		t.Run(mode, func(t *testing.T) {
			s, c, info, client := groupFixture(t, mode != "all")
			p := &phoneTarget{token: validTestPhoneToken, account: s.account, expires: time.Now().Add(time.Minute),
				lid: parseAddress("418@lid"), pn: parseAddress("12025550111@s.whatsapp.net")}
			s.probed = p
			s.client.Store.LIDs = fixtureAliases{pn: p.pn, lid: p.lid}
			client.ack = []types.GroupParticipant{{JID: p.lid, PhoneNumber: p.pn}}
			if mode == "all" {
				info.MemberAddMode = types.GroupMemberAddModeAllMember
			}
			r := groupCommand(t, s, c, "add")
			switch mode {
			case "create", "partial":
				r = request{Op: "group_change", Account: s.account, Action: "create", Text: "Grupa", Recipient: p.token}
				client.chat = parseAddress("777@g.us")
				if mode == "partial" {
					client.ack[0].Error = 403
				}
			case "blocked":
				client.blocked = []types.BlocklistItem{{Active: true, LID: p.lid}}
			case "wrong account":
				p.account = "other"
			case "joined":
				info.ParticipantCount++
				info.Participants = append(info.Participants, client.ack[0])
			case "denied":
				client.ack[0].AddRequest = &types.GroupParticipantAddRequest{}
			case "mismatch":
				client.ack[0].PhoneNumber = info.Participants[1].PhoneNumber
			case "timeout":
				client.err = context.DeadlineExceeded
			}
			got := s.changeGroup(t.Context(), r, client)
			switch mode {
			case "create", "partial":
				if got["ok"] != true || got["added"] != (mode == "create") || s.book.lookup(client.chat).Title != "Grupa" || client.target != p.lid {
					t.Fatal(got)
				}
			case "add", "all":
				if got["ok"] != true || client.target != p.lid || client.calls != 1 {
					t.Fatal(got)
				}
			case "denied":
				if got["error"] != "denied" || client.calls != 1 {
					t.Fatal(got)
				}
			case "mismatch", "timeout":
				if got["error"] != "uncertain" || client.calls != 1 {
					t.Fatal(got)
				}
			default:
				if got["ok"] == true || client.calls != 0 {
					t.Fatal(got)
				}
			}
			if s.probed != nil {
				t.Fatal("reusable phone")
			}
		})
	}
}

func TestGroupProtocol(t *testing.T) {
	raw := `{"op":"group_change","account":"11111111111111111111111111111111","chat":"456@g.us","ticket":"22222222222222222222222222222222","action":"leave"}`
	srv := new(server)
	if r, ok := parseRequest([]byte(raw)); !ok || srv.execute(r)["error"] != "offline" {
		t.Fatal("valid request rejected")
	}
	for _, bad := range []string{`"action":"leave","action":"leave"`, `"action":"remove"`, `"Action":"leave"`, `"action":"leave","id":null`, `"action":"leave","text":""`, `"action":"rename","text":"   "`, `"action":"rename","text":"12345678901234567890123456"`} {
		if r, ok := parseRequest([]byte(strings.Replace(raw, `"action":"leave"`, bad, 1))); ok && srv.execute(r)["error"] != "format" {
			t.Fatal(bad)
		}
	}
}
