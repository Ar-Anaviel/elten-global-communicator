package main

import (
	"cmp"
	"maps"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"egc.local/sessionvault/messagetext"
	"go.mau.fi/whatsmeow/types"
)

const (
	maxChats       = 200
	maxMessages    = 400
	maxTextBytes   = 3 * messagetext.WhatsApp
	maxThreadBytes = maxTextBytes + 32*1024
	pageSize       = 40
)

type message struct {
	Deleted           bool          `json:"deleted,omitempty"`
	SelfChat          bool          `json:"self_chat,omitempty"`
	Media             *mediaInfo    `json:"media,omitempty"`
	Voice             bool          `json:"voice"`
	Duration          uint32        `json:"duration"`
	Edited            bool          `json:"edited"`
	Reaction          string        `json:"reaction"`
	Reactions         []reactionRow `json:"reactions"`
	CanEdit           bool          `json:"can_edit"`
	CanDeleteMe       bool          `json:"can_delete_me"`
	CanDeleteEveryone bool          `json:"can_delete_everyone"`
	DeleteRevision    string        `json:"delete_revision,omitempty"`
	CanReact          bool          `json:"can_react"`
	Unread            bool          `json:"unread"`
	Status            string        `json:"status,omitempty"`
	ID                string        `json:"id"`
	Sender            string        `json:"sender"`
	Text              string        `json:"text"`
	Time              int64         `json:"time"`
	Mine              bool          `json:"mine"`
	Attachment        bool          `json:"attachment"`
	Downloadable      bool          `json:"downloadable,omitempty"`
	Forwardable       bool          `json:"forwardable,omitempty"`
	ForwardToken      string        `json:"forward_token,omitempty"`
	ReplyTo           *string       `json:"reply_to"`
}

type reader struct {
	Name string `json:"name"`
	Time int64  `json:"time"`
}

type item struct {
	message
	mentioned, repliesToMe bool
	mentions               []mention
	download               *mediaDownload
	cachedMedia            bool
	forward                forwardingState
	forwardToken           string
	editMS, reactionMS     int64
	localReadMS            int64
	reactions              map[string]peerReaction
	author                 types.JID
	readers                map[string]reader
	delivered              map[string]string
	deliveredAt            map[string]int64
	sent                   bool
	live                   bool
}

type summary struct {
	SelfChat    bool            `json:"self_chat,omitempty"`
	CanObserve  bool            `json:"can_observe,omitempty"`
	Pinned      *bool           `json:"pinned"`
	Typing      *bool           `json:"typing,omitempty"`
	Recording   bool            `json:"recording,omitempty"`
	ID          string          `json:"id"`
	Title       string          `json:"title"`
	Time        int64           `json:"time"`
	Unread      int             `json:"unread"`
	Preview     *string         `json:"preview"`
	PreviewText string          `json:"preview_text,omitempty"`
	PreviewKind string          `json:"preview_kind,omitempty"`
	NoticeKind  string          `json:"notice_kind,omitempty"`
	Muted       bool            `json:"muted"`
	ReadOnly    bool            `json:"readonly"`
	DesktopChat bool            `json:"desktop_chat,omitempty"`
	VoiceChat   bool            `json:"voice_chat,omitempty"`
	VoiceJoin   string          `json:"voice_join,omitempty"`
	Group       bool            `json:"group"`
	Revision    uint64          `json:"revision"`
	LastStatus  string          `json:"last_status,omitempty"`
	LastMine    *bool           `json:"last_mine,omitempty"`
	LastSender  string          `json:"last_sender,omitempty"`
	States      *[]messageState `json:"states,omitempty"`

	MarkedUnread     bool   `json:"marked_unread,omitempty"`
	MentionVerified  bool   `json:"mention_verified,omitempty"`
	CanRequestOlder  *bool  `json:"can_request_older,omitempty"`
	CanRecoverUnread bool   `json:"can_recover_unread,omitempty"`
	EmptyReadToken   string `json:"empty_read_token,omitempty"`
}

type messageState struct {
	Deleted        bool   `json:"deleted,omitempty"`
	CanDeleteMe    bool   `json:"can_delete_me,omitempty"`
	DeleteRevision string `json:"delete_revision,omitempty"`
	ID             string `json:"id"`
	Sender         string `json:"sender"`
	Status         string `json:"status,omitempty"`
	Mine           bool   `json:"mine"`
	Unread         bool   `json:"unread"`
}

