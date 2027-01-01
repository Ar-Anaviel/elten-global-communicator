package main

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

// The wire text remains the source of truth for quotes, edits, forwarding
// and the encrypted cache. Resolve display labels only within this account.
const (
	maxMentions = 128
	// Budget for the two JIDs and the reference to the shared contact label.
	mentionCost = 128
)

type mention struct {
	jid, alias types.JID
	label      string
}

type mentionID string

func (s *session) mutedMention(t *conversation, row summary) bool {
	if !row.Muted || !row.Group || row.NoticeKind != "mention" || row.Preview == nil || row.MarkedUnread || row.Unread <= 0 ||
		t.archived || t.privateHistory || t.disappearing || s.book.locked[t.chat] || t.chat.Server != types.GroupServer ||
		s.phase != "ready" || s.stopping.Load() || !callToken.MatchString(s.account) {
		return false
	}
	e := t.byID[*row.Preview]
	if e == nil || !e.live || !e.Unread || e.Deleted || e.Mine || !e.mentioned || !user(e.author) ||
		s.self(e.author) || s.book.locked[e.author] || s.book.locked[s.book.aliases[e.author]] {
		return false
	}
	if alt := s.book.aliases[e.author]; !alt.IsEmpty() && s.self(alt) {
		return false
	}
	for _, span := range e.mentionSpans() {
		alt := s.book.aliases[span.jid]
		if user(span.jid) && s.self(span.jid) && !s.book.locked[span.jid] && !s.book.locked[alt] &&
			(alt.IsEmpty() || s.self(alt) && s.book.aliases[alt] == span.jid) {
			return true
		}
	}
	return false
}

func messageMentions(text string, info *waE2E.ContextInfo) []mention {
	ids := info.GetMentionedJID()
	if len(ids) == 0 || len(ids) > maxMentions || !mentionToken.MatchString(text) {
		return nil
	}
	var result []mention
	seen := make(map[types.JID]bool)
	for _, raw := range ids {
		if len(raw) > 64 {
			continue
		}
		id := parseAddress(raw)
		if !user(id) || len(id.User) > 20 || strings.Trim(id.User, "0123456789") != "" || seen[id] {
			continue
		}
		seen[id] = true
		result = append(result, mention{jid: id})
	}
	return result
}

func (e *item) mentionIDs() []mentionID {
	var ids []mentionID
	for _, m := range e.mentions {
		ids = append(ids, mentionID(m.jid.String()))
	}
	return ids
}

func (a *archive) resolveMentions(list []mention) bool {
	changed := false
	for i, m := range list {
		alt := a.aliases[m.jid]
		// A confirmed group roster may supply the other address before the
		// device store does. Keep it local to this mention, never the account.
		if alt.IsEmpty() && !m.alias.IsEmpty() && a.aliases[m.alias].IsEmpty() {
			alt = m.alias
		}
		name := ""
		if !a.locked[m.jid] && !a.locked[alt] {
			name = cleanName(a.name(m.jid), a.name(alt))
		}
		if name != m.label || alt != m.alias {
			list[i].label, list[i].alias = name, alt
			changed = true
		}
	}
	return changed
}

// A text token may use the phone number while its context carries a LID,
// or vice versa. Never derive such a pairing from the incoming text.
var mentionToken = regexp.MustCompile(`@[+]?[0-9]{1,20}(?::[0-9]{1,5})?(?:@(?:s\.whatsapp\.net|lid|c\.us))?`)

func mentionBoundary(text string, start, end int) bool {
	if start > 0 {
		prev, _ := utf8.DecodeLastRuneInString(text[:start])
		if !unicode.IsSpace(prev) && !strings.ContainsRune("([{<„«“\"'!?,;:", prev) {
			return false
		}
	}
	if end < len(text) {
		next, _ := utf8.DecodeRuneInString(text[end:])
		if unicode.IsLetter(next) || unicode.IsDigit(next) || unicode.IsMark(next) || strings.ContainsRune("_@/", next) {
			return false
		}
		if next == '.' && end+1 < len(text) {
			after, _ := utf8.DecodeRuneInString(text[end+1:])
			if unicode.IsLetter(after) || unicode.IsDigit(after) {
				return false
			}
		}
	}
	return true
}

type mentionSpan struct {
	start, end int
	label      string
	jid        types.JID
}

