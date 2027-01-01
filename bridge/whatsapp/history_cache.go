package main

import (
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow/types"
)

const (
	maxHistoryBytes = 16 << 20
	maxHistoryLocks = 65536
	cachedMessages  = 5 * pageSize
)

var errHistoryData = errors.New("invalid history cache")

// Keep a separate, versioned allowlist for the device-bound encrypted history.
// Never persist transport objects, file bodies, external URLs or permissions.
type historyImage struct {
	Version int
	Locked  historyRows[string] `json:",omitempty"`
	Deleted historyRows[string] `json:",omitempty"`
	Chats   historyRows[historyChat]
}

type historyChat struct {
	ID, Alias, Title          string
	Time, SyncedAt, MuteUntil int64
	PinTime, ArchiveTime      time.Time
	Pinned                    *bool
	Unread                    int
	ManualUnread, ReadOnly    bool
	SharingLimited            bool                        `json:",omitempty"`
	PrivateHistory            bool                        `json:",omitempty"`
	Anchor                    *historyAnchor              `json:",omitempty"`
	Messages                  historyRows[historyMessage] `json:",omitempty"`
}

type historyAnchor struct {
	ID     string
	FromMe bool
	Time   int64
}

func (anchor historyAnchor) valid() bool {
	return validID(anchor.ID) && anchor.Time > 0 && unixTime(anchor.Time) == anchor.Time
}

type historyMessage struct {
	Deleted                    bool `json:",omitempty"`
	ID, Author, Alias, Sender  string
	Time, EditMS, ReactionMS   int64
	Text, Reaction, Status     string
	Mentions                   historyRows[mentionID] `json:",omitempty"`
	ReplyTo                    *string
	Media                      *mediaInfo
	Mine, Sent, Unread, Edited bool
	Forward                    forwardingState         `json:",omitzero"`
	Readers                    map[string]reader       `json:",omitempty"`
	VoiceReadTimes             bool                    `json:",omitempty"`
	Delivered                  map[string]string       `json:",omitempty"`
	DeliveredAt                map[string]int64        `json:",omitempty"`
	Reactions                  map[string]peerReaction `json:",omitempty"`
	Download                   *historyDownload        `json:",omitempty"`
}

// Only the relative path, canonical MIME type and authenticated download
// material are needed. Never attach these fields to an IPC message.
type historyDownload struct {
	Path, MIME             string
	Key, Digest, Encrypted []byte
}

func (c *historyChat) mayKeepFile(m *historyMessage) bool {
	return m.Media != nil && !m.Edited && (!m.Mine || m.Sent) &&
		!c.SharingLimited && !c.PrivateHistory && !m.Forward.Restricted
}

func (image *historyImage) addDownloads(a *archive, first, remaining int) int {
	for i := range image.Chats {
		c := &image.Chats[i]
		for n := first; n < len(c.Messages); n++ {
			m := &c.Messages[n]
			if !c.mayKeepFile(m) {
				continue
			}
			file := a.chats[c.ID].byID[m.ID].download
			if file == nil || len(file.key) != 32 || len(file.digest) != 32 || len(file.encrypted) != 32 ||
				len(file.path) > 2048 || len(file.mime) > 256 || file.wire != m.Media.wireSize() || file.wire == 0 {
				continue
			}
			record := &historyDownload{file.path, file.mime, file.key, file.digest, file.encrypted}
			raw, err := json.Marshal(record)
			cost := len(raw) + len(`,"Download":`)
			clear(raw)
			if err == nil && cost <= remaining {
				m.Download = record
				remaining -= cost
			}
		}
	}
	return remaining
}

// Enforce row limits before allocating a slice of large structs, even if a
// damaged file contains millions of tiny empty objects.
type historyRows[T any] []T

func (rows *historyRows[T]) UnmarshalJSON(data []byte) error {
	var zero T
	limit := maxHistoryLocks
	switch any(zero).(type) {
	case mentionID:
		limit = maxMentions
	case historyChat:
		limit = maxChats
	case historyMessage:
		limit = cachedMessages
	}
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if tok, err := d.Token(); err != nil || tok != json.Delim('[') {
		return errHistoryData
	}
	*rows = make(historyRows[T], 0)
	for d.More() {
		var row T
		if len(*rows) >= limit || d.Decode(&row) != nil {
			return errHistoryData
		}
		*rows = append(*rows, row)
	}
	return nil
}

func historyAddress(id string) types.JID {
	j := parseAddress(id)
	if j.IsEmpty() || j.String() != id {
		return types.EmptyJID
	}
	left, right, split := strings.Cut(j.User, "-")
	if split && (j.Server != types.GroupServer || right == "") || left == "" ||
		strings.Trim(left+right, "0123456789") != "" {
		return types.EmptyJID
	}
	return j
}

