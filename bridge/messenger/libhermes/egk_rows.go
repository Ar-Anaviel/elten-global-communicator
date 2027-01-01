// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"context"
	"strconv"
	"strings"
	"time"
	"unicode/utf16"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

type Fields = map[string]any

func (c *Core) ScheduleTarget(owner, chat string) (string, bool) {
	if !callNumericID(owner) || !callNumericID(chat) || c.Ended() || c.Owner() != owner {
		return "", false
	}
	t := c.store.GetThread(chat)
	if t == nil || t.LastActivity <= 0 || !forwardThread(t, t.Type.IsWhatsApp()) {
		return "", false
	}
	if !t.Type.IsWhatsApp() {
		key := c.fbThreadKey(chat)
		if key <= 0 || c.threadID(key) != chat {
			return "", false
		}
	}
	if t.Type.IsOneToOne() && owner != chat {
		if direct, err := c.directDestination(owner, chat); err != nil || direct == nil || direct.Type != t.Type {
			return "", false
		}
	}
	name := t.Name
	if name == "" {
		name = c.store.Conversation(t, owner).Name
	}
	if name == "Unknown" || strings.TrimSpace(name) == "" || c.Ended() || c.Owner() != owner {
		return "", false
	}
	return name, !t.Type.IsOneToOne()
}

// Keep the normal page intact. A selected direct chat outside that page is
// optional: a stale contact must never make the entire inbox unavailable.
func (c *Core) Snapshot(limit int, account, chat string) ([]Fields, bool, error) {
	activeChat := chat
	if account != "" || chat != "" {
		if account == "" || account != c.Owner() || chat == "" {
			return nil, false, ErrAccount
		}
		if t, err := c.directDestination(account, chat); err != nil || t == nil || t.LastActivity <= 0 {
			chat = ""
		}
	}
	_, list, more := c.inbox(limit, chat)
	counts := c.inboxUnread(list)
	out := make([]Fields, 0, len(list))
	for i, chat := range list {
		t := c.store.GetThread(chat.ID)
		if t == nil || !t.Visible() || t.IsRequest() {
			continue
		}
		if i >= limit {
			if direct, err := c.directDestination(account, chat.ID); err != nil || direct == nil || direct.LastActivity <= 0 || direct.Type != t.Type {
				continue
			}
		}
		name := chat.Name
		if name == "Unknown" {
			name = ""
		}
		unread := max(chat.UnreadCount, counts[chat.ID])
		f := Fields{"id": chat.ID, "title": name, "time": max(0, chat.LastActivity/1000), "muted": chat.IsMuted, "group": chat.IsGroup, "unread": unread}
		if chat.ID == activeChat && account != "" {
			if removed := c.removedMessages(chat.ID, account); len(removed) != 0 {
				f["removed_messages"] = removed
			}
		}
		switch t.Type {
		case table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP:
			f["e2ee"] = true
			if VoiceSupported() && c.voiceReady() {
				if !chat.IsGroup && t.Type == table.ENCRYPTED_OVER_WA_ONE_TO_ONE && c.privateVoicePeer(c.Owner(), chat.ID) == nil {
					f["voice_chat"] = true
				} else if chat.IsGroup && name != "" && len(chat.Participants) >= 3 && len(chat.Participants) <= rpMaxAudio {
					owner := c.Owner()
					if id := c.outgoingGroup(owner, t).dialID(owner); id != "" {
						f["voice_chat"], f["voice_group_id"] = true, id
					}
				}
			}
		case table.ONE_TO_ONE, table.GROUP_THREAD:
			f["e2ee"] = false
			if chat.IsGroup && name != "" && c.pollGroup(c.Owner(), t, chat.Participants) {
				f["poll_chat"] = true
			}
		}
		sender := chat.SnippetSenderID
		latest := c.store.ListMessages(chat.ID, 0, 1)
		if len(latest) > 0 {
			last := latest[len(latest)-1]
			if unread == 1 && counts != nil && counts[chat.ID] == 0 && last.Timestamp == chat.LastActivity &&
				c.retractionExplainsActivity(t, last) {
				f["unread"] = 0
			}
			// A newer sync row from the same sender may describe a hidden
			// message. Never reuse the previous text or category for it.
			if last.Timestamp >= chat.LastActivity {
				sender = last.SenderID
				if last.IsUnsent {
					f["preview"], f["preview_kind"] = last.ID, "deleted"
				} else if !last.IsSystem {
					f["preview_text"] = last.previewText()
					if len(last.Attachments) > 0 {
						item := c.albumMessage(last.toAPI(c.selfID(), nil))
						if card := item.callCard(); card != nil {
							f["call"] = card
						}
						if item.albumPart() != nil {
							f["preview_text"] = truncateRunes(item.Text, 240)
						}
						if count := item.photoCount(); count > 1 {
							f["preview_kind"], f["preview_count"] = "photo", count
						} else if f["preview_text"] == "" {
							_, f["preview_kind"] = pickAttachment(item)
						}
					}
					if sender != "" {
						f["preview"] = last.ID
					}
					if sender != "" && sender != c.selfID() {
						if kind := c.noticeKind(t, last); kind != "" {
							f["notice_kind"] = kind
						}
					} else if sender != "" {
						f["last_status"], _ = c.receipts(chat.ID, last.ID, last.Timestamp, last.Status)
					}
				}
			}
		}
		if sender != "" {
			f["last_mine"] = sender == c.selfID()
			f["last_sender"] = c.store.ContactName(sender)
		}
		out = append(out, f)
	}
	if account != "" && account != c.Owner() {
		return nil, false, ErrAccount
	}
	return out, more, nil
}

