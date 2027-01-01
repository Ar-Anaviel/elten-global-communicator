package main

import (
	"bytes"
	"context"
	"encoding/json"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func senderRevoke(chat, sender types.JID, id string, stamp int64) *events.Message {
	return &events.Message{
		Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: chat, Sender: sender, IsGroup: chat.Server == types.GroupServer},
			ID: "envelope", Edit: types.EditAttributeSenderRevoke, Timestamp: time.Unix(stamp, 0)},
		Message: &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_REVOKE.Enum(),
			Key: &waCommon.MessageKey{RemoteJID: new(chat.String()), ID: new(id), FromMe: new(true)}}},
	}
}

func TestRevokeRedactsAllViewsAndCanOnlyBeRemovedForMe(t *testing.T) {
	s, c, mine, peer := deleteFixture(t, false)
	peer.Sender = "Remote"
	before := peer.contentSize()
	peer.Text = "private-original"
	peer.Attachment = true
	peer.Media = mediaDetails("voice", 100, 5)
	peer.Media.Name = "private-name"
	peer.download = &mediaDownload{path: "private-media-path", key: bytes.Repeat([]byte{9}, 32)}
	peer.ReplyTo = &mine.ID
	peer.Reaction = "👍"
	peer.Edited = true
	peer.reactions = map[string]peerReaction{mine.author.String(): {Emoji: "❤️", Name: "private-label", Stamp: 1}}
	peer.forwardToken = "private-token"
	c.size += peer.contentSize() - before
	r := deleteReq(s, c, peer, "me")
	event := senderRevoke(c.chat, peer.author, peer.ID, peer.Time+99)
	event.Message.ProtocolMessage.Key.RemoteJID = new(mine.author.String()) // private key from the other person's perspective
	s.event(event)
	marker := c.byID[peer.ID]
	if marker == nil || !marker.Deleted || marker == peer || marker.download != nil || marker.forwardToken != "" ||
		c.Unread != 0 || c.size != mine.contentSize() || len(c.messages) != 2 || c.messages[1] != marker {
		t.Fatal("failed to replace in place")
	}
	revision := c.Revision
	s.event(event)
	if c.Revision != revision {
		t.Fatal("repeated revoke changed the row")
	}
	if s.targetOK(c, marker) || s.canForward(c, marker) || s.canDownloadMedia(c, marker) || c.replyContext(&peer.ID) != nil {
		t.Fatal("marker is actionable")
	}
	history := s.execute(t.Context(), request{Op: "history", Chat: c.ID})
	info := s.execute(t.Context(), request{Op: "info", Chat: c.ID, ID: peer.ID})
	snapshot := s.execute(t.Context(), request{Op: "snapshot", Chat: c.ID, Limit: 40})
	row := history["items"].([]message)[1]
	details := info["message"].(message)
	summary := snapshot["items"].([]summary)[0]
	state := (*summary.States)[1]
	if !row.Deleted || row.Mine || row.Time != peer.Time || row.ID != peer.ID || row.Sender != peer.Sender || row.Text != "" || row.Edited || row.Attachment ||
		row.Media != nil || row.Voice || row.CanEdit || row.CanReact || row.Forwardable || row.Downloadable || row.Reaction != "" || len(row.Reactions) != 0 ||
		row.ReplyTo != nil || row.Unread || !row.CanDeleteMe || row.CanDeleteEveryone || !callToken.MatchString(row.DeleteRevision) ||
		r.DeleteRevision == row.DeleteRevision || !details.Deleted || details.DeleteRevision != row.DeleteRevision || info["status"] != nil ||
		summary.PreviewKind != "deleted" || summary.PreviewText != "" || !state.Deleted || !state.CanDeleteMe || state.DeleteRevision != row.DeleteRevision {
		t.Fatal("incorrect marker contract")
	}
	packed, err := s.book.historyBytes()
	if err != nil {
		t.Fatal(err)
	}
	wire, err := json.Marshal([]response{history, info, snapshot})
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"private-", "👍", "❤️", peer.Text} {
		if bytes.Contains(packed, []byte(secret)) || bytes.Contains(wire, []byte(secret)) {
			t.Fatal("deleted content retained")
		}
	}
	if got := s.deleteMessage(t.Context(), c, r, nil, nil); got["error"] != "unavailable" {
		t.Fatal("stale confirmation")
	}
	r.DeleteRevision = row.DeleteRevision
	r.Scope = "everyone"
	if got := s.deleteMessage(t.Context(), c, r, nil, nil); got["error"] != "unsupported" {
		t.Fatal("second revoke")
	}
	r.Scope = "me"
	if got := s.deleteMessage(t.Context(), c, r, func(context.Context, appstate.PatchInfo) error { return nil }, nil); got["ok"] != true || c.byID[peer.ID] != nil {
		t.Fatal("local removal")
	}
	s.event(event)
	s.event(sampleEvent(c.chat, peer.ID, peer.Time))
	if c.byID[peer.ID] != nil {
		t.Fatal("local removal lost")
	}
}