func (a *archive) historyAlias(j types.JID) string {
	if alt := a.aliases[j]; user(alt) && !a.locked[alt] && historyAddress(alt.String()) == alt {
		return alt.String()
	}
	return ""
}

func (a *archive) historyBytes() ([]byte, error) {
	image := historyImage{Version: 1, Deleted: a.deletions.order, Chats: make(historyRows[historyChat], 0, len(a.chats))}
	for j, locked := range a.locked {
		if locked && historyAddress(j.String()) == j {
			image.Locked = append(image.Locked, j.String())
		}
	}
	if len(image.Locked) > maxHistoryLocks {
		return nil, errHistoryData
	}
	slices.Sort(image.Locked)
	for _, t := range a.chats {
		if t.archived || t.disappearing || a.locked[t.chat] || a.locked[a.aliases[t.chat]] ||
			historyAddress(t.ID) != t.chat || t.chat.IsEmpty() {
			continue
		}
		c := historyChat{
			ID: t.ID, Alias: a.historyAlias(t.chat), Title: cleanName(t.Title),
			Time: t.Time, SyncedAt: t.syncedAt, MuteUntil: t.muteUntil,
			PinTime: t.pinTime.UTC(), ArchiveTime: t.archiveTime.UTC(), Pinned: t.pinValue,
			Unread: t.Unread, ManualUnread: t.manualUnread, ReadOnly: t.ReadOnly,
			SharingLimited: t.sharingLimited,
			PrivateHistory: t.privateHistory,
		}
		if t.recovered {
			old := t.oldest
			if old == nil || old.Chat != t.chat || !c.ReadOnly || c.Title == "" || len(t.messages) != 0 {
				continue
			}
			c.Anchor = &historyAnchor{ID: old.ID, FromMe: old.IsFromMe, Time: old.Timestamp.Unix()}
			if !c.Anchor.valid() {
				continue
			}
		}
		if c.MuteUntil != -1 {
			c.MuteUntil = unixTime(c.MuteUntil)
		}
		image.Chats = append(image.Chats, c)
	}
	slices.SortFunc(image.Chats, func(x, y historyChat) int {
		return cmp.Or(cmp.Compare(y.Time, x.Time), cmp.Compare(x.ID, y.ID))
	})
	// A PN/LID link can arrive after both addresses already produced rows.
	seen := make(map[string]bool)
	image.Chats = slices.DeleteFunc(image.Chats, func(c historyChat) bool {
		if seen[c.ID] {
			return true
		}
		seen[c.ID], seen[c.Alias] = true, true
		return false
	})
	image.Chats = image.Chats[:min(maxChats, len(image.Chats))]
	// Reserve the whole index first. Large threads can consume the message
	// budget, but a long message must never push a conversation off the list.
	index, err := json.Marshal(image)
	if err != nil || len(index) > maxHistoryBytes {
		return nil, errHistoryData
	}
	remaining := maxHistoryBytes - len(index)
	// Save one eligible message per chat before filling recent pages. A
	// busy chat must not leave an older group with only its unread count.
	scanned := make([]int, len(image.Chats))
	for _, limit := range []int{1, pageSize, cachedMessages} {
		if limit == cachedMessages {
			remaining = image.addDownloads(a, 0, remaining)
		}
		for i := range image.Chats {
			c := &image.Chats[i]
			entries := a.chats[c.ID].messages
			for scanned[i] < min(cachedMessages, len(entries)) && len(c.Messages) < limit && remaining > 0 {
				scanned[i]++
				e := entries[len(entries)-scanned[i]]
				if !user(e.author) || historyAddress(e.author.String()) != e.author ||
					!c.validAuthor(a, e.author, e.Mine) {
					continue
				}
				m := historyMessage{
					Deleted: e.Deleted,
					ID:      e.ID, Author: e.author.String(), Alias: a.historyAlias(e.author), Sender: cleanName(e.Sender),
					Text: e.Text, Mentions: e.mentionIDs(), Media: e.Media, Time: e.Time, Status: e.Status, Sent: e.sent, Mine: e.Mine,
					ReplyTo: e.ReplyTo, Edited: e.Edited, EditMS: e.editMS, Unread: e.Unread,
					Reaction: e.Reaction, ReactionMS: e.reactionMS, Readers: e.readers, Delivered: e.delivered,
					VoiceReadTimes: e.Media != nil && e.Media.Kind == "voice" && len(e.readers) > 0,
					DeliveredAt:    e.deliveredAt, Reactions: e.reactions,
					Forward: e.forward,
				}
				if !m.valid() {
					continue
				}
				row, err := json.Marshal(m)
				if err != nil {
					return nil, errHistoryData
				}
				cost := len(row) + 1
				if len(c.Messages) == 0 {
					cost = len(row) + len(`,"Messages":[]`)
				}
				clear(row)
				if cost > remaining {
					scanned[i] = cachedMessages
					break
				}
				remaining -= cost
				c.Messages = append(c.Messages, m)
			}
		}
	}
	image.addDownloads(a, pageSize, remaining)
	for i := range image.Chats {
		slices.Reverse(image.Chats[i].Messages)
	}
	out, err := json.Marshal(image)
	if err != nil || len(out) > maxHistoryBytes {
		clear(out)
		return nil, errHistoryData
	}
	return out, nil
}

