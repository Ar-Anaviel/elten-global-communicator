package main

import (
	"context"
	"testing"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func pendingGroup(t *testing.T) (*session, *waHistorySync.Conversation, *waWeb.WebMessageInfo) {
	t.Helper()
	s := passiveReads(t)
	me := parseAddress("111@s.whatsapp.net")
	s.client.Store.ID = &me
	t.Cleanup(func() { s.client.Store.ID = nil })
	s.phase = "ready"
	s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
		t.Fatal("unexpected peer request")
		return whatsmeow.SendResponse{}, nil
	}
	group := "1234-5678@g.us"
	w := &waWeb.WebMessageInfo{
		Key:              &waCommon.MessageKey{RemoteJID: new(group), ID: new("incomplete"), FromMe: new(false), Participant: new("222@lid")},
		MessageTimestamp: new(uint64(120)), Status: waWeb.WebMessageInfo_DELIVERY_ACK.Enum(),
		MessageStubType: waWeb.WebMessageInfo_CIPHERTEXT.Enum(),
	}
	return s, &waHistorySync.Conversation{ID: new(group), LastMsgTimestamp: new(uint64(120)), UnreadCount: new(uint32(1)),
		Messages: []*waHistorySync.HistorySyncMsg{{Message: w}}}, w
}

func syncPendingGroup(s *session, raw *waHistorySync.Conversation) *conversation {
	s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{raw}})
	return s.book.lookup(parseAddress(raw.GetID()))
}

func phoneText(t *testing.T, s *session, w *waWeb.WebMessageInfo) *events.Message {
	t.Helper()
	copy := &waWeb.WebMessageInfo{Key: w.Key, MessageTimestamp: w.MessageTimestamp, Status: w.Status,
		Message: &waE2E.Message{Conversation: new("text")}}
	e, err := s.client.ParseWebMessage(types.EmptyJID, copy)
	if err != nil {
		t.Fatal(err)
	}
	e.UnavailableRequestID = "lookup"
	return e
}

func TestRecoverSingleMissingGroupMessage(t *testing.T) {
	s, raw, w := pendingGroup(t)
	raw.Messages = append(raw.Messages, &waHistorySync.HistorySyncMsg{Message: &waWeb.WebMessageInfo{
		Key: &waCommon.MessageKey{ID: new("older-service")}, MessageTimestamp: new(uint64(90)),
	}})
	thread := syncPendingGroup(s, raw)
	srv := &server{active: s}
	req := request{Op: "recover_unread", Chat: thread.ID}
	if srv.execute(request{Op: req.Op, Chat: thread.ID, ID: "caller"})["error"] != "format" {
		t.Fatal("accepted a caller-supplied message ID")
	}
	row := s.execute(t.Context(), request{Op: "snapshot", Limit: 10})["items"].([]summary)[0]
	if !row.CanRecoverUnread || row.Unread != 1 || row.CanRequestOlder == nil || *row.CanRequestOlder || len(thread.messages) != 0 {
		t.Fatal("missing or misleading placeholder state")
	}
	sent := 0
	s.sendPeer = func(_ context.Context, msg *waE2E.Message) (whatsmeow.SendResponse, error) {
		sent++
		rows := msg.GetProtocolMessage().GetPeerDataOperationRequestMessage().GetPlaceholderMessageResendRequest()
		if len(rows) != 1 {
			t.Fatal("not a single peer lookup")
		}
		k := rows[0].GetMessageKey()
		if k.GetID() != w.Key.GetID() || k.GetRemoteJID() != thread.ID || k.GetParticipant() != w.Key.GetParticipant() || k.GetFromMe() {
			t.Fatal("incorrect target")
		}
		unrelated := phoneText(t, s, w)
		unrelated.UnavailableRequestID = "another-request"
		unrelated.Message.Conversation = new("wrong")
		s.event(unrelated)
		s.event(phoneText(t, s, w)) // Answer before local acknowledgement.
		return whatsmeow.SendResponse{ID: "lookup"}, nil
	}
	if r := srv.execute(req); r["ok"] != true {
		t.Fatalf("lookup failed: %v", r)
	}
	s.event(phoneText(t, s, w))
	if sent != 1 || len(thread.messages) != 1 || thread.messages[0].Text != "text" || !thread.messages[0].Unread ||
		thread.Unread != 1 || thread.missingUnread != nil || srv.execute(req)["error"] != "unavailable" {
		t.Fatal("duplicate, stale or incorrectly counted result")
	}
}