type conversation struct {
	pinState
	joinRoom         *voiceRoom
	groupRevision    uint64 // Invalidate pending device discovery on a membership or policy change.
	recovered        bool
	oldest           *types.MessageInfo
	missingUnread    *unreadPlaceholder
	nextOlder        time.Time
	disappearing     bool
	sharingLimited   bool
	privateHistory   bool
	manualUnread     bool
	emptyRead        *emptyReadTarget
	pendingRead      *pendingReadMarker
	localEmptyReadMS int64
	lookupTitle      *lookupLabel // Selected contact only. Never part of the stored title or address book.
	summary
	chat        types.JID
	messages    []*item
	byID        map[string]*item
	size        int
	muteUntil   int64
	muteChanged bool
	readChanged bool
	readMarkMS  int64
	syncedAt    int64
}

type archive struct {
	deletions             deletionIndex
	reactionQueue         []reactionRef
	pendingPins           map[types.JID]*pinState
	pendingReads          []readEvidence
	placeholderExclusions map[types.JID]map[string]int64
	typing                typingState
	chats                 map[string]*conversation
	aliases               map[types.JID]types.JID
	people                map[types.JID]profile
	locked                map[types.JID]bool
	groupNames            map[types.JID]string
}

func newArchive() archive {
	return archive{chats: make(map[string]*conversation), aliases: make(map[types.JID]types.JID),
		people: make(map[types.JID]profile), locked: make(map[types.JID]bool), groupNames: make(map[types.JID]string)}
}

func validChat(jid types.JID) bool {
	switch jid.Server {
	case types.DefaultUserServer, types.HiddenUserServer, types.GroupServer:
		return len(jid.User) < 128 && validID(jid.User)
	default:
		return false
	}
}

func validID(id string) bool {
	return id != "" && len(id) <= 512 && utf8.ValidString(id) && strings.IndexFunc(id, unicode.IsControl) < 0
}

func unixTime(stamp int64) int64 {
	if stamp >= 1_000_000_000_000 {
		stamp /= 1000
	}
	if stamp < 0 || stamp > 32_503_680_000 {
		return 0
	}
	return stamp
}

func (a *archive) lookup(jid types.JID) *conversation {
	jid = jid.ToNonAD()
	if thread := a.chats[jid.String()]; thread != nil {
		return thread
	}
	return a.chats[a.aliases[jid].String()]
}

func (a *archive) ensure(jid types.JID, stamp int64) *conversation {
	jid = jid.ToNonAD()
	if !validChat(jid) || a.locked[jid] {
		return nil
	}
	if current := a.lookup(jid); current != nil {
		return current
	}
	if len(a.chats) >= maxChats {
		var oldest *conversation
		for _, thread := range a.chats {
			if oldest == nil || thread.Time < oldest.Time {
				oldest = thread
			}
		}
		if stamp <= oldest.Time {
			return nil
		}
		a.forget(oldest)
	}
	thread := &conversation{
		summary: summary{ID: jid.String(), Title: a.name(jid), Time: unixTime(stamp), Group: jid.Server == types.GroupServer, Revision: 1},
		chat:    jid, byID: make(map[string]*item),
	}
	a.chats[thread.ID] = thread
	a.attachPins(thread)
	return thread
}

func (a *archive) forget(thread *conversation) {
	if thread == nil {
		return
	}
	thread.lookupTitle = nil
	a.forgetReads(thread.chat)
	if thread.ID == a.typing.active {
		a.typing = typingState{}
	}
	delete(a.chats, thread.ID)
}

