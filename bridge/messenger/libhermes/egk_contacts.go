// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"context"
	"errors"
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

var ErrEncryption = errors.New("encrypted direct chat unavailable")

// Only an existing inbox chat may expose its ID alongside the display fields.
type Recipient struct {
	ID, Name, Detail string
	localName        string
	ambiguous        bool
	hadThread        bool
	inInbox          bool
}

// ExistingChat distinguishes a new contact from an unsafe or unavailable
// destination. Existing chats use Send, which supports both direct transports.
func (p Recipient) ExistingChat() (string, bool) {
	if p.ambiguous || (p.hadThread && !p.inInbox) {
		return "", false
	}
	if p.inInbox {
		return p.ID, true
	}
	return "", true
}

var numericAddress = regexp.MustCompile(`[0-9]{6,}`)

func personLabel(value string) string {
	value = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return ' '
		}
		return r
	}, value)
	label := []rune(strings.Join(strings.Fields(value), " "))
	value = string(label[:min(160, len(label))])
	if strings.IndexFunc(value, unicode.IsLetter) < 0 || numericAddress.MatchString(value) || strings.EqualFold(value, "unknown") {
		return ""
	}
	return value
}

func (c *Core) Recipients(ctx context.Context, query string) ([]Recipient, error) {
	self := c.Owner()
	var results []*table.LSInsertSearchResult
	var err error
	if query != "" {
		results, err = c.searchResults(ctx, query, []table.SearchType{
			table.SearchTypeContact, table.SearchTypeNonContact, table.SearchTypeTAMContact,
		})
	}
	if self == "" || self != c.Owner() {
		return nil, ErrAccount
	}
	people := c.recipientResults(self, query, results)
	if len(people) == 0 && err != nil {
		return nil, err
	}
	return people, nil
}

// A search must not persist strangers in the local address book or create threads.
func (c *Core) recipientResults(self, query string, results []*table.LSInsertSearchResult) []Recipient {
	var candidates []Recipient
	seen := map[string]bool{}
	excluded := map[string]bool{}
	for _, r := range results {
		if r == nil || (r.Query != "" && !strings.EqualFold(r.Query, query)) || r.GetFBID() <= 0 {
			continue
		}
		id := id64(r.GetFBID())
		if (r.Type_ != table.SearchTypeContact && r.Type_ != table.SearchTypeNonContact && r.Type_ != table.SearchTypeTAMContact) ||
			(r.ThreadType != table.ONE_TO_ONE && r.ThreadType != table.ENCRYPTED_OVER_WA_ONE_TO_ONE) ||
			!r.CanViewerMessage || r.IsRestrictedByViewer {
			excluded[id] = true
			continue
		}
		name := personLabel(r.GetName())
		if seen[id] || name == "" {
			continue
		}
		seen[id] = true
		candidates = append(candidates, Recipient{ID: id, Name: name, Detail: personLabel(r.ContextLine), localName: c.store.ContactName(id)})
	}
	// SQLite's LIKE only folds ASCII, so match non-ASCII queries in Go.
	needle := strings.ToLower(query)
	filter := query
	if strings.IndexFunc(query, func(r rune) bool { return r > unicode.MaxASCII }) >= 0 {
		filter = ""
	}
	for _, contact := range c.store.SearchContacts(filter, self, -1) {
		if seen[contact.ID] || !strings.Contains(strings.ToLower(contact.Name), needle) {
			continue
		}
		if name := personLabel(contact.Name); name != "" {
			candidates = append(candidates, Recipient{ID: contact.ID, Name: name, localName: contact.Name})
		}
	}
	type label struct{ name, detail string }
	counts := make(map[label]int)
	key := func(p Recipient) label { return label{strings.ToLower(p.Name), strings.ToLower(p.Detail)} }
	people := make([]Recipient, 0, 30)
	for _, p := range candidates {
		// Check namesakes past the result limit without looking up unrelated
		// threads. A hidden or group thread must not block a valid person.
		if excluded[p.ID] || (len(people) == 30 && counts[key(p)] == 0) {
			continue
		}
		thread, err := c.directDestination(self, p.ID)
		if err != nil {
			continue
		}
		counts[key(p)]++
		if len(people) < 30 {
			p.hadThread = thread != nil
			p.inInbox = thread != nil && thread.LastActivity > 0
			people = append(people, p)
		}
	}
	for i, p := range people {
		people[i].ambiguous = counts[key(p)] > 1
	}
	return people
}

// Direct chats are keyed by the other person's ID. A stale mapping must never
// redirect a first message to a group, a different user, or a hidden thread.
func (c *Core) directDestination(self, id string) (*threadRow, error) {
	n, err := strconv.ParseInt(id, 10, 64)
	if err != nil || n <= 0 || id64(n) != id || id == self || self == "" || c.threadID(n) != id {
		return nil, ErrAccount
	}
	t := c.store.GetThread(id)
	if t != nil && (!t.Visible() || t.IsRequest() ||
		(t.Type != table.ENCRYPTED_OVER_WA_ONE_TO_ONE && t.Type != table.ONE_TO_ONE)) {
		return nil, ErrAccount
	}
	for _, member := range c.store.Participants(id) {
		if member.UserID != self && member.UserID != id {
			return nil, ErrAccount
		}
	}
	return t, nil
}

func (c *Core) checkRecipient(self string, person Recipient) (*threadRow, error) {
	if _, ok := person.ExistingChat(); !ok || c.Owner() != self || person.Name == "" {
		return nil, ErrAccount
	}
	if name := c.store.ContactName(person.ID); name != person.localName && personLabel(name) != person.Name {
		return nil, ErrAccount
	}
	t, err := c.directDestination(self, person.ID)
	if t == nil && person.hadThread {
		return nil, ErrAccount
	}
	if err == nil && t != nil && t.Type != table.ENCRYPTED_OVER_WA_ONE_TO_ONE {
		return nil, ErrEncryption
	}
	return t, err
}

func (c *Core) StartChat(ctx context.Context, self string, person Recipient, text string) (string, error) {
	t, err := c.checkRecipient(self, person)
	if err != nil {
		return "", err
	}
	if t == nil {
		if err = c.createDirectChat(ctx, person.ID); err != nil {
			return "", err
		}
		if _, err = c.checkRecipient(self, person); err != nil {
			return "", err
		}
		c.store.EnsureEncryptedDirectThread(person.ID, self)
		t, err = c.checkRecipient(self, person)
		if err != nil {
			return "", err
		}
		if t == nil {
			return "", ErrEncryption
		}
	}
	if c.Ended() || !c.Online() || c.Owner() != self || ctx.Err() != nil {
		return "", ErrAccount
	}
	id, err := c.sendEncryptedText(ctx, t, text, "", nil)
	if err == nil && c.Owner() == self && person.localName == "" && c.store.ContactName(person.ID) == "" {
		c.store.UpsertContact(person.ID, person.Name, "")
	}
	return id, err
}
