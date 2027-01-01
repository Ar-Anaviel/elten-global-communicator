package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"egc.local/messenger/libhermes"
	"egc.local/sessionvault/messagetext"
)

type recipientClient interface {
	Owner() string
	Recipients(context.Context, string) ([]libhermes.Recipient, error)
	StartChat(context.Context, string, libhermes.Recipient, string) (string, error)
}

// Only this short-lived selection in the current inbox maps UI tokens to people.
type recipientList struct {
	account string
	expires time.Time
	people  map[string]libhermes.Recipient
}

func (list *recipientList) take() recipientList {
	current := *list
	*list = recipientList{}
	return current
}

func (list *recipientList) search(ctx context.Context, c recipientClient, q *inboxCommand) response {
	if q.Query == nil || utf8.RuneCountInString(*q.Query) > 120 || strings.IndexFunc(*q.Query, unicode.IsControl) >= 0 {
		return failure("format")
	}
	ctx, cancel := context.WithTimeout(ctx, 13*time.Second)
	defer cancel()
	people, err := c.Recipients(ctx, strings.TrimSpace(*q.Query))
	if c.Owner() != q.Account {
		return failure("unavailable")
	}
	if err != nil {
		if ctx.Err() != nil {
			return failure("timeout")
		}
		return failure("service")
	}
	items := make([]response, 0, len(people))
	list.account = q.Account
	list.expires = time.Now().Add(10 * time.Minute)
	list.people = make(map[string]libhermes.Recipient, len(people))
	for _, person := range people {
		var key [32]byte
		rand.Read(key[:])
		token := hex.EncodeToString(key[:])
		list.people[token] = person
		item := response{"recipient": token, "title": person.Name}
		if person.Detail != "" {
			item["detail"] = person.Detail
		}
		if chat, available := person.ExistingChat(); !available {
			item["chat_unavailable"] = true
		} else if chat != "" {
			item["chat"] = chat
		}
		items = append(items, item)
	}
	return response{"ok": true, "items": items}
}

func (list recipientList) start(ctx context.Context, c recipientClient, q *inboxCommand) response {
	if strings.TrimSpace(q.Text) == "" || !messagetext.Fits(q.Text, messagetext.Messenger) || !validToken.MatchString(q.Recipient) {
		return failure("format")
	}
	person, ok := list.people[q.Recipient]
	if !ok || q.Account != list.account || !time.Now().Before(list.expires) || c.Owner() != list.account {
		return failure("unavailable")
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	id, err := c.StartChat(ctx, q.Account, person, q.Text)
	switch {
	case errors.Is(err, libhermes.ErrAccount):
		return failure("unavailable")
	case errors.Is(err, libhermes.ErrEncryption):
		return failure("encryption")
	case err != nil || c.Owner() != list.account:
		return failure("uncertain")
	}
	result := response{"ok": true, "chat": person.ID}
	if id != "" {
		result["id"] = id
	}
	return result
}
