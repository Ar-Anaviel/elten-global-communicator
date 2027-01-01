package main

import (
	"slices"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Only evidence already received from WhatsApp belongs here. None of these
// paths sends receipts, changes app state or dismisses a manual reminder
// merely because we inferred a read from a reply.
func (thread *conversation) readBefore(stamp int64, historyOnly bool) {
	if stamp <= 0 || thread.Unread == 0 {
		return
	}
	for _, row := range thread.messages {
		if row.Time >= stamp {
			break
		}
		if row.Time > 0 && (!historyOnly || !row.live) {
			thread.clearUnread(row)
		}
	}
	// A partial page's omitted rows are also older only if both its last
	// known activity and the oldest retained row precede the boundary.
	if !historyOnly && thread.Unread > 0 && thread.syncedAt > 0 && thread.syncedAt < stamp &&
		len(thread.messages) > 0 && thread.messages[0].Time < stamp {
		known := 0
		for _, row := range thread.messages {
			if row.Unread {
				known++
			}
		}
		if thread.Unread > known {
			thread.Unread = known
			thread.readChanged = true
			thread.Revision++
		}
	}
}

func (thread *conversation) readAfterSend(sent *item, historyOnly bool) {
	if sent == nil || !sent.Mine || !sent.sent {
		return
	}
	// Timestamps have second precision. Equal times alone cannot establish
	// that a message was visible when this device or another device replied.
	thread.readBefore(sent.Time, historyOnly)
}

func (thread *conversation) reconcileHistoryReads() {
	// Also repairs pre-existing caches made before outgoing messages were
	// considered. Never use a pending or failed send as a read boundary.
	for _, row := range slices.Backward(thread.messages) {
		if row.Mine && row.sent {
			thread.readAfterSend(row, true)
			return
		}
	}
}

// Keep only bounded, chat-scoped metadata if a receipt precedes its chat,
// phone number / LID mapping or history page. No placeholder conversations.
type readEvidence struct {
	chat            types.JID
	id              string
	messageTime     int64
	actionMS        int64
	receipt, played bool
	unread, replay  bool
	directionKnown  bool
	mine            bool
	exactMarker     bool
}

func (a *archive) forgetReads(chat types.JID) {
	chat = chat.ToNonAD()
	a.pendingReads = slices.DeleteFunc(a.pendingReads, func(r readEvidence) bool {
		return r.chat == chat || r.chat == a.aliases[chat]
	})
}

func (a *archive) observeRead(r readEvidence) {
	if !validChat(r.chat) || a.locked[r.chat] || !validID(r.id) {
		return
	}
	if t := a.lookup(r.chat); t != nil && t.applyRead(r) {
		return
	}
	if len(a.pendingReads) >= maxMessages {
		a.pendingReads = slices.Delete(a.pendingReads, 0, 1)
	}
	a.pendingReads = append(a.pendingReads, r)
}

func (a *archive) applyPendingReads(t *conversation) {
	a.pendingReads = slices.DeleteFunc(a.pendingReads, func(r readEvidence) bool {
		return a.lookup(r.chat) == t && t.applyRead(r)
	})
}

func (a *archive) markFromDevice(event *events.MarkChatAsRead) {
	chat := event.JID.ToNonAD()
	if event.Action == nil || event.Action.Read == nil || !validChat(chat) || a.locked[chat] {
		return
	}
	r := readEvidence{chat: chat, unread: !event.Action.GetRead(), replay: event.FromFullSync}
	if !event.Timestamp.IsZero() {
		r.actionMS = event.Timestamp.UnixMilli()
	}
	span := event.Action.GetMessageRange()
	end := unixTime(span.GetLastMessageTimestamp())
	if len(span.GetMessages()) == 0 {
		t := a.lookup(chat)
		if t == nil || r.replay || len(t.messages) == 0 {
			return
		}
		// An echo of our timestamp-only marker must never be attached to
		// a message that arrived after the empty snapshot.
		if !r.unread && r.actionMS > 0 && r.actionMS <= t.localEmptyReadMS {
			return
		}
		// An undated action with no IDs cannot stand for "everything now".
		// A timestamp-only range must identify a unique current last row.
		last := t.messages[len(t.messages)-1]
		if span == nil && (r.actionMS/1000 > max(t.Time, t.syncedAt) || r.unread && r.actionMS == 0 && t.readMarkMS == 0) {
			end = last.Time
		}
		if end == 0 || end != last.Time || end < t.syncedAt ||
			len(t.messages) > 1 && t.messages[len(t.messages)-2].Time == end {
			return
		}
		r.id = last.ID
		t.applyRead(r)
		return
	}
	for _, row := range span.GetMessages() {
		key := row.GetKey()
		if key == nil {
			continue
		}
		if remote := key.GetRemoteJID(); remote != "" {
			peer := parseAddress(remote)
			if peer != chat && (peer.IsEmpty() || a.aliases[chat] != peer) {
				continue
			}
		}
		r.id = key.GetID()
		r.messageTime = unixTime(row.GetTimestamp())
		if end > 0 && r.messageTime > end {
			continue
		}
		r.directionKnown, r.mine = key.FromMe != nil, key.GetFromMe()
		r.exactMarker = len(span.GetMessages()) == 1 && end > 0 && end == r.messageTime && r.directionKnown
		a.observeRead(r)
	}
}

// Return false only for an unresolved ID. Ignore a stale or mismatched
// marker permanently rather than applying it to a later copy of the chat.
func (thread *conversation) applyRead(r readEvidence) bool {
	entry := thread.byID[r.id]
	if entry == nil {
		return false
	}
	if r.replay && entry.live || r.messageTime > 0 && r.messageTime != entry.Time ||
		r.directionKnown && entry.Mine != r.mine || r.actionMS > 0 && r.actionMS/1000 < entry.Time {
		return true
	}
	if r.receipt {
		// A played receipt is evidence only for that particular recording.
		if !entry.Mine && entry.Unread {
			if !r.played {
				thread.readBefore(entry.Time, false)
			}
			thread.clearUnread(entry)
		}
		return true
	}
	if !r.unread && entry.localReadMS != 0 && entry.localReadMS == r.actionMS {
		if p := thread.pendingMarker(); !r.replay && r.exactMarker && p != nil &&
			p.id == entry.ID && p.sentMS == r.actionMS && p.sentMS > thread.readMarkMS {
			thread.pendingRead = nil
			thread.readMarkMS = p.sentMS
			thread.confirmRead(p.missing)
			if p.missing == 0 {
				thread.Revision++
			}
		}
		return true
	}
	if r.actionMS > 0 && r.actionMS < thread.readMarkMS {
		return true
	}
	if thread.messages[len(thread.messages)-1] != entry || entry.Time < thread.syncedAt {
		if !r.unread {
			// A newer arrival can overtake a linked device's dated read.
			// Undated markers only confirm their IDs. Replaying a full
			// sync must not consume live arrivals.
			if r.actionMS > 0 && r.messageTime > 0 && entry.Unread {
				thread.readBefore(entry.Time, r.replay)
			}
			thread.clearUnread(entry)
		}
		return true
	}
	if r.replay && (thread.readChanged || thread.manualUnread) {
		return true
	}
	if r.actionMS > 0 && r.actionMS == thread.readMarkMS {
		return true
	}
	thread.readMarkMS = max(thread.readMarkMS, r.actionMS)
	if r.unread {
		thread.setRead(false)
		return true
	}
	if !thread.manualUnread || r.actionMS > 0 {
		thread.setRead(true)
	} else {
		thread.readBefore(entry.Time, false)
		thread.clearUnread(entry)
	}
	return true
}
