package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waE2E"
)

func validMuteDuration(mute bool, seconds uint32) bool {
	return seconds == 0 || mute && (seconds == 8*3600 || seconds == 7*86400)
}

func (s *session) execute(ctx context.Context, req request) response {
	switch req.Op {
	case "call_desktop":
		if !desktopAvailable() {
			return fail("unsupported")
		}
		return s.callDesktop(ctx, req, s.client.IsOnWhatsApp, openWhatsAppDesktop)
	case "reject_call":
		return s.rejectCall(ctx, req.ID)
	case "probe_phone":
		return s.probePhone(ctx, req.Phone, s.client.IsOnWhatsApp)
	case "start_chat":
		return s.startChat(ctx, req, s.client.GetBlocklist, s.client.SendMessage)
	case "group_members":
		_, result := s.loadGroup(ctx, req)
		return result
	case "group_change":
		return s.changeGroup(ctx, req, s.client)
	case "presence":
		return s.presence(ctx, req, s.client)
	case "schedule_target":
		return s.scheduleTarget(req)
	}
	s.mu.Lock()
	if s.probed != nil && !time.Now().Before(s.probed.expires) {
		s.probed = nil
	}
	if s.groupChoice != nil && !time.Now().Before(s.groupChoice.expires) {
		s.groupChoice = nil
	}
	if terminalPhase(s.phase) {
		reason := s.phase
		s.mu.Unlock()
		return fail(reason)
	}
	if s.stopping.Load() {
		s.mu.Unlock()
		return fail("expired")
	}
	if req.Op == "snapshot" {
		defer s.mu.Unlock()
		page := s.book.snapshot(s.account, req.Limit, req.Chat)
		if rows, ok := page["items"].([]summary); ok {
			for i := range rows {
				if thread := s.book.chats[rows[i].ID]; thread != nil {
					rows[i].SelfChat = s.selfChat(thread.chat)
					rows[i].CanObserve = s.canObserve(thread)
					rows[i].MentionVerified = s.mutedMention(thread, rows[i])
					s.markerPermissions(thread, rows[i].States)
				}
				if thread := s.book.chats[rows[i].ID]; thread != nil && len(thread.messages) == 0 {
					_, available := s.olderAnchor(thread)
					rows[i].CanRequestOlder = new(available)
					rows[i].CanRecoverUnread = s.canRecoverUnread(thread)
					rows[i].EmptyReadToken = s.emptyReadToken(thread)
				}
				rows[i].DesktopChat = s.desktopTarget(s.account, rows[i].ID).thread != nil
				if rows[i].Group {
					rows[i].VoiceChat = s.outgoingVoiceGroup(s.account, rows[i].ID) != nil
					if room := s.currentVoiceRoom(s.account, rows[i].ID); room != nil {
						rows[i].VoiceJoin = room.token
					}
				} else {
					rows[i].VoiceChat = s.voice.engine != nil && !s.privatePeer(s.account, rows[i].ID).IsEmpty()
				}
			}
		}
		if s.recovery != "" {
			page["recovery"] = s.recovery
		}
		if s.history.failed.Load() {
			page["cache_error"] = true
		}
		return page
	}
	thread := s.book.chats[req.Chat]
	if thread == nil {
		s.mu.Unlock()
		return fail("unavailable")
	}
	switch req.Op {
	case "history":
		defer s.mu.Unlock()
		result := thread.history(req.Cursor)
		if rows, ok := result["items"].([]message); ok {
			for i := range rows {
				s.actions(thread, &rows[i])
			}
		}
		return result
	case "info":
		defer s.mu.Unlock()
		result := thread.byID[req.ID].info()
		if row, ok := result["message"].(message); ok {
			s.actions(thread, &row)
			result["message"] = row
		}
		return result
	}
	s.mu.Unlock()
	switch req.Op {
	case "older":
		return s.requestOlder(ctx, thread, s.sendPeer)
	case "recover_unread":
		return s.recoverUnread(ctx, thread)
	case "send", "send_poll":
		return s.send(ctx, thread, req, s.client.SendMessage)
	case "forward":
		return s.forwardMessage(ctx, thread, req, s.client.Download, s.client.Upload, s.client.SendMessage)
	case "document", "send_voice":
		return s.sendAttachment(ctx, thread, req, s.client.Upload, s.client.SendMessage)
	case "album":
		return s.sendAlbum(ctx, thread, req, s.client.UploadReader, s.client.SendMessage)
	case "voice", "download":
		return s.downloadAttachment(ctx, thread, req, s.client.Download)
	case "played":
		return s.markPlayed(ctx, thread, req, s.client.GetPrivacySettings)
	case "typing", "recording":
		return s.sendTyping(ctx, thread, req, s.client.SendChatPresence)
	case "edit", "react":
		return s.changeMessage(ctx, thread, req, s.client.SendMessage)
	case "delete", "delete_scopes":
		return s.deleteMessage(ctx, thread, req, s.client.SendAppState, s.client.SendMessage)
	case "read_empty":
		return s.markEmptyRead(ctx, thread, req)
	case "read_message", "read", "unread":
		return s.changeRead(ctx, thread, req)
	case "mute":
		duration := time.Duration(req.Seconds) * time.Second
		patch := appstate.BuildMute(thread.chat, *req.Value, duration)
		until := patch.Mutations[0].Value.GetMuteAction().GetMuteEndTimestamp()
		if err := s.client.SendAppState(ctx, patch); err != nil {
			return networkFailure(err)
		}
		s.mu.Lock()
		thread.muteUntil = muteTime(*req.Value, until)
		thread.muteChanged = true
		s.mu.Unlock()
		return response{"ok": true}
	case "pin":
		return s.changePin(ctx, thread, req, s.client.SendAppState)
	default:
		return fail("unsupported")
	}
}

