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

func mediaWebCopy(chat types.JID, source *events.Message) *waWeb.WebMessageInfo {
	return &waWeb.WebMessageInfo{
		Key:              &waCommon.MessageKey{RemoteJID: new(chat.String()), FromMe: new(source.Info.IsFromMe), ID: new(source.Info.ID)},
		MessageTimestamp: new(uint64(source.Info.Timestamp.Unix())), Message: source.Message,
		Status: waWeb.WebMessageInfo_SERVER_ACK.Enum(),
	}
}

func TestRestoredMediaSyncAliases(t *testing.T) {
	for _, mode := range []string{"own-lid-to-pn", "own-pn-to-lid", "peer-pn-to-lid", "unrelated-self", "locked", "wrong-size", "wrong-chat"} {
		t.Run(mode, func(t *testing.T) {
			own := mode != "peer-pn-to-lid"
			s, thread, req, source, _ := restoredMedia(t, own)
			entry := thread.byID[req.ID]
			me := types.NewJID("900", types.HiddenUserServer)
			other := types.NewJID("901", types.HiddenUserServer)
			s.client.Store.LID = me
			chat := thread.chat
			if mode == "own-pn-to-lid" || mode == "peer-pn-to-lid" {
				s.client.Store.LIDs = fixtureAliases{pn: thread.chat, lid: other}
				chat = other
			} else {
				entry.author = me
			}
			web := mediaWebCopy(chat, source)
			switch mode {
			case "unrelated-self":
				web.OriginalSelfAuthorUserJIDString = new("111@s.whatsapp.net")
			case "locked":
				s.book.block(thread.chat)
			case "wrong-size":
				web.Message.AudioMessage.FileLength = new(uint64(48))
			case "wrong-chat":
				web.Key.RemoteJID = new("4321@s.whatsapp.net")
			}
			oldAuthor := entry.author
			s.syncHistory(&waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{{
				ID: new(chat.String()), Messages: []*waHistorySync.HistorySyncMsg{{Message: web}},
			}}})
			want := mode == "own-lid-to-pn" || mode == "own-pn-to-lid" || mode == "peer-pn-to-lid"
			if (entry.download != nil) != want || entry.author != oldAuthor {
				t.Fatal("incorrect alias match")
			}
			if want && (len(s.book.chats) != 1 || len(thread.messages) != 1 || thread.size != entry.contentSize()) {
				t.Fatal("duplicate or miscounted attachment")
			}
		})
	}
}

func TestRestoredMediaGroupDoesNotAcceptAnotherGroupOrParticipant(t *testing.T) {
	for _, mode := range []string{"alias", "different-group", "different-author"} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, source, _ := restoredMedia(t, false)
			row := *thread.byID[req.ID]
			old := &row
			group := types.NewJID("111-222", types.GroupServer)
			other := types.NewJID("901", types.HiddenUserServer)
			target := s.book.ensure(group, old.Time)
			target.insert(old, false)
			s.client.Store.LIDs = fixtureAliases{pn: old.author, lid: other}
			web := mediaWebCopy(group, source)
			web.Participant = new(other.String())
			switch mode {
			case "different-group":
				web.Key.RemoteJID = new("111-333@g.us")
			case "different-author":
				web.Participant = new("902@lid")
			}
			response, err := s.client.ParseWebMessage(types.EmptyJID, web)
			if err != nil {
				t.Fatal(err)
			}
			alias := s.phoneMediaAlias(t.Context(), group, old.author, response)
			s.mu.Lock()
			s.restoreMediaCopy(target, old, decode(response), response.Info.Chat, alias)
			s.mu.Unlock()
			if (old.download != nil) != (mode == "alias") {
				t.Fatal("incorrect group or participant")
			}
		})
	}
}

func TestRestoredMediaPhoneAliases(t *testing.T) {
	for _, mode := range []string{"voice", "incoming", "archive-only", "no-mapping", "conflict", "store-conflict", "separate-chat", "locked", "account-changed"} {
		t.Run(mode, func(t *testing.T) {
			own := mode == "voice"
			s, thread, req, source, get := restoredMedia(t, own)
			entry := thread.byID[req.ID]
			me := types.NewJID("900", types.HiddenUserServer)
			other := types.NewJID("901", types.HiddenUserServer)
			s.client.Store.LID = me
			s.client.Store.LIDs = fixtureAliases{pn: thread.chat, lid: other}
			switch mode {
			case "archive-only":
				s.client.Store.LIDs = nil
				s.book.link(thread.chat, other)
			case "no-mapping":
				s.client.Store.LIDs = nil
			case "conflict":
				s.book.link(thread.chat, types.NewJID("902", types.HiddenUserServer))
			case "store-conflict":
				s.book.link(thread.chat, other)
				s.client.Store.LIDs = fixtureAliases{pn: thread.chat, lid: types.NewJID("902", types.HiddenUserServer)}
			case "separate-chat":
				s.book.ensure(other, 100)
			}
			event, err := s.client.ParseWebMessage(types.EmptyJID, mediaWebCopy(other, source))
			if err != nil {
				t.Fatal(err)
			}
			event.UnavailableRequestID = "request"
			asked := 0
			s.sendPeer = func(ctx context.Context, message *waE2E.Message) (whatsmeow.SendResponse, error) {
				asked++
				key := message.GetProtocolMessage().GetPeerDataOperationRequestMessage().GetPlaceholderMessageResendRequest()[0].GetMessageKey()
				if key.GetRemoteJID() != req.Chat || key.GetFromMe() != own {
					t.Fatal("changed the original request")
				}
				switch mode {
				case "locked":
					s.book.block(other)
				case "account-changed":
					s.client.Store.ID = new(types.NewJID("999", types.DefaultUserServer))
				}
				s.event(event)
				return whatsmeow.SendResponse{ID: "request"}, nil
			}
			before := len(s.book.aliases)
			result := s.downloadAttachment(t.Context(), thread, req, get)
			want := mode == "voice" || mode == "incoming" || mode == "archive-only"
			if asked != 1 || result["ok"] != want || (entry.download != nil) != want || len(s.book.aliases) != before {
				t.Fatal("unexpected transfer or identity change", result["error"])
			}
		})
	}
}