func (a *archive) snapshot(account string, limit int, selected ...string) response {
	rows := make([]summary, 0, len(a.chats))
	now := time.Now()
	for _, thread := range a.chats {
		row := thread.summary
		if label := thread.lookupTitle; label != nil {
			// A phone search is not permission to save the number or put it
			// in unrelated snapshots. Drop the label when selection ends.
			selectedHere := len(selected) == 1 && selected[0] == thread.ID
			if row.Title != "" || !thread.canShowLookupTitle() || !a.aliases[thread.chat].IsEmpty() ||
				a.locked[thread.chat] || (label.active && !selectedHere) || (!label.active && !now.Before(label.expires)) {
				thread.lookupTitle = nil
			} else if selectedHere {
				label.active = true
				row.Title = label.title
			}
		}
		row.Pinned = thread.pinState.visible()
		row.Unread = thread.unreadCount()
		if row.Unread == 0 && thread.pendingMarker() != nil {
			// The message receipts succeeded, but the chat is not yet synchronised.
			row.Unread = 1
		}
		row.MarkedUnread = thread.manualUnread && thread.Unread == 0
		row.Muted = thread.muteUntil == -1 || thread.muteUntil > now.Unix()
		if n := len(thread.messages); n > 0 {
			last := thread.messages[n-1]
			row.LastStatus = last.status()
			row.LastMine = new(last.Mine)
			row.LastSender = last.Sender
			row.PreviewText, row.PreviewKind = last.previewContent()
			if row.Preview != nil && *row.Preview == last.ID && !last.Mine {
				row.NoticeKind = thread.noticeKind(last)
			}
		}
		rows = append(rows, row)
	}
	slices.SortFunc(rows, func(a, b summary) int {
		return cmp.Or(cmp.Compare(b.Time, a.Time), cmp.Compare(a.ID, b.ID))
	})
	page := rows[:min(limit, len(rows))]
	active := ""
	if len(selected) == 1 && validID(selected[0]) {
		for i := range rows {
			if rows[i].ID != selected[0] {
				continue
			}
			thread := a.chats[selected[0]]
			if thread == nil || !validChat(thread.chat) || thread.chat.String() != selected[0] ||
				a.locked[thread.chat] || a.locked[a.aliases[thread.chat]] {
				break
			}
			if i >= len(page) {
				// A resolved phone contact can be older than the ordinary page.
				// Do not substitute an alias or displace another conversation.
				if !user(thread.chat) || thread.archived || thread.disappearing || thread.ReadOnly {
					break
				}
				page = append(page, rows[i])
				i = len(page) - 1
			}
			active = thread.ID
			page[i].Typing = new(false)
			if a.typing.active == active {
				*page[i].Typing, page[i].Recording = a.typing.current(now)
			}
			messages := thread.messages
			states := make([]messageState, 0, len(messages))
			for _, entry := range messages {
				states = append(states, messageState{ID: entry.ID, Sender: entry.Sender, Status: entry.status(), Mine: entry.Mine, Unread: entry.Unread, Deleted: entry.Deleted})
			}
			page[i].States = &states
			break
		}
	}
	if a.typing.active != active {
		a.typing = typingState{active: active}
	}
	return response{"ok": true, "account": account, "items": page, "more": len(rows) > len(page),
		"reaction_events": a.drainReactions()}
}

// A reply to somebody else is an ordinary message. Prefer the actual
// message in this chat to the quoted participant when both are available.
func (thread *conversation) noticeKind(entry *item) string {
	if entry.mentioned {
		return "mention"
	}
	if entry.ReplyTo != nil {
		target := thread.byID[*entry.ReplyTo]
		if (target != nil && target.Mine) || (target == nil && entry.repliesToMe) {
			return "reply"
		}
	}
	if entry.Media != nil {
		if entry.Media.Kind == "voice" {
			return "voice"
		}
		return "media"
	}
	return ""
}

func (entry *item) previewContent() (string, string) {
	if entry.Deleted {
		return "", "deleted"
	}
	var kind string
	if entry.Media != nil {
		kind = entry.Media.Kind
	}
	return limited(entry.displayText(), 1024), kind
}

func (thread *conversation) unreadCount() int {
	if thread.manualUnread && thread.Unread == 0 {
		return 1
	}
	return thread.Unread
}

func (thread *conversation) setRead(read bool) {
	thread.pendingRead = nil
	if thread.manualUnread == read || (read && thread.Unread > 0) {
		thread.Revision++
	}
	thread.readChanged = true
	thread.manualUnread = !read
	if read {
		thread.Unread = 0
		for _, entry := range thread.messages {
			entry.Unread = false
		}
	}
}

func (thread *conversation) acknowledge(entry *item) {
	if thread.clearUnread(entry) && thread.Unread == 0 {
		thread.manualUnread = false
	}
}

func (thread *conversation) clearUnread(entry *item) bool {
	if entry == nil || entry.Mine || !entry.Unread {
		return false
	}
	thread.readChanged = true
	entry.Unread = false
	thread.Unread = max(0, thread.Unread-1)
	thread.Revision++
	return true
}

// A history copy may arrive before the send response. Keep its receipts,
// reactions and position relative to other messages with the same timestamp.
func (thread *conversation) confirmSent(entry *item) {
	thread.insert(entry, false)
	if old := thread.byID[entry.ID]; old != nil && !old.Deleted && old != entry && old.Mine {
		thread.setSentTime(old, entry.Time)
	}
	thread.readAfterSend(thread.byID[entry.ID], false)
}