func (s *session) scheduleTarget(req request) response {
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.book.chats[req.Chat]
	if s.phase != "ready" || s.stopping.Load() || s.account != req.Account || s.account == "" ||
		!s.forwardChat(t, req.Chat) || t.ReadOnly || t.privateHistory || historyAddress(req.Chat) != t.chat ||
		t.Group == user(t.chat) || cleanName(t.Title) == "" {
		return fail("unavailable")
	}
	result := response{"ok": true, "account": s.account, "chat": t.ID, "title": t.Title, "group": t.Group}
	if s.canObserve(t) {
		result["can_observe"] = true
	}
	return result
}

func (thread *conversation) outgoing(req request) (*waE2E.Message, string) {
	if thread.ReadOnly {
		return nil, "readonly"
	}
	if req.ReplyTo == nil {
		return &waE2E.Message{Conversation: &req.Text}, ""
	}
	reply := thread.replyContext(req.ReplyTo)
	if reply == nil {
		return nil, "unavailable"
	}
	return &waE2E.Message{
		ExtendedTextMessage: &waE2E.ExtendedTextMessage{
			Text: &req.Text, ContextInfo: reply,
		},
	}, ""
}

func (thread *conversation) replyContext(id *string) *waE2E.ContextInfo {
	target := thread.byID[*id]
	if target == nil || target.Deleted || target.author.IsEmpty() {
		return nil
	}
	return &waE2E.ContextInfo{
		StanzaID: id, Participant: new(target.author.String()),
		QuotedMessage: &waE2E.Message{Conversation: new(target.Text)},
	}
}

func (s *session) send(ctx context.Context, thread *conversation, req request, send messageSender) response {
	s.mu.Lock()
	if s.book.chats[req.Chat] != thread || s.phase != "ready" {
		s.mu.Unlock()
		return fail("unavailable")
	}
	var msg *waE2E.Message
	var reason string
	if req.Op == "send_poll" {
		if thread.ReadOnly {
			reason = "readonly"
		} else if !req.validPoll() {
			reason = "format"
		} else {
			maximum := 1
			if *req.Value {
				maximum = 0
			}
			msg = s.client.BuildPollCreation(req.Text, *req.Options, maximum)
			req.Text = pollSummary(msg.GetPollCreationMessage())
		}
	} else {
		msg, reason = thread.outgoing(req)
	}
	s.mu.Unlock()
	if reason != "" {
		return fail(reason)
	}
	return s.submitText(ctx, thread, req, msg, send, nil)
}

func (s *session) submitText(ctx context.Context, thread *conversation, req request, msg *waE2E.Message, send messageSender, member *groupMember) response {
	result, err := send(ctx, thread.chat, msg)
	if result.Sender.IsEmpty() {
		result.Sender = s.client.Store.GetJID()
	}
	if err != nil || !s.validMessageAck(ctx, thread.chat, result) {
		return fail("uncertain")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.phase != "ready" || s.stopping.Load() || s.book.chats[req.Chat] != thread || req.Account != "" && req.Account != s.account {
		return fail("uncertain")
	}
	if old := thread.byID[result.ID]; old != nil && (!old.Mine || old.Attachment || old.Text != req.Text) {
		return fail("uncertain")
	}
	mentions := messageMentions(req.Text, msg.GetExtendedTextMessage().GetContextInfo())
	s.book.resolveMentions(mentions)
	thread.confirmSent(&item{message: message{ID: result.ID, Text: req.Text, Time: result.Timestamp.Unix(), Mine: true, ReplyTo: req.ReplyTo},
		author: result.Sender.ToNonAD(), sent: true, mentions: mentions})
	// A matching echo may have reached the thread before the acknowledgement.
	if entry := thread.byID[result.ID]; member != nil && entry != nil && !entry.Deleted &&
		len(entry.mentions) == 1 && entry.mentions[0].jid == member.jid {
		alternate := member.phone
		if member.jid == member.phone {
			alternate = member.lid
		}
		entry.mentions[0].alias = alternate
		if s.book.resolveMentions(entry.mentions) {
			thread.Revision++
		}
	}
	return response{"ok": true, "id": result.ID}
}