type retryAliases struct {
	fixtureAliases
	oneWay   bool
	onLookup func(context.Context)
}

func (a retryAliases) GetLIDForPN(ctx context.Context, pn types.JID) (types.JID, error) {
	a.onLookup(ctx)
	return a.fixtureAliases.GetLIDForPN(ctx, pn)
}

func (a retryAliases) GetPNForLID(ctx context.Context, lid types.JID) (types.JID, error) {
	if a.oneWay {
		return types.EmptyJID, nil
	}
	return a.fixtureAliases.GetPNForLID(ctx, lid)
}

func TestMediaRetryLocalAliases(t *testing.T) {
	for _, mode := range []string{
		"direct", "reverse", "direct-sender", "sender-only", "group", "wrong-group", "wrong-member",
		"missing-member", "wrong-sender", "unknown", "one-way", "store-conflict", "archive-conflict",
		"separate-chat", "locked", "replaced-request", "replaced-entry", "changed-account", "cancelled",
	} {
		t.Run(mode, func(t *testing.T) {
			s, thread, req, original, _ := restoredMedia(t, false)
			pn, lid := thread.chat, types.NewJID("901", types.HiddenUserServer)
			switch mode {
			case "group", "wrong-group", "wrong-member", "missing-member":
				thread = s.book.ensure(types.NewJID("111-222", types.GroupServer), 100)
			case "reverse":
				s.book.forget(thread)
				thread = s.book.ensure(lid, 100)
				original.Info.Chat, original.Info.Sender = lid, lid
			}
			thread.insert(decode(original), false)
			entry := thread.byID[req.ID]
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			pending := &pendingMediaRetry{
				ctx: ctx,
				info: types.MessageInfo{
					MessageSource: types.MessageSource{
						Chat: thread.chat, Sender: entry.author, IsGroup: thread.chat.Server == types.GroupServer,
					},
					ID: entry.ID,
				},
				reply: make(chan *events.MediaRetry, 1),
			}
			s.mediaRetry = pending
			event := &events.MediaRetry{ChatID: lid, MessageID: entry.ID}
			if pending.info.IsGroup {
				event.ChatID, event.SenderID = thread.chat, lid
			}
			store := fixtureAliases{pn: pn, lid: lid}
			other := types.NewJID("902", types.HiddenUserServer)
			switch mode {
			case "reverse":
				event.ChatID = pn
			case "direct-sender":
				event.SenderID = lid
			case "sender-only":
				event.ChatID, event.SenderID = pn, lid
			case "wrong-group":
				event.ChatID = types.NewJID("111-333", types.GroupServer)
			case "wrong-sender", "wrong-member":
				event.SenderID = other
			case "missing-member":
				event.SenderID = types.EmptyJID
			case "unknown":
				store = fixtureAliases{}
			case "one-way", "store-conflict":
				s.book.link(pn, lid)
				if mode == "store-conflict" {
					store.lid = other
				}
			case "archive-conflict":
				s.book.link(pn, other)
			}
			before := len(s.book.aliases)
			lookedUp := false
			s.client.Store.LIDs = retryAliases{store, mode == "one-way", func(lookup context.Context) {
				if lookup != ctx || !s.mu.TryLock() {
					t.Fatal("lookup needs the request context and an unlocked session")
				}
				defer s.mu.Unlock()
				lookedUp = true
				switch mode {
				case "separate-chat":
					s.book.ensure(lid, 100)
				case "locked":
					s.book.block(lid)
				case "replaced-request":
					replacement := *pending
					s.mediaRetry = &replacement
				case "replaced-entry":
					replacement := *entry
					thread.byID[entry.ID] = &replacement
				case "changed-account":
					s.client.Store.ID = new(types.NewJID("999", types.DefaultUserServer))
				case "cancelled":
					cancel()
				}
			}}
			s.receiveMediaRetry(event)
			want := mode == "direct" || mode == "reverse" || mode == "direct-sender" || mode == "sender-only" || mode == "group"
			if (len(pending.reply) == 1) != want || len(s.book.aliases) != before ||
				!lookedUp && mode != "wrong-group" && mode != "missing-member" {
				t.Fatal("unexpected media retry identity or lookup", len(pending.reply), lookedUp)
			}
		})
	}
}