func (thread *conversation) setSentTime(entry *item, stamp int64) {
	stamp = unixTime(stamp)
	if stamp == 0 || stamp == entry.Time {
		return
	}
	entry.Time = stamp
	slices.SortStableFunc(thread.messages, func(a, b *item) int { return cmp.Compare(a.Time, b.Time) })
	thread.refreshPreview()
	thread.Revision++
}

func (thread *conversation) insert(entry *item, incoming bool) {
	if entry == nil || !validID(entry.ID) || (thread.disappearing && entry.Attachment) {
		return
	}
	if old := thread.byID[entry.ID]; old != nil {
		if old.Deleted || entry.Deleted {
			return
		}
		if old.author == entry.author && old.Mine == entry.Mine {
			if len(old.mentions) == 0 && len(entry.mentions) > 0 && old.Text == entry.Text && old.editMS == entry.editMS && old.Time == entry.Time && old.Attachment == entry.Attachment &&
				thread.size+len(entry.mentions)*mentionCost <= maxThreadBytes {
				// Older cache records had no mention metadata. Accept a matching copy.
				old.mentions = entry.mentions
				thread.size += len(entry.mentions) * mentionCost
				thread.Revision++
			}
			old.forward.merge(entry.forward)
			thread.restoreDownload(old, entry)
			thread.applyReaction(old, entry.Reaction, entry.reactionMS)
			for id, reaction := range entry.reactions {
				if old.setPeerReaction(id, reaction) {
					thread.Revision++
				}
			}
		}
		// The first confirmed copy supersedes a pending device timestamp.
		// Later history pages must not overwrite an acknowledged sent time.
		if old.Mine && entry.Mine && !old.sent && entry.sent {
			thread.setSentTime(old, entry.Time)
		}
		if old.mergeReceipts(entry) {
			thread.Revision++
		}
		return
	}
	entry.Time = unixTime(entry.Time)
	// A normal retry may arrive while the user is asking the phone for a
	// copy. Its one unread was already counted by the group snapshot.
	counted := thread.missingUnread.matches(entry) && thread.Unread == 1
	thread.missingUnread = nil
	thread.recovered = false
	thread.oldest = nil
	thread.Revision++
	index := len(thread.messages)
	for index > 0 && thread.messages[index-1].Time > entry.Time {
		index--
	}
	thread.messages = slices.Insert(thread.messages, index, entry)
	thread.byID[entry.ID] = entry
	thread.size += entry.contentSize()
	entry.Unread = (incoming || counted) && !entry.Mine && !entry.Deleted
	entry.live = incoming
	if entry.Unread && incoming {
		if !counted {
			thread.Unread++
		}
		thread.readChanged = true
	}
	thread.trim()
}

func (thread *conversation) trim() {
	for len(thread.messages) > maxMessages || thread.size > maxThreadBytes {
		thread.remove(0)
	}
	thread.refreshPreview()
}

func (thread *conversation) discard(entry *item) {
	if entry == nil {
		return
	}
	index := slices.Index(thread.messages, entry)
	if index < 0 {
		return
	}
	thread.clearUnread(entry)
	thread.remove(index)
	thread.Revision++
	thread.refreshPreview()
}

func (thread *conversation) remove(index int) {
	entry := thread.messages[index]
	delete(thread.byID, entry.ID)
	thread.size -= entry.contentSize()
	thread.messages = slices.Delete(thread.messages, index, index+1)
}

func (thread *conversation) refreshPreview() {
	thread.Preview = nil
	if len(thread.messages) == 0 {
		return
	}
	latest := thread.messages[len(thread.messages)-1]
	thread.Time = latest.Time
	if !latest.Mine {
		thread.Preview = &latest.ID
	}
}

func (thread *conversation) history(cursor *string) response {
	end := len(thread.messages)
	if cursor != nil {
		end = slices.Index(thread.messages, thread.byID[*cursor])
		if end < 0 {
			return fail("unavailable")
		}
	}
	start, budget := end, maxPageReactions
	for start > max(0, end-pageSize) && len(thread.messages[start-1].reactions) <= budget {
		start--
		budget -= len(thread.messages[start].reactions)
	}
	rows := make([]message, 0, end-start)
	for _, entry := range thread.messages[start:end] {
		rows = append(rows, entry.view())
	}
	var next *string
	if start > 0 {
		next = &rows[0].ID
	}
	return response{"ok": true, "items": rows, "cursor": next}
}