func (e *item) mentionSpans() []mentionSpan {
	if len(e.mentions) == 0 {
		return nil
	}
	byID := make(map[string]mention)
	for _, m := range e.mentions {
		for _, id := range []types.JID{m.jid, m.alias} {
			if !user(id) {
				continue
			}
			byID[id.String()] = m
			if old, ok := byID[id.User]; ok && old.jid != m.jid && old.jid != m.alias {
				byID[id.User] = mention{}
			} else {
				byID[id.User] = m
			}
		}
	}
	var spans []mentionSpan
	for _, at := range mentionToken.FindAllStringIndex(e.Text, -1) {
		if !mentionBoundary(e.Text, at[0], at[1]) {
			continue
		}
		key := strings.TrimPrefix(e.Text[at[0]+1:at[1]], "+")
		if strings.Contains(key, "@") {
			key = parseAddress(key).String()
		} else if strings.Contains(key, ":") {
			continue
		}
		if m, ok := byID[key]; ok {
			label := "@" + m.label
			if m.label == "" {
				label = "@Kontakt"
			}
			spans = append(spans, mentionSpan{at[0], at[1], label, m.jid})
		}
	}
	return spans
}

func (e *item) displayText() string {
	var out strings.Builder
	pos := 0
	for _, part := range e.mentionSpans() {
		out.WriteString(e.Text[pos:part.start])
		out.WriteString(part.label)
		pos = part.end
		if out.Len() >= maxTextBytes {
			break
		}
	}
	if pos == 0 {
		return e.Text
	}
	out.WriteString(e.Text[pos:])
	return limited(out.String(), maxTextBytes)
}

// A literal e-mail address is not an extra tag. Only skip an embedded
// address with a dotted domain. A standalone @name always needs validation.
var emailDomain = regexp.MustCompile(`^[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*\.[a-zA-Z]{2,}(?:\b|$)`)

func nextMention(text string) int {
	for pos := 0; pos < len(text); {
		i := strings.IndexByte(text[pos:], '@')
		if i < 0 {
			return -1
		}
		i += pos
		prev, _ := utf8.DecodeLastRuneInString(text[:i])
		if !(unicode.IsLetter(prev) || unicode.IsDigit(prev) || strings.ContainsRune("._+-", prev)) || !emailDomain.MatchString(text[i+1:]) {
			return i
		}
		pos = i + 1
	}
	return -1
}

// A local contact name must not become message text. Only restore an
// unchanged, unambiguous sequence of labels to its original wire tokens.
func (e *item) editText(text string) (*waE2E.Message, bool) {
	spans := e.mentionSpans()
	if len(spans) == 0 {
		return &waE2E.Message{Conversation: &text}, true
	}
	var out strings.Builder
	ids := make(map[string]types.JID)
	var mentioned []string
	for _, part := range spans {
		i := nextMention(text)
		if i < 0 || !strings.HasPrefix(text[i:], part.label) || !mentionBoundary(text, i, i+len(part.label)) || part.jid.IsEmpty() {
			return nil, false
		}
		if old, ok := ids[part.label]; ok {
			if old != part.jid {
				return nil, false
			}
		} else {
			ids[part.label] = part.jid
			mentioned = append(mentioned, part.jid.String())
		}
		out.WriteString(text[:i])
		out.WriteString(e.Text[part.start:part.end])
		text = text[i+len(part.label):]
	}
	if nextMention(text) >= 0 {
		return nil, false
	}
	out.WriteString(text)
	raw := out.String()
	if !forwardText(raw) {
		return nil, false
	}
	return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &raw, ContextInfo: &waE2E.ContextInfo{MentionedJID: mentioned}}}, true
}

// Read from this session's local contacts only. Never fetch a profile from
// WhatsApp or trust a sender-provided display label.
func (s *session) loadMentionProfiles(list []mention) {
	changed := false
	for _, m := range list {
		if s.stopping.Load() || s.ctx.Err() != nil {
			break
		}
		p, alt := s.localProfile(m.jid, types.EmptyJID)
		s.mu.Lock()
		changed = s.book.link(m.jid, alt) || changed
		changed = s.book.put(m.jid, p) || changed
		s.mu.Unlock()
	}
	if changed {
		s.mu.Lock()
		s.book.refreshNames()
		s.mu.Unlock()
	}
}

func (s *session) cachedMentions() []mention {
	s.mu.Lock()
	defer s.mu.Unlock()
	seen := make(map[types.JID]bool)
	var contacts []mention
	for _, thread := range s.book.chats {
		for _, e := range thread.messages {
			for _, m := range e.mentions {
				if !seen[m.jid] {
					seen[m.jid] = true
					contacts = append(contacts, mention{jid: m.jid})
					if len(contacts) == maxChats*2 {
						return contacts
					}
				}
			}
		}
	}
	return contacts
}
