package main

import (
	"context"
	"fmt"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestDeleteGroupAdminPreflightAndRevalidation(t *testing.T) {
	s, c, _, peer := deleteFixture(t, true)
	owner, author := s.client.Store.GetLID(), types.NewJID("13", types.HiddenUserServer)
	info := &types.GroupInfo{JID: c.chat, ParticipantCount: 2, Participants: []types.GroupParticipant{
		{JID: owner, LID: owner, PhoneNumber: s.client.Store.GetJID(), IsAdmin: true},
		{JID: author, LID: author, PhoneNumber: peer.author},
	}}
	peer.author = author
	lookups := 0
	s.groupInfo = func(ctx context.Context, j types.JID) (*types.GroupInfo, error) {
		if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > 4*time.Second || j != c.chat {
			t.Fatal("unscoped lookup")
		}
		lookups++
		return info, nil
	}
	srv := &server{active: s}
	row := srv.execute(request{Op: "info", Chat: c.ID, ID: peer.ID})["message"].(message)
	if !row.CanDeleteMe || row.CanDeleteEveryone || lookups != 0 {
		t.Fatal("looked up group before delete")
	}
	raw := fmt.Sprintf(`{"op":"delete_scopes","account":"%s","chat":"%s","id":"%s","delete_revision":"%s"}`, s.account, c.ID, peer.ID, row.DeleteRevision)
	q, ok := parseRequest([]byte(raw))
	if !ok {
		t.Fatal("valid preflight")
	}
	if _, ok := parseRequest([]byte(raw[:len(raw)-1] + `,"scope":"me"}`)); ok {
		t.Fatal("unexpected scope")
	}
	got := srv.execute(q)
	if len(got) != 7 || got["ok"] != true || got["account"] != s.account || got["chat"] != c.ID ||
		got["id"] != peer.ID || got["delete_revision"] != row.DeleteRevision || got["can_delete_me"] != true ||
		got["can_delete_everyone"] != true || lookups != 1 {
		t.Fatal(got)
	}
	r := deleteReq(s, c, peer, "everyone")
	info.Participants[0].IsAdmin = false
	if got := s.deleteMessage(t.Context(), c, r, nil, nil); got["error"] != "unsupported" || lookups != 2 || c.byID[peer.ID] != peer {
		t.Fatal("previous admin result was reused", got)
	}
	info.Participants[0].IsSuperAdmin = true
	send := func(_ context.Context, j types.JID, m *waE2E.Message, extra ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
		p := m.GetProtocolMessage()
		k := p.GetKey()
		if p.GetType() != waE2E.ProtocolMessage_REVOKE || k.GetFromMe() || k.GetParticipant() != author.String() ||
			k.GetID() != peer.ID || k.GetRemoteJID() != c.ID || j != c.chat || len(extra) != 1 {
			t.Fatal("wrong admin revoke")
		}
		return whatsmeow.SendResponse{ID: extra[0].ID, Chat: c.chat, Timestamp: time.Now(), Sender: owner}, nil
	}
	if got := s.deleteMessage(t.Context(), c, r, nil, send); got["ok"] != true || lookups != 3 || got["scope"] != "everyone" || c.byID[peer.ID] == nil || !c.byID[peer.ID].Deleted || c.Unread != 0 {
		t.Fatal(got)
	}
}

func TestDeleteGroupAdminNoImplicitFallback(t *testing.T) {
	for _, mode := range []string{"expired", "offline", "wrong group", "suspended", "non-admin", "duplicate", "incomplete", "missing author",
		"wrong lid", "same user part", "race", "edit", "other account"} {
		t.Run(mode, func(t *testing.T) {
			s, c, _, peer := deleteFixture(t, true)
			if mode == "expired" {
				peer.Time -= 48 * 3600
			}
			if mode == "same user part" {
				peer.author = types.NewJID(s.client.Store.GetLID().User, types.DefaultUserServer)
			}
			owner := s.client.Store.GetLID()
			info := &types.GroupInfo{JID: c.chat, Participants: []types.GroupParticipant{{JID: owner, IsAdmin: true}, {JID: peer.author}}}
			count := 0
			s.groupInfo = func(context.Context, types.JID) (*types.GroupInfo, error) {
				count++
				switch mode {
				case "offline":
					return nil, context.DeadlineExceeded
				case "wrong group":
					info.JID = types.NewJID("123", types.GroupServer)
				case "suspended":
					info.Suspended = true
				case "non-admin":
					info.Participants[0].IsAdmin = false
				case "duplicate":
					info.Participants = append(info.Participants, info.Participants[0])
				case "incomplete":
					info.ParticipantCount = 3
				case "missing author":
					info.Participants = info.Participants[:1]
				case "wrong lid":
					info.Participants[1].LID = owner
				case "race":
					s.event(&events.GroupInfo{JID: c.chat, Demote: []types.JID{owner}})
				case "edit":
					c.applyEdit(peer, "changed", time.Now().UnixMilli())
				case "other account":
					s.account = "22222222222222222222222222222222"
				}
				return info, nil
			}
			r := deleteReq(s, c, peer, "everyone")
			q := r
			q.Op, q.Scope = "delete_scopes", ""
			got := s.execute(t.Context(), q)
			if mode == "edit" || mode == "other account" {
				if got["error"] != "unavailable" {
					t.Fatal(got)
				}
			} else if got["ok"] != true || got["can_delete_me"] != true || got["can_delete_everyone"] != false {
				t.Fatal(got)
			}
			if got := s.deleteMessage(t.Context(), c, r, nil, nil); got["ok"] != false || c.byID[peer.ID] == nil {
				t.Fatal(got)
			}
			if mode == "expired" && count != 0 {
				t.Fatal("unnecessary group request")
			}
		})
	}
}