func TestRevokeBeforeOriginalAndAfterRestart(t *testing.T) {
	s, c, _, peer := deleteFixture(t, false)
	id := "deferred"
	s.event(senderRevoke(c.chat, peer.author, id, peer.Time+200))
	if c.byID[id] != nil {
		t.Fatal("used the revoke time as the message time")
	}
	for i := 0; i < 2; i++ {
		packed, err := s.book.historyBytes()
		if err != nil {
			t.Fatal(err)
		}
		s.book, err = parseHistory(packed)
		if err != nil {
			t.Fatal(err)
		}
		s.event(sampleEvent(c.chat, id, peer.Time+1))
		c = s.book.lookup(c.chat)
		marker := c.byID[id]
		if marker == nil || !marker.Deleted || marker.Text != "" || marker.Time != peer.Time+1 || marker.Unread {
			t.Fatal("late copy restored the body")
		}
	}
	s.event(&events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Sender: peer.author, Chat: c.chat}}, Message: &waE2E.Message{
		ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_MESSAGE_EDIT.Enum(), Key: &waCommon.MessageKey{ID: &id}, TimestampMS: new(time.Now().UnixMilli()), EditedMessage: &waE2E.Message{Conversation: new("late edit")}},
	}})
	if c.byID[id].Text != "" || c.byID[id].Edited {
		t.Fatal("late edit restored the body")
	}
}

func TestRevokeGroupSenderAndAdminEvidence(t *testing.T) {
	for _, mode := range []string{"wrong chat", "forged admin", "wrong participant", "missing participant", "admin", "author", "my own"} {
		t.Run(mode, func(t *testing.T) {
			s, c, mine, peer := deleteFixture(t, true)
			admin := types.NewJID("144", types.HiddenUserServer)
			event := senderRevoke(c.chat, admin, peer.ID, peer.Time+10)
			event.Info.Edit = types.EditAttributeAdminRevoke
			key := event.Message.ProtocolMessage.Key
			key.FromMe = new(false)
			key.Participant = new(peer.author.String())
			target := peer
			switch mode {
			case "wrong chat":
				key.RemoteJID = new("333@g.us")
			case "forged admin":
				event.Info.Edit = types.EditAttributeEmpty
			case "wrong participant":
				key.Participant = new("333@lid")
			case "missing participant":
				key.Participant = nil
			case "my own":
				target = mine
				key.ID = &mine.ID
				key.Participant = new(mine.author.String())
			case "author":
				event = senderRevoke(c.chat, peer.author, peer.ID, peer.Time+10)
			}
			s.event(event)
			after := c.byID[target.ID]
			want := mode == "admin" || mode == "author" || mode == "my own"
			if after == nil || after.Deleted != want || after.Time != target.Time || after.author != target.author || after.Mine != target.Mine ||
				!want && after.Text != target.Text {
				t.Fatal("wrong revoke target")
			}
		})
	}
}

func TestRevokeHistoryStubAndDelayedBody(t *testing.T) {
	s, c, _, peer := deleteFixture(t, false)
	id := "history-item"
	web := &waWeb.WebMessageInfo{Key: &waCommon.MessageKey{RemoteJID: &c.ID, ID: &id, FromMe: new(false)}, MessageTimestamp: new(uint64(peer.Time + 1)),
		MessageStubType: waWeb.WebMessageInfo_REVOKE.Enum(), Message: &waE2E.Message{Conversation: new("original")}}
	sync := func() {
		s.event(&events.HistorySync{Data: &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{
			ID: &c.ID, UnreadCount: new(uint32(1)), LastMsgTimestamp: web.MessageTimestamp,
			Messages: []*waHistorySync.HistorySyncMsg{{Message: web}},
		}}}})
	}
	sync()
	web.MessageStubType = nil
	sync()
	if marker := c.byID[id]; marker == nil || !marker.Deleted || marker.Text != "" || marker.Unread || marker.Time != peer.Time+1 {
		t.Fatal("missing history marker")
	}
	s.book.markDeleted(c.chat, id)
	web.MessageStubType = waWeb.WebMessageInfo_REVOKE.Enum()
	sync()
	if c.byID[id] != nil {
		t.Fatal("history restored a hidden marker")
	}
}

func TestRevokeGroupSenderAliasCanArriveAfterBothEvents(t *testing.T) {
	s, c, _, peer := deleteFixture(t, true)
	alt := types.NewJID("990", types.HiddenUserServer)
	s.event(senderRevoke(c.chat, alt, peer.ID, peer.Time+1))
	if c.byID[peer.ID].Deleted {
		t.Fatal("unconfirmed author")
	}
	s.book.link(peer.author, alt)
	s.book.refreshNames()
	if marker := c.byID[peer.ID]; marker == nil || !marker.Deleted || marker.Time != peer.Time || marker.author != peer.author {
		t.Fatal("late sender alias failed to revoke")
	}
}