func (c *historyChat) validAuthor(a *archive, author types.JID, mine bool) bool {
	return mine || historyAddress(c.ID).Server == types.GroupServer ||
		author.String() == c.ID || a.aliases[author].String() == c.ID
}

func (m *historyMessage) valid() bool {
	if !validID(m.ID) || m.Time <= 0 || unixTime(m.Time) != m.Time ||
		!user(historyAddress(m.Author)) || len(m.Text) > maxTextBytes || cleanName(m.Sender) != m.Sender ||
		m.ReplyTo != nil && (!validID(*m.ReplyTo) || *m.ReplyTo == m.ID) ||
		m.Mine && m.Unread || m.EditMS < 0 || m.ReactionMS < 0 ||
		m.Status != "" && m.Status != "READ" && m.Status != "DELIVERED" ||
		!m.Mine && (m.Sent || m.Status != "" || len(m.Readers)+len(m.Delivered) != 0) ||
		len(m.Readers) > 1024 || len(m.Delivered) > 1024 || len(m.Reactions) > maxReactionPeers {
		return false
	}
	if m.Deleted {
		return m.Text == "" && m.Media == nil && m.Download == nil && !m.Sent && !m.Unread && !m.Edited && m.EditMS == 0 &&
			m.Status == "" && m.Reaction == "" && m.ReactionMS == 0 && m.ReplyTo == nil && !m.VoiceReadTimes && m.Forward == (forwardingState{}) &&
			len(m.Mentions)+len(m.Reactions)+len(m.Readers)+len(m.Delivered)+len(m.DeliveredAt) == 0
	}
	for _, id := range m.Mentions {
		j := historyAddress(string(id))
		if !user(j) || len(j.User) > 20 {
			return false
		}
	}
	for id, r := range m.Reactions {
		if !user(historyAddress(id)) || r.Name != cleanName(r.Name) || r.Stamp <= 0 || !validReaction(r.Emoji) {
			return false
		}
	}
	if m.Reaction != "" && !new(item).setReaction(m.Reaction, m.ReactionMS) {
		return false
	}
	for id, r := range m.Readers {
		if !user(historyAddress(id)) || r.Time <= 0 || unixTime(r.Time) != r.Time || !historyLabel(id, r.Name) {
			return false
		}
	}
	for id, name := range m.Delivered {
		if !user(historyAddress(id)) || !historyLabel(id, name) {
			return false
		}
	}
	for id, at := range m.DeliveredAt {
		if _, ok := m.Delivered[id]; !ok || at <= 0 || unixTime(at) != at {
			return false
		}
	}
	if media := m.Media; media != nil {
		switch media.Kind {
		case "voice", "audio", "video", "animation", "sticker", "photo", "document":
			return media.Bytes < 1<<53 && media.Seconds <= transfer.MaxMediaSeconds && media.Name == documentName(media.Name)
		}
		return false
	}
	return m.Text != ""
}

func historyLabel(id, name string) bool {
	return cleanName(name) == name || name == "+"+historyAddress(id).User
}

func (a *archive) restoreAlias(j types.JID, alias string) bool {
	if alias == "" {
		return true
	}
	alt := historyAddress(alias)
	return user(j) && user(alt) && j.Server != alt.Server && !a.locked[j] && !a.locked[alt] &&
		(a.aliases[j] == alt || a.link(j, alt))
}

