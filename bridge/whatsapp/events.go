package main

import (
	"cmp"
	"slices"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func content(msg *waE2E.Message) (string, *mediaInfo, *waE2E.ContextInfo) {
	if protectedContent(msg) {
		return "", nil, nil
	}
	switch {
	case msg.GetPollCreationMessage() != nil || msg.GetPollCreationMessageV2() != nil || msg.GetPollCreationMessageV3() != nil:
		poll := cmp.Or(msg.GetPollCreationMessage(), msg.GetPollCreationMessageV2(), msg.GetPollCreationMessageV3())
		return pollSummary(poll), nil, poll.GetContextInfo()
	case msg.GetExtendedTextMessage() != nil:
		part := msg.GetExtendedTextMessage()
		return part.GetText(), nil, part.GetContextInfo()
	case msg.GetImageMessage() != nil:
		part := msg.GetImageMessage()
		return part.GetCaption(), mediaDetails("photo", part.GetFileLength(), 0), part.GetContextInfo()
	case msg.GetVideoMessage() != nil || msg.GetPtvMessage() != nil:
		part := msg.GetVideoMessage()
		if part == nil {
			part = msg.GetPtvMessage()
		}
		kind := "video"
		if part.GetGifPlayback() {
			kind = "animation"
		}
		return part.GetCaption(), mediaDetails(kind, part.GetFileLength(), part.GetSeconds()), part.GetContextInfo()
	case msg.GetDocumentMessage() != nil:
		part := msg.GetDocumentMessage()
		media := mediaDetails("document", part.GetFileLength(), 0)
		media.Name = documentName(part.GetFileName())
		return part.GetCaption(), media, part.GetContextInfo()
	case msg.GetAudioMessage() != nil:
		part := msg.GetAudioMessage()
		kind := "audio"
		if part.GetPTT() {
			kind = "voice"
		}
		return "", mediaDetails(kind, part.GetFileLength(), part.GetSeconds()), part.GetContextInfo()
	case msg.GetStickerMessage() != nil:
		part := msg.GetStickerMessage()
		return "", mediaDetails("sticker", part.GetFileLength(), 0), part.GetContextInfo()
	default:
		return msg.GetConversation(), nil, nil
	}
}

func decode(event *events.Message) *item {
	return decodeFor(event, nil)
}

func mentionsSelf(info *waE2E.ContextInfo, self func(types.JID) bool) bool {
	if self != nil {
		for _, raw := range info.GetMentionedJID() {
			if jid := parseAddress(raw); user(jid) && self(jid) {
				return true
			}
		}
	}
	return false
}

func decodeFor(event *events.Message, self func(types.JID) bool) *item {
	info := event.Info
	if protectedEvent(event) || event.IsEdit || !validID(info.ID) || unixTime(info.Timestamp.Unix()) == 0 {
		return nil
	}
	text, media, contextInfo := content(event.Message)
	if (media == nil && text == "") || contextInfo.GetExpiration() != 0 {
		return nil
	}
	entry := &item{
		message: message{ID: info.ID, Sender: cleanName(info.PushName), Text: limited(text, maxTextBytes),
			Mine: info.IsFromMe, Time: info.Timestamp.Unix(), Attachment: media != nil, Media: media},
		author:  info.Sender.ToNonAD(),
		forward: sourceForwarding(event, contextInfo),
	}
	if media != nil && (event.IsAudioSticker || event.IsLottieSticker) {
		media.Kind = "sticker"
		media.Name = ""
	} else if media != nil {
		entry.download = downloadMetadata(event.Message, media)
	}
	entry.mentions = messageMentions(entry.Text, contextInfo)
	if !entry.Mine {
		entry.mentioned = mentionsSelf(contextInfo, self)
	}
	if id := contextInfo.GetStanzaID(); validID(id) && id != entry.ID &&
		(contextInfo.GetRemoteJID() == "" || parseAddress(contextInfo.GetRemoteJID()) == info.Chat.ToNonAD()) {
		entry.ReplyTo = &id
		if !entry.Mine && self != nil {
			peer := parseAddress(contextInfo.GetParticipant())
			entry.repliesToMe = user(peer) && self(peer)
		}
	}
	for _, reaction := range event.SourceWebMsg.GetReactions() {
		key := reaction.GetKey()
		if key.GetFromMe() && validID(key.GetID()) && reaction.Text != nil &&
			(key.GetRemoteJID() == "" || parseAddress(key.GetRemoteJID()) == info.Chat.ToNonAD()) {
			entry.setReaction(reaction.GetText(), reaction.GetSenderTimestampMS())
		}
	}
	if info.IsFromMe {
		entry.Sender = ""
		entry.sent = event.SourceWebMsg == nil || event.SourceWebMsg.GetStatus() >= waWeb.WebMessageInfo_SERVER_ACK
		switch event.SourceWebMsg.GetStatus() {
		case waWeb.WebMessageInfo_READ, waWeb.WebMessageInfo_PLAYED:
			entry.Status = "READ"
		case waWeb.WebMessageInfo_DELIVERY_ACK:
			entry.Status = "DELIVERED"
		}
	}
	return entry
}

func (s *session) self(jid types.JID) bool {
	id := jid.ToNonAD()
	return id == s.client.Store.GetJID().ToNonAD() || id == s.client.Store.GetLID().ToNonAD()
}

func orderedHistoryRows(raw *waHistorySync.Conversation) []*waHistorySync.HistorySyncMsg {
	if len(raw.GetMessages()) < 2 {
		return raw.GetMessages()
	}
	rows := slices.Clone(raw.GetMessages())
	unknownOrder := make(map[uint64]bool)
	for _, row := range rows {
		if row == nil || row.MsgOrderID == nil {
			unknownOrder[row.GetMessage().GetMessageTimestamp()] = true
		}
	}
	slices.SortStableFunc(rows, func(a, b *waHistorySync.HistorySyncMsg) int {
		left, right := a.GetMessage().GetMessageTimestamp(), b.GetMessage().GetMessageTimestamp()
		if left != right || unknownOrder[left] {
			return cmp.Compare(left, right)
		}
		return cmp.Compare(a.GetMsgOrderID(), b.GetMsgOrderID())
	})
	return rows
}

func (thread *conversation) reconcileHistoryOrder(rows []*waHistorySync.HistorySyncMsg, matched []*item) {
	for start, end := 0, 0; start < len(rows); start = end {
		stamp := rows[start].GetMessage().GetMessageTimestamp()
		end = start + 1
		for end < len(rows) && rows[end].GetMessage().GetMessageTimestamp() == stamp {
			end++
		}
		if end-start < 2 {
			continue
		}
		first, found := slices.BinarySearchFunc(thread.messages, int64(stamp), func(entry *item, time int64) int {
			return cmp.Compare(entry.Time, time)
		})
		after := first + end - start
		if !found || after > len(thread.messages) || thread.messages[after-1].Time != int64(stamp) ||
			after < len(thread.messages) && thread.messages[after].Time == int64(stamp) {
			continue
		}
		current, ordered := thread.messages[first:after], matched[start:end]
		if slices.Equal(current, ordered) || !thread.completeHistoryTie(rows[start:end], ordered) {
			continue
		}
		copy(current, ordered)
		thread.Revision++
		if after == len(thread.messages) {
			thread.refreshPreview()
		}
	}
}

func (thread *conversation) completeHistoryTie(rows []*waHistorySync.HistorySyncMsg, entries []*item) bool {
	seen := make(map[*item]bool, len(entries))
	for i, entry := range entries {
		if entry == nil || entry.live || entry.Deleted || thread.byID[entry.ID] != entry || seen[entry] ||
			entry.Time != int64(rows[i].GetMessage().GetMessageTimestamp()) ||
			i > 0 && rows[i-1].GetMsgOrderID() >= rows[i].GetMsgOrderID() {
			return false
		}
		seen[entry] = true
	}
	return true
}

func unreadIDs(raw *waHistorySync.Conversation, rows []*waHistorySync.HistorySyncMsg) (map[string]bool, int) {
	remaining := int(raw.GetUnreadCount())
	if remaining == 0 {
		return nil, 0
	}
	if len(rows) == 0 || raw.GetLastMsgTimestamp() > rows[len(rows)-1].GetMessage().GetMessageTimestamp() {
		return nil, remaining
	}
	ids := make(map[string]bool)
	for _, wrapped := range slices.Backward(rows) {
		web := wrapped.GetMessage()
		if web.GetKey().GetFromMe() {
			continue
		}
		if web.GetStatus() < waWeb.WebMessageInfo_READ {
			ids[web.GetKey().GetID()] = true
		}
		remaining--
		if remaining == 0 {
			break
		}
	}
	// Preserve the unseen portion of a partial sync. Within this page, only
	// imported incoming messages can contribute to the visible unread count.
	return ids, remaining
}

func (s *session) syncHistory(data *waHistorySync.HistorySync) {
	s.historyProfiles(data)
	older := data.GetSyncType() == waHistorySync.HistorySync_ON_DEMAND
	if len(data.GetConversations()) > 0 && (data.GetSyncType() == waHistorySync.HistorySync_RECENT || data.GetSyncType() == waHistorySync.HistorySync_FULL) {
		s.mu.Lock()
		s.recovery = ""
		s.mu.Unlock()
	}
	defer s.refreshPins()
	defer func() {
		s.mu.Lock()
		s.book.refreshNames()
		s.mu.Unlock()
	}()
	resolved := make(map[types.JID]bool)
	resolve := func(jid types.JID) {
		jid = jid.ToNonAD()
		if !user(jid) || resolved[jid] {
			return
		}
		resolved[jid] = true
		p, alt := s.localProfile(jid, types.EmptyJID)
		s.mu.Lock()
		s.book.link(jid, alt)
		s.book.put(jid, p)
		s.mu.Unlock()
	}
	for _, raw := range data.GetConversations() {
		if s.stopping.Load() || s.ctx.Err() != nil {
			return
		}
		jid := parseAddress(raw.GetID())
		if raw.GetArchived() && validChat(jid) && !raw.GetLocked() {
			s.mu.Lock()
			if state := s.book.pinFor(jid); state != nil && state.archiveTime.IsZero() {
				state.archived = true
			}
			s.mu.Unlock()
		}
		if !validChat(jid) || raw.GetLocked() || raw.GetArchived() || raw.GetPnhDuplicateLidThread() || raw.GetTerminated() {
			continue
		}
		title := cleanName(raw.GetDisplayName(), raw.GetName(), raw.GetUsername())
		resolve(jid)
		stamp := unixTime(int64(max(raw.GetLastMsgTimestamp(), raw.GetConversationTimestamp())))
		s.mu.Lock()
		if jid.Server == types.GroupServer {
			if s.book.groupNames[jid] == "" {
				s.book.setGroupName(jid, title)
			}
		} else if !s.book.locked[jid] {
			s.book.put(jid, profile{title: title})
		}
		thread := s.book.lookup(jid)
		if !older {
			thread = s.book.ensure(jid, stamp)
		} else if !s.allowPhoneHistory(thread) || raw.GetEphemeralExpiration() > 0 ||
			raw.GetAcp2HistoryWithheld() || raw.GetAcp2Setting().GetEnabled() {
			s.mu.Unlock()
			continue
		}
		hasHistory := thread != nil && len(thread.messages) > 0
		if thread != nil {
			if !older && stamp >= thread.syncedAt {
				thread.syncedAt = stamp
				if raw.Pinned != nil && thread.pinTime.IsZero() {
					thread.pinValue = new(raw.GetPinned() > 0)
				}
				if raw.Archived != nil && thread.archiveTime.IsZero() {
					thread.archived = raw.GetArchived()
				}
				thread.disappearing = raw.GetEphemeralExpiration() > 0
				if raw.LimitSharing != nil {
					thread.sharingLimited = raw.GetLimitSharing()
				}
				if raw.Acp2Setting != nil || raw.GetAcp2HistoryWithheld() {
					thread.privateHistory = raw.GetAcp2Setting().GetEnabled() || raw.GetAcp2HistoryWithheld()
				}
				thread.ReadOnly = raw.GetReadOnly() || raw.GetSuspended() || raw.GetEphemeralExpiration() > 0
				if !thread.muteChanged {
					thread.muteUntil = muteTime(raw.GetMuteEndTime() != 0, int64(raw.GetMuteEndTime()))
				}
			}
		}
		s.mu.Unlock()
		if thread == nil {
			continue
		}
		pageEnd := stamp
		rows := orderedHistoryRows(raw)
		var matched []*item
		if hasHistory && len(rows) > 1 {
			matched = make([]*item, len(rows))
		}
		for i, wrapped := range rows {
			if s.stopping.Load() || s.ctx.Err() != nil {
				return
			}
			web := wrapped.GetMessage()
			pageEnd = max(pageEnd, unixTime(int64(web.GetMessageTimestamp())))
			if s.historyRevoke(jid, web) {
				continue
			}
			if web.GetMessage() == nil {
				continue
			}
			event, err := s.client.ParseWebMessage(jid, web)
			if err != nil || event == nil {
				continue
			}
			if protocol := event.Message.GetProtocolMessage(); protocol != nil && protocol.GetType() == waE2E.ProtocolMessage_REVOKE {
				s.receiveRevoke(event)
				continue
			}
			entry := decodeFor(event, s.self)
			if entry == nil {
				continue
			}
			for _, m := range entry.mentions {
				resolve(m.jid)
			}
			s.historyReactions(entry, jid, web, resolve)
			if entry.Mine {
				for _, receipt := range web.GetUserReceipt() {
					if s.stopping.Load() {
						return
					}
					sender := parseAddress(receipt.GetUserJID())
					if !user(sender) || s.self(sender) {
						continue
					}
					resolve(sender)
					s.mu.Lock()
					peer := s.book.recipient(sender)
					name := s.book.name(peer)
					if at := receipt.GetReceiptTimestamp(); at > 0 {
						entry.deliveryReceipt(peer.String(), name, at)
					}
					if readAt := receipt.GetReadTimestamp(); readAt > 0 {
						entry.readReceipt(peer.String(), name, readAt)
					} else if receipt.GetPlayedTimestamp() > 0 {
						entry.Status = "READ"
					}
					s.mu.Unlock()
				}
			} else {
				resolve(entry.author)
			}
			s.mu.Lock()
			if s.book.chats[thread.ID] != thread || older && !s.allowPhoneHistory(thread) {
				s.mu.Unlock()
				break
			}
			if s.book.deleted(jid, entry.ID) {
				s.mu.Unlock()
				continue
			}
			if !entry.Mine {
				if s.book.people[entry.author].push == "" {
					s.book.put(entry.author, profile{push: entry.Sender})
				}
				entry.Sender = s.book.name(entry.author)
			}
			if s.book.revoked(jid, entry) {
				thread.insert(entry.marker(), false)
				s.mu.Unlock()
				continue
			}
			if old := thread.byID[entry.ID]; old != nil && old.author != entry.author && old.download == nil && entry.download != nil {
				// ParseWebMessage uses the enclosing chat instead of the
				// message key. Check both before accepting an alternate author.
				if remote := web.GetKey().GetRemoteJID(); remote == "" || s.sameMediaPeer(jid, parseAddress(remote), mediaAlias{}) {
					s.restoreMediaCopy(thread, old, entry, jid, mediaAlias{})
				}
			}
			s.book.resolveMentions(entry.mentions)
			thread.insert(entry, false)
			if matched != nil && wrapped.MsgOrderID != nil {
				if stored := thread.byID[entry.ID]; stored != nil && stored.Mine == entry.Mine && stored.author == entry.author {
					matched[i] = stored
				}
			}
			s.mu.Unlock()
		}
		if matched != nil {
			s.mu.Lock()
			if s.book.chats[thread.ID] == thread && (!older || s.allowPhoneHistory(thread)) {
				thread.reconcileHistoryOrder(rows, matched)
			}
			s.mu.Unlock()
		}
		if !older {
			ids, missing := unreadIDs(raw, rows)
			s.mu.Lock()
			if s.book.chats[thread.ID] != thread {
				s.mu.Unlock()
				continue
			}
			// A partial page may omit both chat timestamps. Its count must
			// not overwrite a newer tail restored from the local cache.
			if !thread.readChanged && thread.syncedAt == stamp && pageEnd >= thread.Time {
				if raw.MarkedAsUnread != nil && thread.manualUnread != raw.GetMarkedAsUnread() {
					thread.manualUnread = raw.GetMarkedAsUnread()
					thread.Revision++
				}
				if raw.UnreadCount != nil {
					thread.Unread = missing
					for _, entry := range thread.messages {
						if unread := !entry.Deleted && !entry.Mine && ids[entry.ID]; entry.Unread != unread {
							entry.Unread = unread
							thread.Revision++
						}
						if entry.Unread {
							thread.Unread++
						}
					}
					s.trackUnreadPlaceholder(thread, raw)
				}
			}
			thread.reconcileHistoryReads()
			s.book.applyPendingReads(thread)
			s.mu.Unlock()
		}
	}
}

func (s *session) incoming(event *events.Message) {
	// Peer copies belong only to the operation that requested them. Never
	// insert a late response as a new, unread or previously deleted message.
	if event.UnavailableRequestID != "" {
		s.mu.Lock()
		select {
		case s.mediaReplies <- event:
		default:
		}
		s.mu.Unlock()
		return
	}
	if event.Info.Chat.Server == types.GroupServer {
		if protocol := event.Message.GetProtocolMessage(); protocol != nil && protocol.GetType() == waE2E.ProtocolMessage_REVOKE {
			s.excludePlaceholder(event.Info.Chat, protocol.GetKey().GetID(), 0)
		} else if protectedEvent(event) || event.IsEdit {
			s.excludePlaceholder(event.Info.Chat, event.Info.ID, 0)
		}
	}
	if !validChat(event.Info.Chat) || event.IsViewOnce || event.IsViewOnceV2 || event.IsViewOnceV2Extension {
		return
	}
	if event.Message.GetReactionMessage() != nil || event.Message.GetEncReactionMessage() != nil {
		s.incomingReaction(event)
		return
	}
	if protocol := event.Message.GetProtocolMessage(); protocol != nil {
		if protocol.GetType() == waE2E.ProtocolMessage_REVOKE {
			s.receiveRevoke(event)
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		thread := s.book.lookup(event.Info.Chat)
		if thread == nil {
			return
		}
		switch protocol.GetType() {
		case waE2E.ProtocolMessage_LIMIT_SHARING:
			if protocol.GetLimitSharing() != nil && protocol.GetLimitSharing().SharingLimited != nil {
				thread.sharingLimited = protocol.GetLimitSharing().GetSharingLimited()
				thread.Revision++
			}
			return
		case waE2E.ProtocolMessage_ACP2_SETTING:
			if protocol.GetAcp2Setting() != nil && protocol.GetAcp2Setting().Enabled != nil {
				thread.privateHistory = protocol.GetAcp2Setting().GetEnabled()
				thread.Revision++
			}
			return
		case waE2E.ProtocolMessage_EPHEMERAL_SETTING:
			if protocol.GetEphemeralExpiration() != 0 {
				thread.disappearing = true
				thread.ReadOnly = true
				thread.Revision++
			}
			return
		}
		old := thread.byID[protocol.GetKey().GetID()]
		if old == nil || old.Deleted || old.author != event.Info.Sender.ToNonAD() {
			return
		}
		switch protocol.GetType() {
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			text, media, contextInfo := content(protocol.GetEditedMessage())
			if text != "" && media == nil && !old.Attachment && !protectedEvent(event) && contextInfo.GetExpiration() == 0 {
				stamp := protocol.GetTimestampMS()
				if stamp == 0 {
					stamp = event.Info.Timestamp.UnixMilli()
				}
				text = limited(text, maxTextBytes)
				mentions := messageMentions(text, contextInfo)
				s.book.resolveMentions(mentions)
				if thread.applyEdit(old, text, stamp, mentions...) {
					old.mentioned = !old.Mine && mentionsSelf(contextInfo, s.self)
					old.forward.merge(sourceForwarding(event, contextInfo))
					old.forward.Restricted = old.forward.Restricted || sharingRestricted(protocol.GetEditedMessage())
				}
			}
		}
		return
	}
	if event.IsEphemeral {
		s.mu.Lock()
		if thread := s.book.lookup(event.Info.Chat); thread != nil {
			thread.disappearing = true
			thread.ReadOnly = true
		}
		s.mu.Unlock()
		return
	}
	entry := decodeFor(event, s.self)
	if entry == nil {
		return
	}
	peer, alt := entry.author, event.Info.SenderAlt
	if entry.Mine {
		peer, alt = event.Info.Chat, event.Info.RecipientAlt
	}
	s.loadMentionProfiles(entry.mentions)
	p, alt := s.localProfile(peer, alt)
	p.push = firstLabel(entry.Sender, p.push)
	s.mu.Lock()
	defer s.mu.Unlock()
	linked := s.book.link(peer, alt)
	if s.book.deleted(event.Info.Chat, entry.ID) {
		return
	}
	if s.book.put(peer, p) || linked {
		s.book.refreshNames()
	}
	thread := s.book.ensure(event.Info.Chat, entry.Time)
	if thread == nil {
		return
	}
	if !entry.Mine {
		entry.Sender = s.book.name(entry.author)
	}
	if s.book.revoked(thread.chat, entry) {
		thread.insert(entry.marker(), false)
		return
	}
	if !entry.Mine && thread.ID == s.book.typing.active {
		s.book.typing.stop(entry.author, alt)
	}
	old := thread.byID[entry.ID]
	confirmed := entry.Mine && entry.sent && (old == nil || old.Mine && !old.sent)
	s.book.resolveMentions(entry.mentions)
	thread.insert(entry, true)
	if confirmed {
		thread.readAfterSend(thread.byID[entry.ID], false)
	}
	if thread.byID[entry.ID] == entry {
		s.book.applyPendingReads(thread)
	}
}

func (s *session) receipt(event *events.Receipt) {
	own := event.IsFromMe || (!event.Sender.IsEmpty() && s.self(event.Sender))
	if event.Type == types.ReceiptTypeReadSelf || event.Type == types.ReceiptTypePlayedSelf ||
		(own && (event.Type == types.ReceiptTypeRead || event.Type == types.ReceiptTypePlayed)) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if own {
			s.book.link(event.Chat, event.RecipientAlt)
		}
		played := event.Type == types.ReceiptTypePlayedSelf || event.Type == types.ReceiptTypePlayed
		for _, id := range event.MessageIDs {
			s.book.observeRead(readEvidence{chat: event.Chat.ToNonAD(), id: id, receipt: true, played: played})
		}
		return
	}
	if own || !user(event.Sender) {
		return
	}
	switch event.Type {
	case types.ReceiptTypeRead, types.ReceiptTypePlayed, types.ReceiptTypeDelivered:
	default:
		return
	}
	p, alt := s.localProfile(event.Sender, event.SenderAlt)
	s.mu.Lock()
	defer s.mu.Unlock()
	linked := s.book.link(event.Sender, alt)
	if s.book.put(event.Sender, p) || linked {
		s.book.refreshNames()
	}
	sender := s.book.recipient(event.Sender)
	thread := s.book.lookup(event.Chat)
	if thread == nil {
		return
	}
	id, name, at := sender.String(), s.book.name(sender), event.Timestamp.Unix()
	for _, messageID := range event.MessageIDs {
		if entry := thread.byID[messageID]; entry != nil && !entry.Deleted && entry.Mine {
			var changed bool
			if event.Type == types.ReceiptTypeDelivered {
				changed = entry.deliveryReceipt(id, name, at)
			} else {
				if event.Type == types.ReceiptTypeRead {
					changed = entry.readReceipt(id, name, at)
				}
				if entry.editMS == 0 && entry.status() != "READ" {
					entry.Status = "READ"
					changed = true
				}
			}
			if changed {
				thread.Revision++
			}
		}
	}
}
