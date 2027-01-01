// EGK adaptation of LibHermes, GNU AGPL v3.
package libhermes

import (
	"context"
	"encoding/json"
	"slices"
	"strings"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	waTypes "go.mau.fi/whatsmeow/types"
)

// On sign-in repair older snapshots. On a confirmed send (including a sync
// from another device), limit the same operation to that chat. A reply is
// local evidence for strictly earlier messages only. The encrypted transport
// can round timestamps to a whole second. Ignore optimistic echoes, calls and
// messages from before the chat switched to encryption.
func (c *Core) restoreReadPositions(ctx context.Context, threadID string) error {
	self := c.selfID()
	if !c.embedded || self == "" {
		return ErrAccount
	}
	query := `UPDATE threads AS t SET last_read=MAX(t.last_read,
		COALESCE((SELECT p.read_watermark FROM participants p
			WHERE p.thread_id=t.id AND p.user_id=?),0),
		COALESCE((SELECT CASE WHEN m.wa_sender='' THEN m.timestamp-1
				ELSE m.timestamp/1000*1000-1 END
			FROM messages m WHERE m.thread_id=t.id AND m.sender_id=?
			AND m.timestamp>t.last_read AND m.id<>'' AND m.status=?
			AND m.is_system=0 AND m.is_unsent=0
			AND ((t.thread_type IN (?,?) AND m.wa_sender='' AND m.wa_chat='')
				OR (m.wa_sender=? AND m.wa_chat=t.id || CASE t.thread_type
					WHEN ? THEN ? WHEN ? THEN ? END))
			AND CASE WHEN json_valid(m.attachments)
				THEN COALESCE(json_extract(m.attachments,'$[0].kind'),'')<>? ELSE 0 END
			ORDER BY m.timestamp DESC LIMIT 1),0))
		WHERE t.folder IN (?,?,'') AND NOT EXISTS
			(SELECT 1 FROM kv WHERE key=? || t.id AND value!='')`
	args := []any{self, self, statusSent, table.ONE_TO_ONE, table.GROUP_THREAD,
		waTypes.NewJID(self, waTypes.MessengerServer).String(),
		table.ENCRYPTED_OVER_WA_ONE_TO_ONE, "@" + waTypes.MessengerServer,
		table.ENCRYPTED_OVER_WA_GROUP, "@" + waTypes.GroupServer,
		kindCall, folderInbox, folderE2EECutover, kvUnread}
	if threadID != "" {
		query += " AND t.id=?"
		args = append(args, threadID)
	}
	_, err := c.store.db.ExecContext(ctx, query, args...)
	return err
}

func (c *Core) reconcileStoredMessage(m *messageRow) {
	if !c.embedded || m.ThreadID == "" || m.ID == "" || m.SenderID == "" || m.IsUnsent || m.IsSystem {
		return
	}
	if m.SenderID == c.selfID() {
		// Check the stored version, since a historical upsert may be ignored.
		_ = c.restoreReadPositions(context.Background(), m.ThreadID)
		return
	}
	if m.WASender == "" {
		return
	}
	c.readEdgeMu.Lock()
	defer c.readEdgeMu.Unlock()
	var chat waTypes.JID
	c.earlyReads = slices.DeleteFunc(c.earlyReads, func(r earlyRead) bool {
		if time.Since(r.received) >= earlyReadLifetime {
			return true
		}
		if r.id != m.ID || r.chat.User != m.ThreadID {
			return false
		}
		if r.chat.String() == m.WAChat && (r.sender == "" || r.sender == m.SenderID) {
			chat = r.chat
		}
		return true
	})
	if !chat.IsEmpty() {
		c.applyOtherRead(chat, m.SenderID, []string{m.ID}, false)
	}
}

// Messenger's inbox watermark has no message ID. Encrypted messages often
// share a whole second. Remember exactly which IDs were covered at the edge,
// even if another message arrives in that same second after the receipt.
type readEdge struct {
	through int64
	seen    map[string]int64
}

