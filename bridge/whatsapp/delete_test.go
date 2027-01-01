package main

import (
	"bytes"
	"context"
	"slices"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestDeleteStrictContract(t *testing.T) {
	raw := `{"op":"delete","account":"11111111111111111111111111111111","chat":"456@s.whatsapp.net","id":"original","scope":"me","delete_revision":"0123456789abcdef0123456789abcdef"}`
	srv := new(server)
	if r, ok := parseRequest([]byte(raw)); !ok || srv.execute(r)["error"] != "offline" {
		t.Fatal("valid delete was rejected")
	}
	for _, bad := range []string{
		`"scope":"me","scope":"everyone"`, `"scope":"everyone","Scope":"me"`, `"scope":"me","text":""`, `"scope":null`, `"scope":"all"`,
		`"scope":"me","op":"delete"`, `"scope":"me","chat":"123@s.whatsapp.net"`, `"scope":"me","id":"other"`, `"scope":"me","delete_revision":null`,
	} {
		data := strings.Replace(raw, `"scope":"me"`, bad, 1)
		if r, ok := parseRequest([]byte(data)); ok && srv.execute(r)["error"] != "format" {
			t.Fatal("accepted ambiguous command", bad)
		}
	}
	r, _ := parseRequest([]byte(raw))
	for _, name := range []string{"", "Everyone", "group", " me"} {
		r.Scope = name
		if srv.execute(r)["error"] != "format" {
			t.Fatal(name)
		}
	}
	r.Scope = "me"
	r.DeleteRevision = strings.Repeat("A", 32)
	if srv.execute(r)["error"] != "format" {
		t.Fatal("uppercase revision")
	}
	if srv.execute(request{Op: "hello", Scope: "me"})["error"] != "format" {
		t.Fatal("unexpected scope")
	}
}

func deleteFixture(t *testing.T, group bool) (*session, *conversation, *item, *item) {
	t.Helper()
	s := offline(t)
	self := types.NewJID("10", types.DefaultUserServer)
	s.client.Store.ID = &self
	s.client.Store.LID = types.NewJID("11", types.HiddenUserServer)
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.event(&events.Connected{})
	peer := types.NewJID("12", types.DefaultUserServer)
	jid := peer
	if group {
		jid = types.NewJID("123-456", types.GroupServer)
	}
	now := time.Now().Unix()
	thread := s.book.ensure(jid, now)
	mine := &item{message: message{ID: "first", Text: "before", Time: now - 5, Mine: true}, author: self, sent: true}
	incoming := &item{message: message{ID: "second", Text: "reply", Time: now}, author: peer}
	thread.insert(mine, false)
	thread.insert(incoming, true)
	return s, thread, mine, incoming
}

func deleteReq(s *session, t *conversation, e *item, scope string) request {
	return request{Op: "delete", Account: s.account, Chat: t.ID, ID: e.ID, Scope: scope, DeleteRevision: s.deleteRevision(t, e)}
}

func TestDeleteRightsAndSelection(t *testing.T) {
	s, c, mine, peer := deleteFixture(t, false)
	rows := s.execute(t.Context(), request{Op: "history", Chat: c.ID})["items"].([]message)
	info := s.execute(t.Context(), request{Op: "info", Chat: c.ID, ID: mine.ID})["message"].(message)
	if !rows[0].CanDeleteMe || !rows[0].CanDeleteEveryone || !rows[1].CanDeleteMe || rows[1].CanDeleteEveryone ||
		!info.CanDeleteEveryone || !callToken.MatchString(info.DeleteRevision) || info.DeleteRevision != rows[0].DeleteRevision ||
		rows[0].DeleteRevision == rows[1].DeleteRevision {
		t.Fatal("incorrect delete rights")
	}
	now := time.Unix(mine.Time, 0)
	for _, age := range []time.Duration{-time.Second, 0, 48*time.Hour - time.Second, 48 * time.Hour} {
		if me, all := s.deleteRights(c, mine, now.Add(age)); !me || all != (age >= 0 && age < 48*time.Hour) {
			t.Fatal(age)
		}
	}
	// Any attempted network action here would call a nil function.
	reject := func(r request, reason string) {
		t.Helper()
		if got := s.deleteMessage(t.Context(), c, r, nil, nil); got["error"] != reason {
			t.Fatal(got)
		}
	}
	reject(deleteReq(s, c, peer, "everyone"), "unsupported")
	req := deleteReq(s, c, mine, "everyone")
	wrong := req
	wrong.Account = strings.Repeat("1", 32)
	reject(wrong, "unavailable")
	wrong = req
	wrong.Chat = "123@s.whatsapp.net"
	reject(wrong, "unavailable")
	wrong = req
	wrong.ID = peer.ID
	reject(wrong, "unavailable")
	c.ReadOnly = true
	reject(req, "unsupported")
	c.ReadOnly = false
	mine.sent = false
	reject(req, "unavailable")
	mine.sent = true
	s.book.locked[c.chat] = true
	reject(req, "unavailable")
	s.book.locked[c.chat] = false
	mine.author = peer.author
	reject(req, "unavailable")
	mine.author = s.client.Store.GetJID()
	mine.Time -= 48 * 3600
	reject(deleteReq(s, c, mine, "everyone"), "unsupported")
	mine.Time += 48 * 3600
	c.applyReaction(mine, "👍", time.Now().UnixMilli())
	mine.deliveryReceipt("peer", "", mine.Time)
	if s.deleteRevision(c, mine) != req.DeleteRevision {
		t.Fatal("unrelated update changed selection")
	}
	c.applyEdit(mine, "after", time.Now().UnixMilli())
	reject(req, "unavailable")
	peer.Attachment = true
	peer.Media = mediaDetails("photo", 50, 0)
	req = deleteReq(s, c, peer, "me")
	peer.Media.Kind = "document"
	reject(req, "unavailable")
	req = deleteReq(s, c, peer, "me")
	peer.download = &mediaDownload{digest: bytes.Repeat([]byte{4}, 32)}
	reject(req, "unavailable")
	for _, self := range []types.JID{s.client.Store.GetJID(), s.client.Store.GetLID()} {
		own := s.book.ensure(self, mine.Time)
		own.insert(mine, false)
		if me, all := s.deleteRights(own, mine, time.Now()); !me || all {
			t.Fatal("self chat")
		}
		if !s.execute(t.Context(), request{Op: "info", Chat: own.ID, ID: mine.ID})["message"].(message).SelfChat ||
			!s.execute(t.Context(), request{Op: "history", Chat: own.ID})["items"].([]message)[0].SelfChat {
			t.Fatal("unmarked own message")
		}
	}
	ownChats := 0
	for _, row := range s.execute(t.Context(), request{Op: "snapshot", Limit: 40})["items"].([]summary) {
		if row.SelfChat {
			ownChats++
			if row.ID == c.ID {
				t.Fatal("misidentified a contact")
			}
		}
	}
	if ownChats != 2 || info.SelfChat || rows[0].SelfChat {
		t.Fatal("self-chat markers")
	}
}

func TestDeleteForMePatchAndEcho(t *testing.T) {
	for _, group := range []bool{false, true} {
		s, c, mine, peer := deleteFixture(t, group)
		for _, e := range []*item{peer, mine} {
			r := deleteReq(s, c, e, "me")
			from, author := "0", "0"
			if e.Mine {
				from = "1"
			} else if group {
				author = e.author.String()
			}
			calls := 0
			patch := func(_ context.Context, p appstate.PatchInfo) error {
				calls++
				if p.Type != appstate.WAPatchRegularHigh || len(p.Mutations) != 1 {
					t.Fatal("wrong collection")
				}
				m := p.Mutations[0]
				v := m.Value.GetDeleteMessageForMeAction()
				if !slices.Equal(m.Index, []string{appstate.IndexDeleteMessageForMe, c.ID, e.ID, from, author}) || m.Version != 3 ||
					v.DeleteMedia == nil || v.GetDeleteMedia() || v.GetMessageTimestamp() != e.Time {
					t.Fatal("wrong mutation")
				}
				if calls == 1 {
					return context.DeadlineExceeded
				}
				if group {
					s.event(&events.DeleteForMe{ChatJID: c.chat, MessageID: e.ID, Action: v, IsFromMe: e.Mine})
				}
				return nil
			}
			if got := s.deleteMessage(t.Context(), c, r, patch, nil); got["error"] != "uncertain" || calls != 1 || c.byID[e.ID] != e {
				t.Fatal(got)
			}
			got := s.deleteMessage(t.Context(), c, r, patch, nil)
			if got["ok"] != true || got["scope"] != "me" || got["id"] != r.ID || got["account"] != r.Account || got["chat"] != r.Chat ||
				got["echo_observed"] != group || len(got) != 6 || calls != 2 || c.byID[e.ID] != nil || c.Unread != 0 || c.Preview != nil {
				t.Fatal(got)
			}
			if got := s.deleteMessage(t.Context(), c, r, patch, nil); got["error"] != "unavailable" || calls != 2 {
				t.Fatal(got)
			}
		}
	}
}

func TestSelfDeleteForMeDoesNotAssumeOtherDevicesAppliedThePatch(t *testing.T) {
	for _, lidFirst := range []bool{false, true} {
		for _, echo := range []bool{false, true} {
			s, other, mine, _ := deleteFixture(t, false)
			phone, lid := s.client.Store.GetJID(), s.client.Store.GetLID()
			first, second := phone, lid
			if lidFirst {
				first, second = lid, phone
			}
			own := s.book.ensure(first, mine.Time)
			own.insert(mine, false)
			s.book.link(first, second)
			r := deleteReq(s, own, mine, "me")
			patch := func(_ context.Context, p appstate.PatchInfo) error {
				if echo {
					s.event(&events.DeleteForMe{ChatJID: second, MessageID: mine.ID, IsFromMe: true,
						Action: p.Mutations[0].Value.GetDeleteMessageForMeAction()})
				}
				return nil
			}
			got := s.deleteMessage(t.Context(), own, r, patch, nil)
			if got["ok"] != true || got["echo_observed"] != echo || own.byID[mine.ID] != nil {
				t.Fatalf("lidFirst=%v echo=%v: %v", lidFirst, echo, got)
			}
			s.event(sampleEvent(second, mine.ID, mine.Time))
			if own.byID[mine.ID] != nil || other.byID[mine.ID] != mine {
				t.Fatal("stale copy or unrelated chat")
			}
		}
	}
}

func TestDeleteEveryoneOnlyAfterExactAcknowledgment(t *testing.T) {
	for _, mode := range []string{"offline", "other chat", "other id", "other sender", "changed", "echo", "ok"} {
		t.Run(mode, func(t *testing.T) {
			s, c, mine, peer := deleteFixture(t, true)
			r := deleteReq(s, c, mine, "everyone")
			calls := 0
			send := func(_ context.Context, j types.JID, m *waE2E.Message, extra ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
				calls++
				p := m.GetProtocolMessage()
				key := p.GetKey()
				if j != c.chat || len(extra) != 1 || extra[0].ID == "" || p.GetType() != waE2E.ProtocolMessage_REVOKE ||
					key.GetID() != mine.ID || !key.GetFromMe() || key.GetRemoteJID() != c.ID || key.GetParticipant() != "" {
					t.Fatal("wrong revoke target")
				}
				ack := whatsmeow.SendResponse{ID: extra[0].ID, Chat: c.chat, Sender: mine.author, Timestamp: time.Now()}
				switch mode {
				case "offline":
					return ack, context.DeadlineExceeded
				case "other chat":
					ack.Chat = peer.author
				case "other id":
					ack.ID = "other"
				case "other sender":
					ack.Sender = peer.author
				case "changed":
					c.applyEdit(mine, "edit", time.Now().UnixMilli())
				case "echo":
					s.event(&events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: c.chat, Sender: mine.author, IsFromMe: true}}, Message: m})
				}
				return ack, nil
			}
			got := s.deleteMessage(t.Context(), c, r, nil, send)
			success := mode == "ok" || mode == "echo"
			if calls != 1 || got["ok"] != success || c.byID[mine.ID] == nil || c.byID[mine.ID].Deleted != success || c.byID[peer.ID] != peer ||
				!success && got["error"] != "uncertain" || success && got["scope"] != "everyone" {
				t.Fatal(got)
			}
			if success {
				row := got["message"].(message)
				if !row.Deleted || row.ID != mine.ID || !row.Mine || row.Time != mine.Time || row.Text != "" || !row.CanDeleteMe || row.CanDeleteEveryone ||
					!callToken.MatchString(row.DeleteRevision) || row.DeleteRevision == r.DeleteRevision {
					t.Fatal("missing or unsafe marker")
				}
			}
		})
	}
}