// Only classify content already eligible for a chat preview. No quote,
// mention list, poll details or attachment locator leaves the bridge.
func (c *Core) noticeKind(thread *threadRow, row *messageRow) string {
	self := c.selfID()
	if self == "" || row.SenderID == "" || row.SenderID == self || row.IsUnsent || row.IsSystem {
		return ""
	}
	if len(row.Mentions) != 0 {
		text := utf16.Encode([]rune(row.Text))
		for _, tag := range row.Mentions {
			if tag.Offset < 0 || tag.Length <= 0 || tag.Offset > len(text)-tag.Length {
				continue
			}
			if tag.UserID == self || (thread.supportsEveryoneMention() && isEveryoneMention(tag, text)) {
				return "mention"
			}
		}
	}
	if quoted := row.ReplyTo; quoted != nil && quoted.MessageID != "" && quoted.MessageID != row.ID {
		target := c.store.GetMessage(quoted.MessageID)
		if target == nil {
			if quoted.SenderID == self {
				return "reply"
			}
		} else if target.ThreadID == thread.ID && !target.IsUnsent && !target.IsSystem && target.SenderID == self {
			return "reply"
		}
	}
	kind := ""
	for _, file := range row.Attachments {
		switch mediaKind(file.apiAttachment) {
		case "voice":
			return "voice"
		case "":
			// Vote changes can also carry a poll attachment. Only the
			// original card represents the creation of a poll.
			if kind == "" && file.Kind == kindPoll && file.Poll != nil && file.Poll.ID != "" &&
				c.store.Get(kvPollCard+file.Poll.ID) == row.ID {
				kind = "poll"
			}
		default:
			kind = "media"
		}
	}
	return kind
}

func mediaKind(a apiAttachment) string {
	switch a.Kind {
	case kindAudio:
		if a.PTT != nil {
			if *a.PTT {
				return "voice"
			}
			return "audio"
		}
		// Old rows and some encrypted clients omit PTT entirely.
		if a.Filename == "" || strings.HasPrefix(a.MimeType, "audio/ogg") || strings.Contains(a.MimeType, "opus") {
			return "voice"
		}
		return "audio"
	case kindImage:
		return "photo"
	case kindGIF:
		return "animation"
	case kindVideo:
		return "video"
	case kindSticker:
		return "sticker"
	case kindFile:
		return "document"
	}
	return ""
}

func pickAttachment(m apiMessage) (int, string) {
	for i, a := range m.Attachments {
		if kind := mediaKind(a); kind != "" {
			return i, kind
		}
	}
	return -1, ""
}

func (m apiMessage) canEdit(now time.Time) bool {
	age := now.Sub(time.UnixMilli(m.Timestamp))
	return !m.IsUnsent && !m.IsSystem && m.IsFromMe && m.Text != "" && len(m.Attachments) == 0 &&
		age >= 0 && age < 15*time.Minute
}

func (m apiMessage) callCard() Fields {
	if m.IsUnsent || len(m.Attachments) != 1 || m.Attachments[0].Kind != kindCall {
		return nil
	}
	call := m.Attachments[0].Call
	if call == nil || (call.Outcome != callMissed && call.Outcome != callEnded) {
		return nil
	}
	card := Fields{"video": call.IsVideo, "state": call.Outcome}
	if call.Outcome == callEnded {
		if call.Duration > 0 && call.Duration <= 86400 {
			card["duration"] = call.Duration
		} else if call.DurationText != "" && len(call.DurationText) <= 240 {
			card["duration_text"] = call.DurationText
		}
	}
	return card
}

// Only these five fields survive a retraction. In particular a historical
// server row might still carry an attachment, a quote or reactions.
func deletedMessage(id, sender string, mine bool, timestamp int64) Fields {
	return Fields{"id": id, "sender": sender, "mine": mine, "time": max(0, timestamp/1000), "deleted": true}
}

// A sparse supplement for previously loaded pages, never an authoritative
// list of the remaining messages in the chat.
func (c *Core) removedMessages(chat, owner string) []Fields {
	rows, err := c.store.db.Query(`SELECT m.id, COALESCE(c.name,''), m.sender_id, m.timestamp
		FROM messages m LEFT JOIN contacts c ON c.id=m.sender_id
		WHERE m.thread_id=? AND m.is_unsent=1 ORDER BY m.timestamp DESC, m.id DESC LIMIT 400`, chat)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var removed []Fields
	for rows.Next() {
		var id, sender, senderID string
		var timestamp int64
		if rows.Scan(&id, &sender, &senderID, &timestamp) != nil {
			return nil
		}
		removed = append(removed, deletedMessage(id, sender, senderID == owner, timestamp))
	}
	if rows.Err() != nil {
		return nil
	}
	return removed
}

