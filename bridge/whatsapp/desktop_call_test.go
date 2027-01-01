package main

import (
	"context"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestDesktopProtocolRejectsForeignFields(t *testing.T) {
	srv := &server{}
	valid := request{Op: "call_desktop", Account: strings.Repeat("a", 32), Chat: "example"}
	if result := srv.execute(valid); result["error"] != "offline" {
		t.Fatal(result)
	}
	for _, bad := range []request{
		{Op: "call_desktop", Account: valid.Account, Phone: "1234567"},
		{Op: "call_desktop", Account: valid.Account, Chat: "example", Text: "x"},
		{Op: "call_desktop", Account: valid.Account, Chat: "example", ID: valid.Account},
		{Op: "call_desktop", Account: valid.Account, ID: "raw"},
		{Op: "call_desktop", Chat: "example"},
		{Op: "hello", Account: valid.Account},
	} {
		if r := srv.execute(bad); r["error"] != "format" {
			t.Fatal("unexpected command accepted")
		}
	}
}

func TestDesktopIncomingHasNoRecipient(t *testing.T) {
	srv, m, frames := callFixture(t)
	s := srv.active
	s.account = strings.Repeat("a", 32)
	s.callEvent(&events.CallOffer{BasicCallMeta: m}, time.Now())
	req := request{Op: "call_desktop", Account: s.account, ID: (*frames)[0]["id"].(string)}
	opens := 0
	open := func(phone string) error {
		opens++
		if phone != "" {
			t.Fatal("incoming route passed contact")
		}
		return nil
	}
	if s.callDesktop(t.Context(), req, nil, open)["opened"] != true || len(*frames) != 1 {
		t.Fatal("opening should not accept or silence")
	}
	s.callEvent(&events.CallTerminate{BasicCallMeta: m}, time.Now())
	if s.callDesktop(t.Context(), req, nil, open)["ok"] == true || opens != 1 {
		t.Fatal("stale invitation opened")
	}
}

func TestDesktopPhoneThreadRequiresPriorOwner(t *testing.T) {
	srv, m, _ := callFixture(t)
	s := srv.active
	s.account = strings.Repeat("a", 32)
	pn := types.NewJID("123456789", types.DefaultUserServer)
	lid := m.CallCreator.ToNonAD()
	other := types.NewJID("5678", types.HiddenUserServer)
	thread := s.book.ensure(pn, 1)
	req := request{Op: "call_desktop", Account: s.account, Chat: thread.ID}
	if s.callDesktop(t.Context(), req, nil, nil)["ok"] == true {
		t.Fatal("looked up a phone-only thread with no historical owner")
	}
	s.book.link(pn, lid)
	lookup := func(context.Context, []string) ([]types.IsOnWhatsAppResponse, error) {
		return []types.IsOnWhatsAppResponse{{PhoneNumber: pn, JID: lid, IsIn: true}}, nil
	}
	open := func(string) error { return nil }
	if r := s.callDesktop(t.Context(), req, lookup, open); r["opened"] != true {
		t.Fatal("matching historical and current owners should allow opening")
	}
	change := func(context.Context, []string) ([]types.IsOnWhatsAppResponse, error) {
		delete(s.book.aliases, lid)
		s.book.aliases[pn], s.book.aliases[other] = other, pn
		return []types.IsOnWhatsAppResponse{{PhoneNumber: pn, JID: other, IsIn: true}}, nil
	}
	if s.callDesktop(t.Context(), req, change, nil)["ok"] == true {
		t.Fatal("a new mapping created during lookup replaced the selected owner")
	}
}

func TestDesktopChatMustStillMatch(t *testing.T) {
	srv, m, _ := callFixture(t)
	s := srv.active
	s.account = strings.Repeat("a", 32)
	lid := m.CallCreator.ToNonAD()
	pn := types.NewJID("123456789", types.DefaultUserServer)
	thread := s.book.ensure(lid, 1)
	req := request{Op: "call_desktop", Account: s.account, Chat: thread.ID}
	eligible := func() bool {
		page := s.execute(t.Context(), request{Op: "snapshot", Limit: 20})
		for _, item := range page["items"].([]summary) {
			if item.ID == req.Chat {
				return item.DesktopChat
			}
		}
		return false
	}
	if eligible() {
		t.Fatal("offered a chat without a number")
	}
	if s.callDesktop(t.Context(), req, nil, nil)["ok"] == true {
		t.Fatal("LID used as a phone number")
	}
	s.book.link(lid, pn)
	if !eligible() {
		t.Fatal("missing eligible desktop chat")
	}
	opens := 0
	open := func(phone string) error {
		opens++
		if phone != pn.User {
			t.Fatal("wrong number")
		}
		return nil
	}
	row := types.IsOnWhatsAppResponse{PhoneNumber: pn, JID: lid, IsIn: true}
	lookup := func(ctx context.Context, numbers []string) ([]types.IsOnWhatsAppResponse, error) {
		if len(numbers) != 1 || numbers[0] != "+"+pn.User {
			t.Fatal("bad query")
		}
		return []types.IsOnWhatsAppResponse{row}, nil
	}
	if r := s.callDesktop(t.Context(), req, lookup, open); r["opened"] != true || len(r) != 2 {
		t.Fatal("missing or excessive acknowledgement")
	}
	row.JID = types.NewJID("3333333", types.HiddenUserServer)
	if s.callDesktop(t.Context(), req, lookup, open)["ok"] == true {
		t.Fatal("reassigned phone was used")
	}
	row.JID = lid
	changed := func(ctx context.Context, numbers []string) ([]types.IsOnWhatsAppResponse, error) {
		thread.archived = true
		return lookup(ctx, numbers)
	}
	if s.callDesktop(t.Context(), req, changed, open)["ok"] == true {
		t.Fatal("archived chat opened")
	}
	thread.archived = false
	s.book.locked[pn] = true
	if eligible() {
		t.Fatal("locked number offered")
	}
	if s.callDesktop(t.Context(), req, nil, open)["ok"] == true {
		t.Fatal("locked chat opened")
	}
	s.book.locked[pn] = false
	req.Account = strings.Repeat("b", 32)
	if s.callDesktop(t.Context(), req, nil, open)["ok"] == true || opens != 1 {
		t.Fatal("account switched")
	}
}