func parseHistory(data []byte) (archive, error) {
	var image historyImage
	defer func() {
		for _, c := range image.Chats {
			for _, m := range c.Messages {
				if m.Download != nil {
					clear(m.Download.Key)
				}
			}
		}
	}()
	if len(data) == 0 || len(data) > maxHistoryBytes || !utf8.Valid(data) ||
		json.Unmarshal(data, &image) != nil || image.Version != 1 || image.Chats == nil {
		return archive{}, errHistoryData
	}
	// Accept only the format produced above, including unique JSON keys.
	canonical, err := json.Marshal(image)
	defer clear(canonical)
	if err != nil || !bytes.Equal(data, canonical) {
		return archive{}, errHistoryData
	}
	a := newArchive()
	for _, key := range image.Deleted {
		if !callToken.MatchString(key) || a.deletions.seen[key] {
			return archive{}, errHistoryData
		}
		a.deletions.add(key)
	}
	for _, id := range image.Locked {
		j := historyAddress(id)
		if j.IsEmpty() || a.locked[j] {
			return archive{}, errHistoryData
		}
		a.block(j)
	}
	for _, c := range image.Chats {
		j := historyAddress(c.ID)
		if j.IsEmpty() || a.locked[j] || !a.restoreAlias(j, c.Alias) || a.lookup(j) != nil ||
			c.Title != cleanName(c.Title) || c.Time != unixTime(c.Time) || c.SyncedAt != unixTime(c.SyncedAt) ||
			c.MuteUntil < -1 || c.MuteUntil > 32503680000 || c.Unread < 0 || c.Unread > 1<<32-1 {
			return archive{}, errHistoryData
		}
		if j.Server == types.GroupServer {
			a.setGroupName(j, c.Title)
		} else {
			a.put(j, profile{title: c.Title})
		}
		t := a.ensure(j, c.Time)
		if t == nil {
			return archive{}, errHistoryData
		}
		t.syncedAt, t.muteUntil, t.ReadOnly = c.SyncedAt, c.MuteUntil, c.ReadOnly
		t.sharingLimited = c.SharingLimited
		t.privateHistory = c.PrivateHistory
		t.pinValue, t.pinTime, t.archiveTime = c.Pinned, c.PinTime, c.ArchiveTime
		t.Unread, t.manualUnread = c.Unread, c.ManualUnread
		if anchor := c.Anchor; anchor != nil {
			if !anchor.valid() || !c.ReadOnly || c.Title == "" || len(c.Messages) != 0 || a.deleted(j, anchor.ID) {
				return archive{}, errHistoryData
			}
			t.recovered = true
			t.oldest = &types.MessageInfo{
				MessageSource: types.MessageSource{Chat: j, IsFromMe: anchor.FromMe},
				ID:            anchor.ID, Timestamp: time.Unix(anchor.Time, 0),
			}
		}
		var last int64
		for _, m := range c.Messages {
			author := historyAddress(m.Author)
			if !m.valid() || !a.restoreAlias(author, m.Alias) || !c.validAuthor(&a, author, m.Mine) ||
				t.byID[m.ID] != nil || m.Time < last || a.deleted(j, m.ID) {
				return archive{}, errHistoryData
			}
			last = m.Time
			msg := message{ID: m.ID, Mine: m.Mine, Time: m.Time, Text: m.Text, Status: m.Status, Deleted: m.Deleted,
				Attachment: m.Media != nil, Media: m.Media, ReplyTo: m.ReplyTo, Edited: m.Edited, Reaction: m.Reaction}
			e := &item{message: msg, author: author, sent: m.Sent, cachedMedia: m.Media != nil, editMS: m.EditMS, reactionMS: m.ReactionMS,
				readers: m.Readers, delivered: m.Delivered, deliveredAt: m.DeliveredAt, reactions: m.Reactions, forward: m.Forward}
			for _, id := range m.Mentions {
				e.mentions = append(e.mentions, mention{jid: historyAddress(string(id))})
			}
			if e.Media != nil && e.Media.Kind == "voice" && !m.VoiceReadTimes && len(e.readers) > 0 {
				e.readers, e.Status = nil, "READ"
			}
			e.invalidateOlderReads()
			if !m.Mine {
				a.put(author, profile{push: m.Sender})
				e.Sender = a.name(author)
			}
			for id, r := range e.readers {
				a.put(parseAddress(id), profile{push: cleanName(r.Name)})
			}
			for id, name := range e.delivered {
				a.put(parseAddress(id), profile{push: cleanName(name)})
			}
			for id, reaction := range e.reactions {
				a.put(parseAddress(id), profile{push: reaction.Name})
			}
			if file := m.Download; file != nil && c.mayKeepFile(&m) && len(file.MIME) <= 256 {
				e.download = verifiedDownload(m.Media, file.Path, file.MIME, file.Key, file.Digest, file.Encrypted)
			}
			if t.size+e.contentSize() > maxThreadBytes {
				return archive{}, errHistoryData
			}
			if !e.Deleted && a.revoked(j, e) {
				e = e.marker()
			}
			t.insert(e, false)
			e.Unread = !e.Deleted && m.Unread
		}
		t.Time = c.Time
		t.reconcileHistoryReads()
	}
	a.refreshNames()
	return a, nil
}
