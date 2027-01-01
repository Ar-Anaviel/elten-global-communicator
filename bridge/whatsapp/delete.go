package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
)

// encoding/json accepts case-insensitive keys, duplicate fields and null.
// For a destructive command require exactly one explicit value per field.
func unambiguousDelete(raw []byte, op string) bool {
	d := json.NewDecoder(bytes.NewReader(raw))
	want := map[string]bool{"op": true, "account": true, "chat": true, "id": true, "scope": true, "delete_revision": true}
	if op == "delete_scopes" {
		delete(want, "scope")
	}
	return exactFields(d, want)
}

func exactFields(d *json.Decoder, want map[string]bool) bool {
	if t, err := d.Token(); err != nil || t != json.Delim('{') {
		return false
	}
	for d.More() {
		key, _ := d.Token()
		field, _ := key.(string)
		if !want[field] {
			return false
		}
		delete(want, field)
		val, err := d.Token()
		_, text := val.(string)
		_, flag := val.(bool)
		if err != nil || field == "value" && !flag || field != "value" && !text {
			return false
		}
	}
	return len(want) == 0
}

func (r request) validDelete() bool {
	return r == (request{Op: r.Op, Account: r.Account, Chat: r.Chat, ID: r.ID, Scope: r.Scope, DeleteRevision: r.DeleteRevision}) &&
		callToken.MatchString(r.Account) && callToken.MatchString(r.DeleteRevision) && validID(r.ID) &&
		!historyAddress(r.Chat).IsEmpty() && (r.Op == "delete" && (r.Scope == "me" || r.Scope == "everyone") ||
		r.Op == "delete_scopes" && r.Scope == "")
}

func (s *session) selfChat(chat types.JID) bool {
	if !user(chat) || s.self(chat) {
		return user(chat)
	}
	// Never let an inconsistent link override a known account identifier.
	alt := s.book.aliases[chat]
	return chat.Server == types.HiddenUserServer && s.client.Store.GetLID().IsEmpty() && user(alt) &&
		s.self(alt) && s.book.aliases[alt] == chat
}

// WhatsApp's documented two days. There is no revoke window in whatsmeow.
func withinRevokeWindow(e *item, now time.Time) bool {
	age := now.Sub(time.Unix(e.Time, 0))
	return age >= 0 && age < 48*time.Hour
}

// No administrator rights are inferred from the ability to send to a group.
func (s *session) deleteRights(t *conversation, e *item, now time.Time) (bool, bool) {
	if s.phase != "ready" || s.stopping.Load() || !callToken.MatchString(s.account) ||
		t == nil || !s.forwardChat(t, t.ID) || historyAddress(t.ID) != t.chat ||
		!s.identifiedTarget(t, e) || t.byID[e.ID] != e || e.Time <= 0 || unixTime(e.Time) != e.Time ||
		historyAddress(e.author.String()) != e.author || e.Attachment != (e.Media != nil) || !e.Deleted && e.Media == nil && e.Text == "" ||
		s.book.deleted(t.chat, e.ID) {
		return false, false
	}
	alt := s.book.aliases[t.chat]
	return true, !e.Deleted && e.Mine && !t.ReadOnly && !s.selfChat(t.chat) && !(user(alt) && s.self(alt)) && withinRevokeWindow(e, now)
}

// A session-bound selection, independent of read receipts, reactions and
// pagination. Only the opaque revision may leave this process.
func (s *session) deleteRevision(t *conversation, e *item) string {
	if s.deleteSecret == ([32]byte{}) {
		rand.Read(s.deleteSecret[:])
	}
	mac := hmac.New(sha256.New, s.deleteSecret[:])
	var digest []byte
	var selector string
	if e.Attachment {
		selector = e.mediaToken()
	}
	if e.download != nil {
		digest = e.download.digest
	}
	_ = json.NewEncoder(mac).Encode([]any{s.account, t.ID, e.ID, e.author.String(), e.Mine, e.Time, e.Deleted,
		e.Text, e.displayText(), e.Edited, e.editMS, e.ReplyTo, e.mentionIDs(), e.Media, selector, digest})
	return hex.EncodeToString(mac.Sum(nil)[:16])
}