func (entry *item) status() string {
	if !entry.Mine || entry.Deleted {
		return ""
	}
	switch {
	case len(entry.readers) > 0 || entry.Status == "READ":
		return "READ"
	case len(entry.delivered) > 0 || entry.Status == "DELIVERED":
		return "DELIVERED"
	case entry.sent:
		return "SUCCESS"
	}
	return ""
}

func (entry *item) view() message {
	out := entry.message
	out.Text = entry.displayText()
	out.Status = entry.status()
	out.Reactions = entry.reactionRows()
	return out
}

func (entry *item) mergeReceipts(other *item) bool {
	if !entry.Mine || !other.Mine {
		return false
	}
	changed := !entry.sent && other.sent
	entry.sent = entry.sent || other.sent
	if other.Status == "READ" && entry.editMS == 0 && entry.Status != "READ" || other.Status == "DELIVERED" && entry.Status == "" {
		entry.Status = other.Status
		changed = true
	}
	for id, name := range other.delivered {
		changed = entry.deliveryReceipt(id, name, other.deliveredAt[id]) || changed
	}
	for id, read := range other.readers {
		changed = entry.readReceipt(id, read.Name, read.Time) || changed
	}
	return changed
}

func (entry *item) deliveryReceipt(id, name string, at int64) bool {
	old, known := entry.delivered[id]
	if !entry.Mine || id == "" || !known && len(entry.delivered) >= 1024 {
		return false
	}
	changed := false
	if !known || old == "" && name != "" {
		if entry.delivered == nil {
			entry.delivered = make(map[string]string)
		}
		entry.delivered[id] = name
		changed = true
	}
	if at = unixTime(at); at > 0 && (entry.deliveredAt[id] == 0 || at < entry.deliveredAt[id]) {
		if entry.deliveredAt == nil {
			entry.deliveredAt = make(map[string]int64)
		}
		entry.deliveredAt[id] = at
		changed = true
	}
	return changed
}

func (entry *item) readReceipt(id, name string, at int64) bool {
	at = unixTime(at)
	old, known := entry.readers[id]
	if !entry.Mine || id == "" || at == 0 || at*1000 < entry.editMS || !known && len(entry.readers) >= 1024 {
		return false
	}
	if known {
		at = min(old.Time, at)
		name = firstLabel(old.Name, name)
	}
	receipt := reader{Name: name, Time: at}
	if old == receipt {
		return false
	}
	if entry.readers == nil {
		entry.readers = make(map[string]reader)
	}
	entry.readers[id] = receipt
	return true
}

func (entry *item) info() response {
	if entry == nil {
		return fail("unavailable")
	}
	readers := make([]reader, 0, len(entry.readers))
	for _, receipt := range entry.readers {
		readers = append(readers, receipt)
	}
	slices.SortFunc(readers, func(a, b reader) int {
		return cmp.Or(cmp.Compare(a.Time, b.Time), cmp.Compare(a.Name, b.Name))
	})
	recipients := slices.SortedFunc(maps.Keys(entry.delivered), func(a, b string) int {
		return cmp.Or(cmp.Compare(entry.delivered[a], entry.delivered[b]), cmp.Compare(entry.deliveredAt[a], entry.deliveredAt[b]))
	})
	delivered := make([]string, len(recipients))
	deliveredAt := make([]int64, len(recipients))
	for i, id := range recipients {
		delivered[i], deliveredAt[i] = entry.delivered[id], entry.deliveredAt[id]
	}
	var status any
	if entry.sent {
		status = "SUCCESS"
	}
	return response{"ok": true, "message": entry.view(), "status": status, "readers": readers,
		"delivered": delivered, "delivered_at": deliveredAt}
}

func firstLabel(names ...string) string {
	for _, name := range names {
		name = strings.TrimSpace(name)
		if name != "" {
			return limited(name, 320)
		}
	}
	return ""
}

func limited(value string, maxBytes int) string {
	if len(value) <= maxBytes {
		return value
	}
	for maxBytes > 0 && !utf8.RuneStart(value[maxBytes]) {
		maxBytes--
	}
	return strings.Clone(value[:maxBytes])
}

func muteTime(muted bool, end int64) int64 {
	if !muted {
		return 0
	}
	if end <= 0 {
		return -1
	}
	if end > 100000000000 {
		end /= 1000
	}
	return end
}