func TestDoNotRequestUnknownOrRestrictedRows(t *testing.T) {
	for _, scenario := range []string{"count", "unknown", "system", "revoked", "disappearing", "private", "withheld", "locked", "unavailable", "participant", "self", "other", "read", "newer", "unrelated", "deleted", "secret", "view-once", "multiple"} {
		t.Run(scenario, func(t *testing.T) {
			s, raw, w := pendingGroup(t)
			group := parseAddress(raw.GetID())
			switch scenario {
			case "count":
				raw.Messages = nil
			case "unknown":
				w.MessageStubType = nil
			case "system":
				w.MessageStubParameters = []string{"sender_drop"}
			case "revoked":
				w.MessageStubType = waWeb.WebMessageInfo_REVOKE.Enum()
			case "disappearing":
				w.EphemeralDuration = new(uint32(7))
			case "private":
				raw.EphemeralExpiration = new(uint32(60))
			case "withheld":
				raw.Acp2HistoryWithheld = new(true)
			case "locked":
				raw.Locked = new(true)
			case "unavailable":
				s.event(&events.UndecryptableMessage{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: group}, ID: w.Key.GetID()}, IsUnavailable: true})
			case "participant":
				w.Participant = new("333@lid")
			case "self":
				w.Key.Participant = new("111@s.whatsapp.net")
			case "other":
				w.Key.RemoteJID = new("555@g.us")
			case "read":
				w.Status = waWeb.WebMessageInfo_READ.Enum()
			case "newer":
				raw.LastMsgTimestamp = new(uint64(121))
			case "unrelated":
				w.Key.Participant = nil
			case "deleted":
				s.event(&events.DeleteForMe{ChatJID: group, MessageID: w.Key.GetID(), FromFullSync: true})
			case "secret":
				w.RevokeMessageTimestamp = new(uint64(123))
			case "view-once":
				w.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{ViewOnce: new(true)}}
			case "multiple":
				raw.Messages = append(raw.Messages, raw.Messages[0])
			}
			thread := syncPendingGroup(s, raw)
			if thread != nil && s.canRecoverUnread(thread) {
				t.Fatal("unsafe request was offered")
			}
			if s.execute(t.Context(), request{Op: "recover_unread", Chat: group.String()})["error"] != "unavailable" {
				t.Fatal("invalid lookup")
			}
			if (scenario == "count" || scenario == "newer") && thread.Unread != 1 {
				t.Fatal("lost unseen count")
			}
		})
	}
}

func TestGroupPhoneCopyRejectsMismatchesAndRaces(t *testing.T) {
	for _, scenario := range []string{"sender", "chat", "time", "id", "expired", "view-once", "owner", "private", "delete", "revoke", "live", "read"} {
		t.Run(scenario, func(t *testing.T) {
			s, raw, w := pendingGroup(t)
			thread := syncPendingGroup(s, raw)
			s.sendPeer = func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error) {
				e := phoneText(t, s, w)
				switch scenario {
				case "sender":
					e.Info.Sender = parseAddress("333@lid")
				case "chat":
					e.Info.Chat = parseAddress("888@g.us")
				case "time":
					e.SourceWebMsg.MessageTimestamp = new(uint64(121))
				case "id":
					e.Info.ID = "other"
				case "expired":
					e.SourceWebMsg.EphemeralDuration = new(uint32(1))
				case "view-once":
					e.IsViewOnce = true
				case "owner":
					s.client.Store.ID = new(parseAddress("456@s.whatsapp.net"))
				case "private":
					thread.privateHistory = true
				case "delete":
					s.event(&events.DeleteForMe{ChatJID: thread.chat, MessageID: w.Key.GetID()})
				case "revoke":
					s.event(&events.Message{Info: e.Info, Message: &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_REVOKE.Enum(), Key: w.Key}}})
				case "live":
					live := phoneText(t, s, w)
					live.UnavailableRequestID = ""
					s.event(live)
				case "read":
					e.SourceWebMsg.Status = waWeb.WebMessageInfo_READ.Enum()
				}
				s.event(e)
				return whatsmeow.SendResponse{ID: "lookup"}, nil
			}
			result := s.recoverUnread(t.Context(), thread)
			if scenario == "live" || scenario == "read" {
				if result["ok"] != true || len(thread.messages) != 1 || thread.messages[0].Unread != (scenario == "live") || (thread.Unread == 1) != (scenario == "live") {
					t.Fatal("retry or linked read was counted incorrectly")
				}
				return
			}
			if result["ok"] == true || len(thread.messages) != 0 || s.mediaReplies != nil {
				t.Fatal("accepted an invalid copy or leaked a receiver")
			}
			if scenario == "delete" || scenario == "revoke" {
				if syncPendingGroup(s, raw).missingUnread != nil {
					t.Fatal("stale sync revived a deleted message")
				}
			}
		})
	}
}

func TestOlderPagesRespectPrivateHistory(t *testing.T) {
	s, raw, w := pendingGroup(t)
	thread := syncPendingGroup(s, raw)
	thread.privateHistory = true
	thread.oldest = &types.MessageInfo{MessageSource: types.MessageSource{Chat: thread.chat}, ID: "boundary", Timestamp: phoneText(t, s, w).Info.Timestamp}
	if _, ok := s.olderAnchor(thread); ok {
		t.Fatal("private history offered")
	}
	raw.Messages[0].Message = phoneText(t, s, w).SourceWebMsg
	sync := &waHistorySync.HistorySync{SyncType: waHistorySync.HistorySync_ON_DEMAND.Enum(), Conversations: []*waHistorySync.Conversation{raw}}
	s.syncHistory(sync)
	thread.privateHistory = false
	raw.Acp2HistoryWithheld = new(true)
	s.syncHistory(sync)
	if len(thread.messages) != 0 {
		t.Fatal("private history imported")
	}
	raw.Acp2HistoryWithheld = nil
	s.syncHistory(sync)
	if len(thread.messages) != 1 {
		t.Fatal("ordinary history blocked")
	}
}
