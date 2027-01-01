package main

import (
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Whatsmeow only reads group-jid on the offer itself. A bound invitation
// may carry it in group_info instead. Never mutate the shared event or
// attribute an unbound group snapshot to the creator's private chat.
// Empty media means a notification without a usable local offer.
func routedOffer(ev *events.CallOffer) (*events.CallOffer, string) {
	group := ev.GroupJID
	media := "audio"
	var info *waBinary.Node
	for _, child := range ev.Data.GetChildren() {
		switch child.Tag {
		case "video":
			media = "video"
		case "group_info":
			if info != nil {
				return nil, ""
			}
			info = &child
		}
	}
	for _, node := range []*waBinary.Node{ev.Data, info} {
		if node == nil {
			continue
		}
		if raw, present := node.Attrs["group-jid"]; present {
			jid, ok := raw.(types.JID)
			if !ok || jid.Server != types.GroupServer || (!group.IsEmpty() && group != jid) {
				return nil, ""
			}
			group = jid
		}
	}
	if group.IsEmpty() {
		if info != nil {
			return nil, ""
		}
		attrs := ev.Data.AttrGetter()
		if declared := attrs.OptionalString("media"); declared != "" && declared != media {
			if declared == "video" || media == "video" {
				return ev, "video"
			}
			return ev, ""
		}
		if !attrs.OK() {
			return ev, ""
		}
		return ev, media
	}
	bound := *ev
	bound.GroupJID = group
	if info == nil {
		if media == "video" {
			return &bound, media
		}
		return &bound, ""
	}
	outer, inner := ev.Data.AttrGetter(), info.AttrGetter()
	if ev.Data.Tag != "offer" || outer.String("call-id") != ev.CallID || outer.JID("call-creator") != ev.CallCreator ||
		(info.Attrs["call-id"] != nil && inner.String("call-id") != ev.CallID) ||
		(info.Attrs["call-creator"] != nil && inner.JID("call-creator") != ev.CallCreator) || !outer.OK() || !inner.OK() {
		return nil, ""
	}
	if media == "video" || inner.String("media") == "video" || outer.OptionalString("media") == "video" {
		return &bound, "video"
	}
	for _, node := range []*waBinary.Node{ev.Data, info} {
		if flag, present := node.Attrs["joinable"]; present && flag != "1" {
			return &bound, ""
		}
	}
	if inner.String("media") != "audio" || !inner.OK() || !outer.OK() {
		return &bound, ""
	}
	return &bound, "audio"
}

func (c *incomingCall) groupSource(m types.BasicCallMeta) bool {
	return !c.group.IsEmpty() && (m.From == c.group || m.From == types.NewJID(m.CallID, "call"))
}

func (s *session) canOfferVoice(c *incomingCall, ev *events.CallOffer) bool {
	if s.voice.engine == nil || c.chat == "" || c.name == "" || c.video {
		return false
	}
	if !c.group.IsEmpty() {
		s.mu.Lock()
		allowed := s.groupVoiceAllowed(c, ev)
		s.mu.Unlock()
		if !allowed {
			return false
		}
	}
	return s.voice.engine.supports(ev)
}

// s.mu is held. A private contact's alternate address is authoritative
// only when the address book agrees. Check both identities for locks.
func (s *session) groupVoiceAllowed(c *incomingCall, ev *events.CallOffer) bool {
	t := c.groupThread
	if t == nil || !t.Group || t.chat != c.group || t.ID != c.chat || s.book.chats[c.chat] != t ||
		c.chat != c.group.String() || cleanName(t.Title) != c.name || t.archived || t.privateHistory || t.ReadOnly ||
		s.book.locked[c.group] || !callToken.MatchString(c.account) || c.account != s.account ||
		ev.GroupJID != c.group || ev.CallCreator.ToNonAD() != c.creator || s.self(c.creator) ||
		historyAddress(c.creator.String()) != c.creator || s.book.locked[c.creator] {
		return false
	}
	known := s.book.aliases[c.creator]
	for _, alt := range []types.JID{c.alt, ev.CallCreatorAlt.ToNonAD(), known} {
		if alt.IsEmpty() {
			continue
		}
		if !user(alt) || alt.Server == c.creator.Server || s.self(alt) || s.book.locked[alt] ||
			(!known.IsEmpty() && known != alt) || (!c.alt.IsEmpty() && c.alt != alt) ||
			(!s.book.aliases[alt].IsEmpty() && s.book.aliases[alt] != c.creator) {
			return false
		}
	}
	return ev.From.ToNonAD() == c.creator || c.groupSource(ev.BasicCallMeta)
}
