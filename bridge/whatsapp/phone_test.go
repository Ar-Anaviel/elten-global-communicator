package main

import (
	"bytes"
	"context"
	"strconv"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func TestPhoneProtocolNoNetwork(t *testing.T) {
	srv := &server{}
	for _, r := range []request{
		{Op: "probe_phone", Phone: "+12345678"}, {Op: "probe_phone", Phone: "1234567,1234567"},
		{Op: "probe_phone", Phone: "12345678", Text: "hello"}, {Op: "start_chat", Recipient: "invalid", Text: "hello"},
		{Op: "start_chat", Recipient: validTestPhoneToken, Chat: "a", Text: "hello"},
		{Op: "start_chat", Recipient: validTestPhoneToken, Text: " "},
	} {
		if srv.execute(r)["error"] != "format" {
			t.Error("allowed malformed request")
		}
	}
}

const validTestPhoneToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

func TestProbeAndStartChat(t *testing.T) {
	s := offline(t)
	self := types.NewJID("1", types.DefaultUserServer)
	s.client.Store.ID = &self
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase, s.account = "ready", "fixture"
	pn := types.NewJID("123456789", types.DefaultUserServer)
	lid := types.NewJID("22222", types.HiddenUserServer)
	s.client.Store.LIDs = fixtureAliases{pn: pn, lid: lid}
	contacts := &fixtureContacts{target: pn}
	s.client.Store.Contacts = contacts
	valid := types.IsOnWhatsAppResponse{IsIn: true, PhoneNumber: pn, JID: lid, Query: "+" + pn.User}
	rows := []types.IsOnWhatsAppResponse{valid}
	lookups, sends := 0, 0
	probe := func() response {
		before := lookups
		result := s.probePhone(t.Context(), pn.User, func(_ context.Context, numbers []string) ([]types.IsOnWhatsAppResponse, error) {
			if len(numbers) != 1 || numbers[0] != "+"+pn.User {
				t.Fatal("different query")
			}
			lookups++
			return rows, nil
		})
		if lookups != before+1 {
			t.Fatal("unexpected lookup count")
		}
		return result
	}
	list := &types.Blocklist{}
	ack := whatsmeow.SendResponse{ID: "first", Chat: lid, Sender: self, Timestamp: time.Now()}
	start := func(token string) response {
		return s.startChat(t.Context(), request{Op: "start_chat", Recipient: token, Text: "hello"},
			func(context.Context, string) (*types.Blocklist, error) { return list, nil },
			func(_ context.Context, target types.JID, msg *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
				if target != lid || msg.GetConversation() != "hello" {
					t.Fatal("bad destination")
				}
				sends++
				return ack, nil
			})
	}
	for _, invalid := range [][]types.IsOnWhatsAppResponse{
		nil, {valid, valid}, {{IsIn: false, PhoneNumber: pn, JID: lid}},
		{{IsIn: true, PhoneNumber: self, JID: lid}}, {{IsIn: true, PhoneNumber: pn, JID: lid, Query: "+1111111"}},
		{{IsIn: true, JID: lid}}, {{IsIn: true, PhoneNumber: pn, JID: pn}},
	} {
		rows = invalid
		if probe()["error"] != "unavailable" {
			t.Fatal("ambiguous response")
		}
	}
	rows = []types.IsOnWhatsAppResponse{valid}
	first := probe()
	if _, exists := first["chat"]; exists || first["title"] != "+"+pn.User || first["phone"] != pn.User || len(s.book.chats) != 0 || sends != 0 {
		t.Fatal(first)
	}
	token := func() string {
		result := probe()
		id, _ := result["recipient"].(string)
		if !validRecipient.MatchString(id) {
			t.Fatal(result)
		}
		return id
	}
	id := token()
	if id == first["recipient"] || start(first["recipient"].(string))["error"] != "unavailable" {
		t.Fatal("old token")
	}
	id = token()
	s.probed.expires = time.Now()
	if start(id)["error"] != "unavailable" {
		t.Fatal("expired")
	}
	id = token()
	s.book.block(lid)
	if start(id)["error"] != "denied" || probe()["error"] != "denied" {
		t.Fatal("locked")
	}
	delete(s.book.locked, lid)
	list.Items = []types.BlocklistItem{{Active: true, LID: lid}}
	if start(token())["error"] != "denied" {
		t.Fatal("blocked")
	}
	list.Items = nil
	if sends != 0 || len(s.book.chats) > 0 || len(s.book.aliases) > 0 {
		t.Fatal("side effect")
	}
	ack.ID = ""
	id = token()
	if start(id)["error"] != "uncertain" || start(id)["error"] != "unavailable" || sends != 1 || len(s.book.chats) != 0 {
		t.Fatal("ack")
	}
	ack.ID = "first"
	contacts.name = "Anna"
	result := probe()
	if result["title"] != "Anna" {
		t.Fatal(result)
	}
	id = result["recipient"].(string)
	done := start(id)
	if done["chat"] != lid.String() || done["id"] != "first" || start(id)["error"] != "unavailable" || sends != 2 {
		t.Fatal(done)
	}
	thread := s.book.lookup(pn)
	if thread == nil || thread.Title != "Anna" || thread.byID["first"].Text != "hello" || !thread.byID["first"].Mine {
		t.Fatal("missing chat")
	}
	thread.ReadOnly = true
	if probe()["error"] != "readonly" {
		t.Fatal("readonly")
	}
	thread.ReadOnly = false
	if existing := probe(); existing["chat"] != thread.ID || sends != 2 || len(thread.messages) != 1 {
		t.Fatal("lookup after first send failed to identify the existing chat")
	}
	ack.ID = "next"
	if start(token())["id"] != "next" || len(s.book.chats) != 1 || len(thread.messages) != 2 {
		t.Fatal("duplicate thread")
	}
	s.book = newArchive()
	for i := range maxChats {
		s.book.ensure(types.NewJID(strconv.Itoa(i+10), types.GroupServer), 1)
	}
	if probe()["error"] != "busy" || len(s.book.chats) != maxChats || sends != 3 {
		t.Fatal("capacity")
	}
}

func TestProbePhoneMatchesOnlyUniqueSnapshotChat(t *testing.T) {
	s := offline(t)
	s.phase, s.account = "ready", "fixture"
	pn := types.NewJID("123456789", types.DefaultUserServer)
	lid := types.NewJID("22222", types.HiddenUserServer)
	probe := func() response {
		return s.probePhone(t.Context(), pn.User, func(context.Context, []string) ([]types.IsOnWhatsAppResponse, error) {
			return []types.IsOnWhatsAppResponse{{IsIn: true, PhoneNumber: pn, JID: lid}}, nil
		})
	}
	for _, address := range []types.JID{pn, lid} {
		s.book = newArchive()
		existing := s.book.ensure(address, 100)
		existing.insert(&item{message: message{ID: "last", Time: 100}, author: address}, true)
		for _, linked := range []bool{false, true} {
			if linked {
				s.book.link(pn, lid)
			}
			before := len(s.book.aliases)
			result := probe()
			chats := s.book.snapshot(s.account, maxChats)["items"].([]summary)
			if len(chats) != 1 || result["chat"] != chats[0].ID || chats[0].ID != address.String() ||
				chats[0].Unread != 1 || len(s.book.aliases) != before || s.probed.original != existing {
				t.Fatal("lookup opened or modified the wrong thread")
			}
		}
	}
	s.book = newArchive()
	s.book.ensure(pn, 100)
	s.book.ensure(lid, 200)
	if r := probe(); r["error"] != "unavailable" || r["chat"] != nil || s.probed != nil {
		t.Fatal("ambiguous chat treated as a new contact")
	}
	s.book = newArchive()
	s.book.ensure(pn, 100)
	s.book.link(pn, types.NewJID("77777", types.HiddenUserServer))
	if r := probe(); r["error"] != "unavailable" || r["chat"] != nil || s.probed != nil {
		t.Fatal("reassigned number exposed a previous chat")
	}
}

func TestVerifiedPhoneTitleOnlyForSelectedChatAndNeverStored(t *testing.T) {
	s := offline(t)
	s.phase, s.account = "ready", "fixture"
	pn := types.NewJID("123456789", types.DefaultUserServer)
	lid := types.NewJID("22222", types.HiddenUserServer)
	thread := s.book.ensure(lid, 100)
	thread.insert(&item{message: message{ID: "last", Time: 100, Text: "body"}, author: lid}, true)
	contacts := &fixtureContacts{target: pn}
	s.client.Store.Contacts = contacts
	probe := func() response {
		return s.probePhone(t.Context(), pn.User, func(context.Context, []string) ([]types.IsOnWhatsAppResponse, error) {
			return []types.IsOnWhatsAppResponse{{IsIn: true, PhoneNumber: pn, JID: lid}}, nil
		})
	}
	stored := func() []byte {
		data, err := s.book.historyBytes()
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	snapshot := func(active string) string {
		return s.book.snapshot(s.account, 1, active)["items"].([]summary)[0].Title
	}
	before := stored()
	for _, name := range []string{"", "Anna"} {
		contacts.name = name
		want := firstLabel(name, "+"+pn.User)
		if r := probe(); r["chat"] != thread.ID || r["title"] != want || snapshot("") != "" || snapshot(thread.ID) != want {
			t.Fatal("verified contact name unavailable or leaked to unrelated snapshots")
		}
		if !bytes.Equal(before, stored()) || thread.Title != "" || len(s.book.aliases) != 0 || len(s.book.people) != 0 {
			t.Fatal("phone search changed stored history or address book")
		}
		if snapshot("") != "" || snapshot(thread.ID) != "" {
			t.Fatal("temporary name survived leaving the chat")
		}
	}
	thread.privateHistory = true
	if probe()["chat"] != thread.ID || snapshot(thread.ID) != "" {
		t.Fatal("added an identifying label to a restricted conversation")
	}
	thread.privateHistory = false
	probe()
	thread.lookupTitle.expires = time.Now().Add(-time.Second)
	if snapshot(thread.ID) != "" || thread.lookupTitle != nil {
		t.Fatal("used the title of an expired lookup")
	}
	probe()
	s.book.block(lid)
	if thread.lookupTitle != nil || probe()["error"] != "denied" {
		t.Fatal("forgotten conversation retained a verified title")
	}
}
