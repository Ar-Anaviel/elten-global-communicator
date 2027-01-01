package main

import (
	"strings"
	"unicode"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type profile struct {
	saved    string
	business string
	title    string
	push     string
}

func cleanName(names ...string) string {
	for _, name := range names {
		name = strings.TrimSpace(strings.Map(func(r rune) rune {
			if unicode.IsControl(r) || unicode.In(r, unicode.Bidi_Control) {
				return -1
			}
			return r
		}, name))
		if name == "" || strings.Contains(name, "@") || strings.Trim(name, "0123456789-+ ()/.") == "" {
			continue
		}
		return limited(name, 320)
	}
	return ""
}

func parseAddress(raw string) types.JID {
	j, err := types.ParseJID(raw)
	if err != nil {
		return types.EmptyJID
	}
	if j.Server == types.LegacyUserServer {
		j.Server = types.DefaultUserServer
	}
	if !validChat(j) {
		return types.EmptyJID
	}
	return j.ToNonAD()
}

func user(j types.JID) bool {
	return (j.Server == types.DefaultUserServer || j.Server == types.HiddenUserServer) && validChat(j)
}

func (a *archive) block(j types.JID) {
	j = j.ToNonAD()
	if !validChat(j) {
		return
	}
	for _, address := range []types.JID{j, a.aliases[j]} {
		if !address.IsEmpty() {
			a.locked[address] = true
			delete(a.pendingPins, address)
			a.forgetReads(address)
			a.forget(a.chats[address.String()])
			delete(a.groupNames, address)
		}
	}
}

func (a *archive) link(j, alt types.JID) bool {
	j, alt = j.ToNonAD(), alt.ToNonAD()
	if !user(j) || !user(alt) || j.Server == alt.Server || a.aliases[j] == alt {
		return false
	}
	if a.locked[j] || a.locked[alt] {
		a.block(j)
		a.block(alt)
	}
	if !a.aliases[j].IsEmpty() || !a.aliases[alt].IsEmpty() {
		return false
	}
	a.aliases[j], a.aliases[alt] = alt, j
	a.reconcileDeletions(j, alt)
	if thread := a.lookup(j); thread != nil {
		a.attachPins(thread)
		a.applyPendingReads(thread)
	}
	return true
}

func (a *archive) recipient(j types.JID) types.JID {
	j = j.ToNonAD()
	if j.Server == types.HiddenUserServer && !a.aliases[j].IsEmpty() {
		return a.aliases[j]
	}
	return j
}

func (a *archive) name(j types.JID) string {
	j = j.ToNonAD()
	if j.Server == types.GroupServer {
		return a.groupNames[j]
	}
	pn := a.recipient(j)
	p, q := a.people[pn], a.people[a.aliases[pn]]
	if name := firstLabel(p.saved, q.saved, p.business, q.business, p.title, q.title, p.push, q.push); name != "" {
		return name
	}
	if pn.Server == types.DefaultUserServer && internationalNumber.MatchString(pn.User) {
		return "+" + pn.User
	}
	return ""
}

func (a *archive) put(j types.JID, update profile) bool {
	j = j.ToNonAD()
	if !user(j) {
		return false
	}
	old := a.people[j]
	p := old
	if update.saved != "" {
		p.saved = update.saved
	}
	if update.business != "" {
		p.business = update.business
	}
	if update.title != "" {
		p.title = update.title
	}
	if update.push != "" {
		p.push = update.push
	}
	if p == old {
		return false
	}
	a.people[j] = p
	return true
}

// Only query the local device store. A group participant is never the group's title.
func (s *session) localProfile(j, alt types.JID) (profile, types.JID) {
	if !user(j) {
		return profile{}, types.EmptyJID
	}
	store := s.client.Store
	j, alt = j.ToNonAD(), alt.ToNonAD()
	if !user(alt) || alt.Server == j.Server {
		s.mu.Lock()
		alt = s.book.aliases[j]
		s.mu.Unlock()
	}
	if (!user(alt) || alt.Server == j.Server) && store.LIDs != nil {
		alt, _ = store.GetAltJID(s.ctx, j)
	}
	var p profile
	if store.Contacts != nil {
		for _, addr := range []types.JID{j, alt} {
			if !user(addr) {
				continue
			}
			if info, err := store.Contacts.GetContact(s.ctx, addr); err == nil && info.Found {
				p.saved = cleanName(p.saved, info.FullName, info.FirstName)
				p.business = cleanName(p.business, info.BusinessName)
				p.push = cleanName(p.push, info.PushName)
			}
		}
	}
	return p, alt
}

func (s *session) rememberContact(j, alt types.JID, p profile) {
	s.mu.Lock()
	defer s.mu.Unlock()
	changed := s.book.link(j, alt)
	if s.book.put(j, p) || changed {
		s.book.refreshNames()
	}
}

func (s *session) profileEvent(raw any) {
	switch event := raw.(type) {
	case *events.PushName:
		s.rememberContact(event.JID, event.JIDAlt, profile{push: cleanName(event.NewPushName)})
	case *events.BusinessName:
		s.rememberContact(event.JID, types.EmptyJID, profile{business: cleanName(event.NewBusinessName)})
	case *events.Contact:
		j := event.JID.ToNonAD()
		if !user(j) {
			return
		}
		act := event.Action
		s.mu.Lock()
		defer s.mu.Unlock()
		s.book.link(j, parseAddress(act.GetPnJID()))
		s.book.link(j, parseAddress(act.GetLidJID()))
		name := cleanName(act.GetFullName(), act.GetFirstName(), act.GetUsername())
		for _, addr := range []types.JID{j, s.book.aliases[j]} {
			if addr.IsEmpty() {
				continue
			}
			p := s.book.people[addr]
			p.saved = name
			s.book.people[addr] = p
		}
		s.book.refreshNames()
	case *events.AppStateSyncComplete:
		if event.Name == appstate.WAPatchCriticalUnblockLow {
			s.refreshContacts()
		} else if event.Name == appstate.WAPatchRegularLow {
			s.refreshPins()
		}
	case *events.GroupInfo:
		s.mu.Lock()
		defer s.mu.Unlock()
		if t := s.book.chats[event.JID.String()]; t != nil && t.Group && (len(event.Join)+len(event.Leave)+len(event.Promote)+len(event.Demote) != 0 ||
			event.ParticipantVersionID != "" || event.Delete != nil || event.Link != nil || event.Unlink != nil ||
			event.Suspended || event.Announce != nil || event.Locked != nil || event.MembershipApprovalMode != nil || event.Ephemeral != nil) {
			t.groupRevision++
		}
		if event.Name != nil {
			s.book.setGroupName(event.JID, event.Name.Name)
		}
	case *events.JoinedGroup:
		s.mu.Lock()
		defer s.mu.Unlock()
		if t := s.book.chats[event.JID.String()]; t != nil && t.Group {
			t.groupRevision++
		}
		s.book.setGroupName(event.JID, event.GroupName.Name)
		changed := false
		for _, p := range event.Participants {
			changed = s.book.link(p.LID, p.PhoneNumber) || changed
			changed = s.book.link(p.JID, p.PhoneNumber) || changed
			changed = s.book.link(p.JID, p.LID) || changed
		}
		if changed {
			s.book.refreshNames()
		}
	}
}

// A full sync can populate Contacts without emitting individual Contact events.
func (s *session) refreshContacts() {
	peers := make(map[types.JID]struct{})
	s.mu.Lock()
	for _, t := range s.book.chats {
		if user(t.chat) {
			peers[t.chat] = struct{}{}
		}
		for _, e := range t.messages {
			for _, m := range e.mentions {
				peers[m.jid] = struct{}{}
			}
			if !e.Mine && user(e.author) {
				peers[e.author] = struct{}{}
			}
			for id := range e.delivered {
				peers[parseAddress(id)] = struct{}{}
			}
			for id := range e.readers {
				peers[parseAddress(id)] = struct{}{}
			}
			for id := range e.reactions {
				peers[parseAddress(id)] = struct{}{}
			}
		}
	}
	s.mu.Unlock()
	for peer := range peers {
		if s.stopping.Load() || s.ctx.Err() != nil {
			return
		}
		p, alt := s.localProfile(peer, types.EmptyJID)
		s.mu.Lock()
		s.book.link(peer, alt)
		s.book.put(peer, p)
		s.mu.Unlock()
	}
	s.mu.Lock()
	s.book.refreshNames()
	s.mu.Unlock()
}

func (a *archive) setGroupName(j types.JID, name string) {
	j = j.ToNonAD()
	if j.Server != types.GroupServer || !validChat(j) || a.locked[j] {
		return
	}
	if name = cleanName(name); name != "" {
		a.groupNames[j] = name
		if t := a.lookup(j); t != nil && t.Title != name {
			t.Title = name
			t.Revision++
		}
	}
}

func (a *archive) refreshNames() {
	for _, thread := range a.chats {
		if title := a.name(thread.chat); title != thread.Title {
			thread.Title = title
			thread.Revision++
		}
		for _, entry := range thread.messages {
			if thread.Group && !entry.Mine && !entry.Deleted && a.deletions.linked[entry.author] && a.revoked(thread.chat, entry) {
				thread.replaceRevoked(entry)
				entry = thread.byID[entry.ID]
			}
			if a.resolveMentions(entry.mentions) {
				thread.Revision++
			}
			for id, reaction := range entry.reactions {
				peer := a.recipient(parseAddress(id))
				name := cleanName(a.name(peer))
				if peer.IsEmpty() || (id == peer.String() && name == reaction.Name) {
					continue
				}
				delete(entry.reactions, id)
				reaction.Name = name
				entry.setPeerReaction(peer.String(), reaction)
				thread.Revision++
			}
			if !entry.Mine {
				if name := a.name(entry.author); name != entry.Sender {
					entry.Sender = name
					thread.Revision++
				}
				continue
			}
			for id, old := range entry.delivered {
				peer := a.recipient(parseAddress(id))
				if peer.IsEmpty() {
					continue
				}
				if name := a.name(peer); name != old || id != peer.String() {
					at := entry.deliveredAt[id]
					delete(entry.delivered, id)
					delete(entry.deliveredAt, id)
					entry.deliveryReceipt(peer.String(), name, at)
					thread.Revision++
				}
			}
			for id, old := range entry.readers {
				peer := a.recipient(parseAddress(id))
				if peer.IsEmpty() {
					continue
				}
				if name := a.name(peer); name != old.Name || id != peer.String() {
					delete(entry.readers, id)
					entry.readReceipt(peer.String(), name, old.Time)
					thread.Revision++
				}
			}
		}
	}
	a.deletions.linked = nil
}

func (s *session) historyProfiles(data *waHistorySync.HistorySync) {
	// A lock can arrive after this conversation was already seen under its other address.
	var locked []types.JID
	for _, raw := range data.GetConversations() {
		if !raw.GetLocked() {
			continue
		}
		j := parseAddress(raw.GetID())
		locked = append(locked, j, parseAddress(raw.GetPnJID()), parseAddress(raw.GetLidJID()))
		if user(j) && s.client.Store.LIDs != nil {
			if other, err := s.client.Store.GetAltJID(s.ctx, j); err == nil && user(other) && other.Server != j.Server {
				locked = append(locked, other)
			}
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	a := &s.book
	for _, j := range locked {
		a.block(j)
	}
	for _, mapping := range data.GetPhoneNumberToLidMappings() {
		a.link(parseAddress(mapping.GetPnJID()), parseAddress(mapping.GetLidJID()))
	}
	for _, c := range data.GetInlineContacts() {
		pn, lid := parseAddress(c.GetPnJID()), parseAddress(c.GetLidJID())
		a.link(pn, lid)
		p := profile{saved: cleanName(c.GetFullName(), c.GetFirstName(), c.GetUsername())}
		a.put(pn, p)
		a.put(lid, p)
	}
	for _, n := range data.GetPushnames() {
		a.put(parseAddress(n.GetID()), profile{push: cleanName(n.GetPushname())})
	}
	for _, raw := range data.GetConversations() {
		j := parseAddress(raw.GetID())
		a.link(j, parseAddress(raw.GetPnJID()))
		a.link(j, parseAddress(raw.GetLidJID()))
	}
}