// IndexDeleteMessageForMe uses the author only for an incoming group
// message. A message deletion does not opt in to deleting downloaded media.
func deleteForMePatch(t *conversation, e *item) appstate.PatchInfo {
	fromMe, participant := "0", "0"
	if e.Mine {
		fromMe = "1"
	} else if t.chat.Server == types.GroupServer {
		participant = e.author.String()
	}
	return appstate.PatchInfo{
		Type: appstate.WAPatchRegularHigh,
		Mutations: []appstate.MutationInfo{{
			Index:   []string{appstate.IndexDeleteMessageForMe, t.ID, e.ID, fromMe, participant},
			Version: 3,
			Value: &waSyncAction.SyncActionValue{DeleteMessageForMeAction: &waSyncAction.DeleteMessageForMeAction{
				DeleteMedia: new(false), MessageTimestamp: new(e.Time),
			}},
		}},
	}
}

func (s *session) deleteMessage(ctx context.Context, t *conversation, r request, patch sendPatch, send messageSender) response {
	if !r.validDelete() {
		return fail("format")
	}
	s.mu.Lock()
	if ctx.Err() != nil || t == nil || t.ID != r.Chat || s.account != r.Account {
		s.mu.Unlock()
		return fail("unavailable")
	}
	e := t.byID[r.ID]
	me, everyone := s.deleteRights(t, e, time.Now())
	if !me || e.ID != r.ID || s.deleteRevision(t, e) != r.DeleteRevision {
		s.mu.Unlock()
		return fail("unavailable")
	}
	if e.Deleted && r.Scope != "me" {
		s.mu.Unlock()
		return fail("unsupported")
	}
	if r.Op == "delete_scopes" || r.Scope == "everyone" && !e.Mine && t.Group {
		me, everyone = s.groupDeletion(ctx, t, e, r)
		if !me {
			s.mu.Unlock()
			return fail("unavailable")
		}
		if r.Op == "delete_scopes" {
			s.mu.Unlock()
			return response{"ok": true, "account": r.Account, "chat": r.Chat, "id": r.ID, "delete_revision": r.DeleteRevision,
				"can_delete_me": true, "can_delete_everyone": everyone}
		}
	}
	if r.Scope == "everyone" && !everyone {
		s.mu.Unlock()
		return fail("unsupported")
	}
	chat := t.chat
	if r.Scope == "me" {
		change := deleteForMePatch(t, e)
		s.mu.Unlock()
		if patch(ctx, change) != nil {
			return fail("uncertain")
		}
	} else {
		author, participant := types.EmptyJID, ""
		if !e.Mine {
			author, participant = e.author, e.author.String()
		}
		revoke := s.client.BuildRevoke(chat, author, r.ID)
		key := revoke.GetProtocolMessage().GetKey()
		if key.GetID() != r.ID || key.GetRemoteJID() != r.Chat || key.GetFromMe() != e.Mine || key.GetParticipant() != participant {
			s.mu.Unlock()
			return fail("unsupported")
		}
		id := s.client.GenerateMessageID()
		s.mu.Unlock()
		ack, err := send(ctx, chat, revoke, whatsmeow.SendRequestExtra{ID: id})
		if err != nil || ack.ID != id || !s.validMessageAck(ctx, chat, ack) {
			return fail("uncertain")
		}
	}

	s.mu.Lock()
	// A synchronized echo can arrive before the acknowledgment. It must
	// never become an instruction to remove a replacement or another chat.
	current := t.byID[r.ID]
	echo := r.Scope == "everyone" && current != nil && current.Deleted && current.author == e.author && current.Mine == e.Mine && current.Time == e.Time
	if s.phase != "ready" || s.stopping.Load() || s.account != r.Account || s.book.chats[r.Chat] != t ||
		t.chat != chat || t.ID != r.Chat || current != nil && !echo && (current != e || s.deleteRevision(t, e) != r.DeleteRevision) ||
		current == nil && !s.book.deleted(chat, r.ID) {
		s.mu.Unlock()
		return fail("uncertain")
	}
	out := response{"ok": true, "account": r.Account, "chat": r.Chat, "id": r.ID, "scope": r.Scope}
	if r.Scope == "me" {
		out["echo_observed"] = current == nil
		s.book.markDeleted(chat, r.ID)
	} else if current != nil {
		s.book.markRevoked(chat, current)
		if marker := t.byID[r.ID]; marker != nil && marker.Deleted {
			row := marker.view()
			s.actions(t, &row)
			out["message"] = row
		}
	}
	s.mu.Unlock()
	// Do not leave an acknowledged deletion waiting for the 30-second
	// timer, even when a previous checkpoint is being written.
	if s.saved() && !s.checkpointHistory() {
		return fail("uncertain")
	}
	return out
}