func TestDeleteResistsDelayedCopiesAndPreservesOtherChats(t *testing.T) {
	s, c, mine, peer := deleteFixture(t, false)
	alt := types.NewJID("122", types.HiddenUserServer)
	s.book.link(c.chat, alt)
	s.event(&events.DeleteForMe{ChatJID: c.chat, MessageID: peer.ID, FromFullSync: true,
		Timestamp: time.Unix(peer.Time-1, 0), Action: &waSyncAction.DeleteMessageForMeAction{MessageTimestamp: new(peer.Time - 1)}})
	if c.byID[peer.ID] == nil {
		t.Fatal("stale full sync removed a live row")
	}
	got := s.deleteMessage(t.Context(), c, deleteReq(s, c, peer, "me"), func(context.Context, appstate.PatchInfo) error { return nil }, nil)
	if got["ok"] != true {
		t.Fatal(got)
	}
	data, err := s.book.historyBytes()
	if err != nil || bytes.Contains(data, []byte(peer.ID)) || bytes.Contains(data, []byte(peer.Text)) {
		t.Fatal("retained deleted contents", err)
	}
	s.book, err = parseHistory(data)
	if err != nil {
		t.Fatal(err)
	}
	for _, jid := range []types.JID{c.chat, alt} {
		s.event(sampleEvent(jid, peer.ID, peer.Time))
		s.event(&events.HistorySync{Data: &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{
			ID: new(jid.String()), UnreadCount: new(uint32(1)), LastMsgTimestamp: new(uint64(peer.Time)),
			Messages: []*waHistorySync.HistorySyncMsg{{Message: &waWeb.WebMessageInfo{
				Key: &waCommon.MessageKey{ID: &peer.ID, RemoteJID: new(jid.String()), FromMe: new(false)}, MessageTimestamp: new(uint64(peer.Time)),
				Message: &waE2E.Message{Conversation: &peer.Text},
			}}},
		}}}})
	}
	thread := s.book.lookup(c.chat)
	if thread.byID[peer.ID] != nil || thread.byID[mine.ID] == nil || thread.Unread != 0 || thread.Preview != nil {
		t.Fatal("deleted row returned")
	}
	other := types.NewJID("345", types.DefaultUserServer)
	s.event(sampleEvent(other, peer.ID, peer.Time))
	if s.book.lookup(other).byID[peer.ID] == nil {
		t.Fatal("different chat blocked")
	}
	s.event(sampleEvent(c.chat, "fresh", peer.Time+1))
	if thread.byID["fresh"] == nil || thread.Unread != 1 {
		t.Fatal("fresh message blocked")
	}
}

func TestDeleteLateAliasAndSelfChatConflict(t *testing.T) {
	s, c, mine, peer := deleteFixture(t, false)
	other := types.NewJID("99", types.HiddenUserServer)
	s.book.markDeleted(other, peer.ID)
	if c.byID[peer.ID] == nil {
		t.Fatal("unrelated address")
	}
	s.book.link(c.chat, other)
	if c.byID[peer.ID] != nil || c.byID[mine.ID] != mine {
		t.Fatal("late link ignored")
	}
	conflict := types.NewJID("999", types.HiddenUserServer)
	s.book.link(conflict, s.client.Store.GetJID())
	if s.selfChat(conflict) {
		t.Fatal("alias overrode the account LID")
	}
	s.client.Store.LID = types.EmptyJID
	if !s.selfChat(conflict) {
		t.Fatal("missing verified self alias")
	}
}