func (c *Core) projectMessage(t *threadRow, m apiMessage) (Fields, MessageReceipts) {
	if m.IsUnsent {
		return deletedMessage(m.ID, c.store.ContactName(m.SenderID), m.IsFromMe, m.Timestamp), MessageReceipts{}
	}
	active := !m.IsSystem
	incoming := active && m.SenderID != "" && !m.IsFromMe && (!t.Type.IsWhatsApp() || m.waSender != "")
	text, attachment := m.displayContent()
	f := Fields{"id": m.ID, "sender": c.store.ContactName(m.SenderID), "text": text, "time": max(0, m.Timestamp/1000), "mine": m.IsFromMe,
		"unread": incoming && c.messageUnread(t, m.ID, m.Timestamp), "edited": m.IsEdited, "can_react": active,
		"can_edit": m.canEdit(time.Now())}
	del := c.deleteOptions(t, m, c.Owner())
	f["can_delete_me"], f["can_delete_everyone"] = del.me, del.everyone
	if del.me || del.everyone {
		f["delete_revision"] = del.revision
	}
	if card := m.callCard(); card != nil {
		f["call"], f["can_react"] = card, false
		if text == m.Attachments[0].Title {
			f["text"] = ""
		}
		return f, MessageReceipts{}
	}
	if m.ReplyTo != nil {
		f["reply_to"] = m.ReplyTo.MessageID
	}
	if token := c.forwardToken(t, m, text, attachment); token != "" {
		f["forwardable"] = true
		f["forward_token"] = token
	}
	if attachment {
		i, kind := pickAttachment(m)
		f["attachment"] = true
		if i >= 0 {
			a := m.Attachments[i]
			f["media"] = a.mediaFields(kind)
			f["downloadable"] = a.selection.downloadable
			if part := m.albumPart(); part != nil {
				f["album"], f["album_size"] = true, int(part.Size)
			}
			if files := m.mediaFields(); len(files) > 1 || m.albumPart() != nil {
				f["attachments"] = files
				available := false
				for _, file := range files {
					available = available || file["downloadable"] == true
				}
				f["downloadable"] = available
			} else if a.selection.downloadable {
				if a.selection.token != "" {
					f["media_token"] = a.selection.token
				}
				if kind == "voice" {
					f["voice"] = true
					f["duration"] = a.audioDuration()
				}
			}
		}
	}
	reactions := make([]Fields, 0, len(m.Reactions))
	if active {
		self := c.selfID()
		for _, r := range m.Reactions {
			if r.Emoji == "" || r.SenderID == "" || len(r.Emoji) > 128 {
				continue
			}
			mine := r.SenderID == self
			if mine {
				f["reaction"] = r.Emoji
			}
			reactions = append(reactions, Fields{"emoji": r.Emoji, "name": c.reactionName(t.ID, r.SenderID), "mine": mine})
		}
	}
	f["reactions"] = reactions
	var receipts MessageReceipts
	if m.IsFromMe {
		f["status"], receipts = c.receipts(t.ID, m.ID, m.Timestamp, m.Status)
	}
	return f, receipts
}
func (c *Core) HistoryRows(ctx context.Context, id string, before int64) ([]Fields, string, error) {
	page, err := c.Page(ctx, id, before, 40)
	if err != nil {
		return nil, "", err
	}
	t := c.store.GetThread(id)
	if t == nil {
		return nil, "", ErrAccount
	}
	out := make([]Fields, 0, len(page.Messages))
	joined := make(map[string]apiMessage)
	var cursor string
	for _, m := range page.Messages {
		if m.ThreadID != id {
			continue
		}
		if !m.IsUnsent && m.albumPart() != nil {
			album, known := joined[m.ID]
			if !known {
				album = c.albumMessage(m)
				for _, a := range album.Attachments {
					joined[a.selection.message] = album
				}
			}
			if m.ID != album.ID {
				continue
			}
			m = album
		}
		fields, _ := c.projectMessage(t, m)
		out = append(out, fields)
	}
	if page.HasMore && len(page.Messages) > 0 {
		first := page.Messages[0].Timestamp
		if first > 0 && (before == 0 || first < before) {
			cursor = strconv.FormatInt(first, 10)
		}
	}
	return out, cursor, nil
}

func (c *Core) MessageDetails(id, mid string) (Fields, MessageReceipts, int, error) {
	row := c.store.GetMessage(mid)
	t := c.store.GetThread(id)
	if t == nil || row == nil || row.ThreadID != id {
		return nil, MessageReceipts{}, -1, ErrAccount
	}
	if row.IsUnsent {
		return deletedMessage(mid, c.store.ContactName(row.SenderID), row.SenderID == c.selfID(), row.Timestamp), MessageReceipts{}, -1, nil
	}
	m := c.albumMessage(c.store.APIMessages([]*messageRow{row}, c.selfID())[0])
	f, receipts := c.projectMessage(t, m)
	i, _ := pickAttachment(m)
	return f, receipts, i, nil
}