func (c *Core) readEdge(t *threadRow) readEdge {
	if v, ok := c.readEdges.Load(t.ID); ok && v.(readEdge).through >= t.LastRead {
		return v.(readEdge)
	}
	return readEdge{}
}

func (e readEdge) unread(lastRead int64, id string, at int64) bool {
	return at > 0 && (at > lastRead || at == e.through) && e.seen[id] != at
}

func (c *Core) messageUnread(t *threadRow, id string, at int64) bool {
	return c.readEdge(t).unread(t.LastRead, id, at)
}

type readPosition struct {
	id string
	at int64
}

type readItem struct {
	readPosition
	anchor                   readPosition
	sender, waSender, waChat string
	album                    bool
}

// Fetch only receipt metadata, including unread rows outside the visible page.
// Resolve albums with the same validation and ordering as HistoryRows.
func (c *Core) unreadItems(t *threadRow) ([]readItem, error) {
	edge := c.readEdge(t)
	rows, err := c.store.db.Query(`SELECT id,timestamp,sender_id,wa_sender,wa_chat,
		`+albumIDExpr+` IS NOT NULL FROM messages WHERE thread_id=? AND sender_id!=?
		AND sender_id!='' AND is_system=0 AND is_unsent=0 AND timestamp>=?
		AND (? OR wa_sender!='') ORDER BY timestamp,id`,
		t.ID, c.selfID(), t.LastRead, !t.Type.IsWhatsApp())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var items []readItem
	for rows.Next() {
		var m readItem
		if err := rows.Scan(&m.id, &m.at, &m.sender, &m.waSender, &m.waChat, &m.album); err != nil {
			return nil, err
		}
		if edge.unread(t.LastRead, m.id, m.at) {
			items = append(items, m)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	anchors := make(map[string]readPosition)
	for i := range items {
		m := &items[i]
		m.anchor = m.readPosition
		if !m.album {
			continue
		}
		if anchor, ok := anchors[m.id]; ok {
			m.anchor = anchor
			continue
		}
		row := c.store.GetMessage(m.id)
		if row == nil || row.ThreadID != t.ID || row.IsUnsent || row.SenderID != m.sender {
			return nil, ErrAccount
		}
		album := c.albumMessage(row.toAPI(c.selfID(), nil))
		m.anchor = readPosition{album.ID, album.Timestamp}
		for _, a := range album.Attachments {
			anchors[a.selection.message] = m.anchor
		}
	}
	return items, nil
}

func (c *Core) unreadCount(t *threadRow) int {
	items, err := c.unreadItems(t)
	if err != nil {
		return 1
	}
	unique := make(map[string]bool)
	for _, m := range items {
		unique[m.anchor.id] = true
	}
	return len(unique)
}

// LibHermes estimates one unread in a plain chat if it has activity but no
// incoming rows. A retraction explains that activity only when we can see the
// whole unread interval. Never clear a manual mark or send a receipt here.
func (c *Core) retractionExplainsActivity(t *threadRow, last *messageRow) bool {
	if !last.IsUnsent || t.Type.IsWhatsApp() || last.Timestamp != t.LastActivity ||
		t.Snippet != "" || last.SenderID == "" || last.SenderID != t.SnippetSenderID {
		return false
	}
	if t.HasMoreBefore {
		oldest, _ := c.store.OldestMessage(t.ID)
		if oldest <= 0 || oldest > t.LastRead {
			return false
		}
	}
	return c.store.Get(kvUnread+t.ID) == ""
}

// One indexed query per inbox refresh, including threads whose latest message
// is ours. Only inspect the small album tag, never materialise album contents.
func (c *Core) inboxUnread(chats []apiConversation) map[string]int {
	if len(chats) == 0 {
		return nil
	}
	args := make([]any, 0, len(chats)+3)
	for _, chat := range chats {
		args = append(args, chat.ID)
	}
	args = append(args, c.selfID(), table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP)
	rows, err := c.store.db.Query(`SELECT t.id,t.last_read,m.id,m.timestamp,m.sender_id,
		CASE WHEN m.wa_sender<>'' AND json_valid(m.attachments)
			THEN json_extract(m.attachments,'$[0].egkAlbum') END
		FROM threads t JOIN messages m ON m.thread_id=t.id AND m.timestamp>=t.last_read
		WHERE t.id IN (?`+strings.Repeat(",?", len(chats)-1)+`) AND m.sender_id!=?
		AND m.sender_id!='' AND m.is_system=0 AND m.is_unsent=0
		AND (t.thread_type NOT IN (?,?) OR m.wa_sender!='')`, args...)
	if err != nil {
		return nil
	}
	defer rows.Close()
	type albumKey struct{ thread, sender, group string }
	type albumCount struct {
		size     uint32
		indices  map[uint32]bool
		conflict bool
	}
	groups := make(map[albumKey]*albumCount)
	counts := make(map[string]int)
	for rows.Next() {
		var t threadRow
		var id, sender string
		var ts int64
		var tag []byte
		if rows.Scan(&t.ID, &t.LastRead, &id, &ts, &sender, &tag) != nil {
			return nil
		}
		if !c.messageUnread(&t, id, ts) {
			continue
		}
		counts[t.ID]++
		var part albumPart
		if len(tag) == 0 || json.Unmarshal(tag, &part) != nil || part.ID == "" {
			continue
		}
		key := albumKey{t.ID, sender, part.ID}
		group := groups[key]
		if group == nil {
			group = &albumCount{size: part.Size, indices: make(map[uint32]bool)}
			groups[key] = group
		}
		if group.size != part.Size || group.indices[part.Index] || part.Index >= part.Size {
			group.conflict = true
		}
		group.indices[part.Index] = true
	}
	if rows.Err() != nil {
		return nil
	}
	for key, group := range groups {
		if !group.conflict {
			counts[key.thread] -= len(group.indices) - 1
		}
	}
	return counts
}

type readPlan struct {
	mark   int64
	groups map[waTypes.JID][]waTypes.MessageID
	seen   map[string]int64
}

func planRead(t *threadRow, target readPosition, items []readItem) (readPlan, error) {
	p := readPlan{target.at, make(map[waTypes.JID][]waTypes.MessageID), make(map[string]int64)}
	for _, m := range items {
		if m.anchor.at > target.at || m.anchor.at == target.at && m.anchor.id > target.id {
			// A later message, or an earlier fragment of a later album, must
			// stay unread. Advance the shared watermark only as far as safe.
			p.mark = min(p.mark, m.at-1)
			continue
		}
		p.seen[m.id] = m.at
		if !t.Type.IsWhatsApp() {
			continue
		}
		sender, err := waTypes.ParseJID(m.waSender)
		if err != nil || sender.IsEmpty() || sender.User != m.sender ||
			m.waChat != "" && m.waChat != t.chatJID().String() {
			return readPlan{}, ErrAccount
		}
		if t.Type != table.ENCRYPTED_OVER_WA_GROUP {
			sender = waTypes.EmptyJID
		}
		p.groups[sender] = append(p.groups[sender], m.id)
	}
	// Whatsmeow places the first ID on the receipt itself, the rest in its list.
	for _, ids := range p.groups {
		slices.Reverse(ids)
	}
	return p, nil
}

func (c *Core) publishRead(ctx context.Context, t *threadRow, p readPlan) error {
	if len(p.groups) > 0 {
		e, err := c.requireE2EE()
		if err != nil {
			return err
		}
		for sender, ids := range p.groups {
			for chunk := range slices.Chunk(ids, 128) {
				if err := e.MarkRead(ctx, chunk, time.Now(), t.chatJID(), sender); err != nil {
					return err
				}
			}
		}
	}
	if p.mark > t.LastRead {
		return c.sendFBReadReceipt(ctx, t, p.mark)
	}
	return nil
}

func (c *Core) ReadWithReason(ctx context.Context, owner, id, mid string, whole bool) (int, string, error) {
	return c.readDetailed(ctx, owner, id, mid, whole, c.publishRead)
}

func (c *Core) readDetailed(ctx context.Context, owner, id, mid string, whole bool, publish func(context.Context, *threadRow, readPlan) error) (int, string, error) {
	if owner == "" || owner != c.selfID() {
		return 0, "account_changed", ErrAccount
	}
	t := c.store.GetThread(id)
	if t == nil || !t.Visible() || t.IsRequest() {
		return 0, "thread_unavailable", ErrAccount
	}
	m := c.store.GetMessage(mid)
	// A retraction can be the last row when the user marks the entire chat
	// read. It is only a boundary, never itself an unread item or receipt.
	switch {
	case mid == "" || m == nil:
		return 0, "message_missing", ErrAccount
	case m.ThreadID != id:
		return 0, "wrong_thread", ErrAccount
	case (m.IsSystem || m.IsUnsent) && !(whole && m.IsUnsent):
		return 0, "system_message", ErrAccount
	case m.SenderID == "":
		return 0, "invalid_sender", ErrAccount
	case m.Timestamp <= 0:
		return 0, "invalid_time", ErrAccount
	}
	reason := ""
	if whole {
		last := c.store.ListMessages(id, 0, 1)
		if len(last) == 0 || last[len(last)-1].ID != mid {
			return 0, "last_changed", ErrAccount
		}
		if m.Timestamp < t.LastActivity {
			// Encrypted envelopes can have second precision. The actual row
			// still bounds both receipts, even when inbox activity is later.
			if !t.Type.IsWhatsApp() || m.Timestamp/1000 != t.LastActivity/1000 {
				return 0, "newer_activity", ErrAccount
			}
			if m.WAChat != t.chatJID().String() || m.WASender != waTypes.NewJID(m.SenderID, waTypes.MessengerServer).String() ||
				t.Type.IsOneToOne() && m.SenderID != owner && m.SenderID != id {
				return 0, "receipt_peer", ErrAccount
			}
			reason = "same_second"
		}
	}
	if len(m.Attachments) > 0 && c.albumMessage(m.toAPI(c.selfID(), nil)).ID != mid {
		return 0, "album_changed", ErrAccount
	}
	items, err := c.unreadItems(t)
	if err != nil {
		return 0, "read_storage", err
	}
	p, err := planRead(t, readPosition{mid, m.Timestamp}, items)
	if err != nil {
		return 0, "receipt_peer", err
	}
	if len(p.seen) == 0 && (!whole || m.Timestamp <= t.LastRead) {
		return c.unreadCount(t), reason, nil
	}
	if err = ctx.Err(); err != nil {
		return 0, "read_cancelled", err
	}
	if owner != c.selfID() {
		return 0, "account_changed", ErrAccount
	}
	if err = publish(ctx, t, p); err != nil {
		return 0, "read_transport", err
	}
	c.readEdgeMu.Lock()
	defer c.readEdgeMu.Unlock()
	if err = ctx.Err(); err != nil {
		return 0, "read_cancelled", err
	}
	current := c.store.GetThread(id)
	if owner != c.selfID() {
		return 0, "account_changed", ErrAccount
	}
	if current == nil || current.Type != t.Type || current.FBKey != t.FBKey || !current.Visible() || current.IsRequest() {
		return 0, "thread_changed", ErrAccount
	}
	// Reconcile arrivals during the request without ever extending its target.
	now, err := c.unreadItems(current)
	if err != nil {
		return 0, "read_storage", err
	}
	for _, item := range now {
		if p.seen[item.id] != item.at {
			p.mark = min(p.mark, item.at-1)
		}
	}
	c.commitRead(current, m.Timestamp, p.mark, p.seen, true)
	current = c.store.GetThread(id)
	if current == nil {
		return 0, "thread_changed", ErrAccount
	}
	return c.unreadCount(current), reason, nil
}

// Called under readEdgeMu by both local actions and our other devices.
func (c *Core) commitRead(t *threadRow, through, mark int64, confirmed map[string]int64, local bool) {
	previous := c.readEdge(t)
	edge := readEdge{max(previous.through, through), make(map[string]int64)}
	for _, seen := range []map[string]int64{previous.seen, confirmed} {
		for key, at := range seen {
			if at >= max(t.LastRead, mark) {
				edge.seen[key] = at
			}
		}
	}
	c.readEdges.Store(t.ID, edge)
	if mark > t.LastRead {
		if local {
			c.markThreadReadLocally(t.ID, mark)
		} else {
			// A receipt is not a local action. Do not clear manual flags,
			// emit another event or start a participant lookup.
			c.store.SetThreadLastRead(t.ID, mark)
		}
	}
}

// During catch-up an encrypted receipt can precede its target. Keep a small
// per-session queue, scoped to the exact chat and sender. Never infer the
// message's position from the receipt clock.
type earlyRead struct {
	chat       waTypes.JID
	sender, id string
	received   time.Time
}

const earlyReadLifetime = 5 * time.Minute

// Check which IDs are missing before enumerating unread rows. A concurrent
// insert then either appears in the unread rows or finds its pending receipt
// when reconcileStoredMessage acquires readEdgeMu.
func (c *Core) rememberEarlyReads(chat waTypes.JID, sender string, ids []waTypes.MessageID) {
	const limit = 128
	now := time.Now()
	missing := make(map[string]bool)
	args := make([]any, 0, min(len(ids), limit))
	for _, id := range ids {
		if id == "" || len(id) > 256 || missing[id] {
			continue
		}
		missing[id] = true
		args = append(args, id)
		if len(args) == limit {
			break
		}
	}
	if len(args) == 0 {
		return
	}
	rows, err := c.store.db.Query(`SELECT id FROM messages WHERE id IN (?`+strings.Repeat(",?", len(args)-1)+`)`, args...)
	if err != nil {
		return
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		if rows.Scan(&id) != nil {
			return
		}
		delete(missing, id)
	}
	if rows.Err() != nil {
		return
	}
	c.earlyReads = slices.DeleteFunc(c.earlyReads, func(r earlyRead) bool {
		return now.Sub(r.received) >= earlyReadLifetime || r.chat == chat && r.sender == sender && missing[r.id]
	})
	for _, id := range ids {
		if !missing[id] {
			continue
		}
		delete(missing, id)
		if len(c.earlyReads) == limit {
			c.earlyReads = slices.Delete(c.earlyReads, 0, 1)
		}
		c.earlyReads = append(c.earlyReads, earlyRead{chat, sender, id, now})
	}
}

func (c *Core) readOnOtherDevice(chat waTypes.JID, messageSender string, ids []waTypes.MessageID) {
	c.readEdgeMu.Lock()
	defer c.readEdgeMu.Unlock()
	c.applyOtherRead(chat, messageSender, ids, true)
}

func (c *Core) applyOtherRead(chat waTypes.JID, messageSender string, ids []waTypes.MessageID, remember bool) {
	t := c.store.GetThread(chat.User)
	if t == nil || !t.Type.IsWhatsApp() || t.chatJID() != chat || len(ids) == 0 || c.selfID() == "" {
		return
	}
	if remember {
		c.rememberEarlyReads(chat, messageSender, ids)
	}
	items, err := c.unreadItems(t)
	if err != nil {
		return
	}
	// Other clients may order IDs either way. Only IDs in this chat can
	// advance its watermark; the time of the receipt itself cannot.
	wanted := make(map[string]bool, len(ids))
	for _, id := range ids {
		wanted[id] = true
	}
	confirmed := make(map[string]int64)
	var through int64
	for _, m := range items {
		if wanted[m.id] && (messageSender == "" || messageSender == m.sender) &&
			(m.waChat == "" || m.waChat == chat.String()) {
			confirmed[m.id] = m.at
			through = max(through, m.at)
		}
	}
	if through == 0 {
		return
	}
	mark := through
	for _, m := range items {
		if confirmed[m.id] == 0 && m.anchor.at >= through {
			mark = min(mark, m.at-1)
		}
	}
	c.commitRead(t, through, mark, confirmed, false)
}
