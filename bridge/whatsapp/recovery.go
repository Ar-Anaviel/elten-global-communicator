package main

import (
	"cmp"
	"context"
	"slices"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Historical read markers have a separate, message-scoped path. Do not
// replay old deletions against messages received during the download.
func recoveryReplay(raw any) bool {
	switch e := raw.(type) {
	case *events.Mute:
		return e.FromFullSync
	case *events.DeleteChat:
		return e.FromFullSync
	case *events.ClearChat:
		return e.FromFullSync
	case *events.DeleteForMe:
		return e.FromFullSync
	}
	return false
}

func recoveryLock(e *events.AppState) types.JID {
	if len(e.Index) >= 2 && e.Index[0] == appstate.IndexLock && e.GetLockChatAction().GetLocked() {
		return parseAddress(e.Index[1])
	}
	return types.EmptyJID
}

type recoveryClient interface {
	AddEventHandler(whatsmeow.EventHandler) uint32
	RemoveEventHandler(uint32) bool
	FetchAppState(context.Context, appstate.WAPatchName, bool, bool) error
	GetJoinedGroups(context.Context) ([]*types.GroupInfo, error)
}

type recoveredChat struct {
	jid, alt types.JID
	stamp    int64
	anchor   *types.MessageInfo
	lastID   string
	name     string
}

type recoveryIndex struct {
	sync.Mutex
	now     int64
	recent  map[types.JID]recoveredChat
	exclude map[types.JID]bool
	mutes   map[types.JID]int64
	removed map[types.JID]map[string]bool
}

func (r *recoveryIndex) capture(raw any) {
	r.Lock()
	defer r.Unlock()
	switch e := raw.(type) {
	case *events.AppState:
		if j := recoveryLock(e); !j.IsEmpty() {
			r.exclude[j] = true
		}
	case *events.ClearChat:
		r.exclude[e.JID.ToNonAD()] = true
	case *events.DeleteChat:
		r.exclude[e.JID.ToNonAD()] = true
	case *events.DeleteForMe:
		j := e.ChatJID.ToNonAD()
		if r.removed[j] == nil {
			r.removed[j] = make(map[string]bool)
		}
		r.removed[j][e.MessageID] = true
	case *events.Mute:
		r.mutes[e.JID.ToNonAD()] = muteTime(e.Action.GetMuted(), e.Action.GetMuteEndTimestamp())
	case *events.Archive:
		if e.Action.GetArchived() {
			r.exclude[e.JID.ToNonAD()] = true
		} else if e.FromFullSync && e.Action != nil && e.Action.Archived != nil {
			r.record(e.JID.ToNonAD(), e.Action.GetMessageRange())
		}
	case *events.MarkChatAsRead:
		if e.FromFullSync {
			r.record(e.JID.ToNonAD(), e.Action.GetMessageRange())
		}
	}
}

// The patch's own timestamp describes a user action, not chat activity.
// Only a message range can supply evidence of an actual conversation.
func (r *recoveryIndex) record(j types.JID, span *waSyncAction.SyncActionMessageRange) {
	if !validChat(j) {
		return
	}
	end := unixTime(span.GetLastMessageTimestamp())
	chat := r.recent[j]
	for _, row := range span.GetMessages() {
		key := row.GetKey()
		if !validID(key.GetID()) || key.GetRemoteJID() != "" && parseAddress(key.GetRemoteJID()) != j {
			continue
		}
		ts := unixTime(row.GetTimestamp())
		if ts < r.now-90*86400 || ts > r.now || end != 0 && ts > end {
			continue
		}
		if ts > chat.stamp {
			chat.jid, chat.stamp, chat.lastID = j, ts, key.GetID()
		}
		if key.FromMe != nil && (chat.anchor == nil || ts > chat.anchor.Timestamp.Unix()) {
			chat.anchor = &types.MessageInfo{
				MessageSource: types.MessageSource{Chat: j, IsFromMe: key.GetFromMe()},
				ID:            key.GetID(), Timestamp: time.Unix(ts, 0),
			}
		}
	}
	if chat.stamp > 0 {
		r.recent[j] = chat
	}
}

func (s *session) recoverConversations(ctx context.Context) error {
	return s.recoverFrom(ctx, s.client)
}

// Older sessions held device keys but no conversation list. Read chat actions
// once, then resolve names only for confirmed candidates. No messages are sent.
func (s *session) recoverFrom(parent context.Context, client recoveryClient) error {
	ctx, cancel := context.WithTimeout(parent, 45*time.Second)
	defer cancel()
	r := recoveryIndex{now: time.Now().Unix(), recent: make(map[types.JID]recoveredChat),
		exclude: make(map[types.JID]bool), mutes: make(map[types.JID]int64), removed: make(map[types.JID]map[string]bool)}
	id := client.AddEventHandler(r.capture)
	defer client.RemoveEventHandler(id)
	// Locks and archive state are in regular_low, deletions in regular_high.
	for _, patch := range []appstate.WAPatchName{appstate.WAPatchRegularLow, appstate.WAPatchRegularHigh} {
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := client.FetchAppState(ctx, patch, true, false); err != nil {
			return err
		}
	}
	r.Lock()
	var chats []recoveredChat
	var contacts, groups bool
	for _, chat := range r.recent {
		if !r.exclude[chat.jid] {
			chats = append(chats, chat)
			contacts = contacts || user(chat.jid)
			groups = groups || chat.jid.Server == types.GroupServer
		}
	}
	r.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	if contacts {
		if err := client.FetchAppState(ctx, appstate.WAPatchCriticalUnblockLow, true, false); err != nil {
			return err
		}
	}
	groupNames := make(map[types.JID]string)
	if groups {
		if err := ctx.Err(); err != nil {
			return err
		}
		joined, err := client.GetJoinedGroups(ctx)
		if err != nil {
			return err
		}
		for _, group := range joined {
			if group != nil {
				groupNames[group.JID] = cleanName(group.Name)
			}
		}
	}
	slices.SortFunc(chats, func(a, b recoveredChat) int {
		return cmp.Or(cmp.Compare(b.stamp, a.stamp), cmp.Compare(a.jid.String(), b.jid.String()))
	})
	for i := range chats {
		if err := ctx.Err(); err != nil {
			return err
		}
		c := &chats[i]
		if user(c.jid) {
			p, alt := s.localProfile(c.jid, types.EmptyJID)
			c.alt, c.name = alt, cleanName(p.saved, p.business, p.push)
		} else {
			c.name = groupNames[c.jid]
		}
	}
	r.Lock()
	defer r.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	if s.phase != "ready" || s.stopping.Load() || s.ctx.Err() != nil {
		return context.Canceled
	}
	for _, c := range chats {
		if len(s.book.chats) >= maxChats {
			break
		}
		if other := s.book.aliases[c.jid]; !other.IsEmpty() && c.alt != other {
			continue
		}
		if !r.allowed(&s.book, c.jid) || !c.alt.IsEmpty() && !r.allowed(&s.book, c.alt) {
			continue
		}
		if r.removed[c.jid][c.lastID] || r.removed[c.alt][c.lastID] || s.book.deleted(c.jid, c.lastID) || s.book.deleted(c.alt, c.lastID) {
			continue
		}
		if c.anchor != nil && (r.removed[c.jid][c.anchor.ID] || r.removed[c.alt][c.anchor.ID] ||
			s.book.deleted(c.jid, c.anchor.ID) || s.book.deleted(c.alt, c.anchor.ID)) {
			c.anchor = nil
		}
		if user(c.jid) {
			c.name = cleanName(s.book.name(c.jid), c.name)
		}
		if c.name == "" {
			continue
		}
		if user(c.jid) {
			s.book.link(c.jid, c.alt)
			s.book.put(c.jid, profile{title: c.name})
		} else {
			s.book.setGroupName(c.jid, c.name)
		}
		t := s.book.ensure(c.jid, c.stamp)
		if t != nil {
			t.ReadOnly, t.recovered, t.oldest = true, true, c.anchor
			t.muteUntil = r.mutes[c.jid]
			if t.muteUntil == 0 {
				t.muteUntil = r.mutes[c.alt]
			}
		}
	}
	return nil
}

func (r *recoveryIndex) allowed(a *archive, j types.JID) bool {
	p := a.pendingPins[j]
	return !r.exclude[j] && !a.locked[j] && a.lookup(j) == nil && (p == nil || !p.archived)
}
