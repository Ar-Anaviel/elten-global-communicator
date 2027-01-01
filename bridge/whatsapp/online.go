package main

import (
	"context"
	"sync"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const (
	maxOnlineChats  = 16
	onlineLifetime  = time.Minute
	onlineFreshness = 30 * time.Second
)

type presenceClient interface {
	SendPresence(context.Context, types.Presence) error
	SubscribePresence(context.Context, types.JID) error
}

type onlinePeer struct {
	account    string
	thread     *conversation
	lid, phone types.JID
}

type onlineWatch struct {
	peer                                   onlinePeer
	available                              bool
	observed, started, subscribed, expires time.Time
	timer                                  *time.Timer
}

type onlineState struct {
	serial  sync.Mutex
	client  presenceClient
	watches map[string]*onlineWatch
}

func (r request) validPresence() bool {
	return r.Op == "presence" && r.Value != nil && callToken.MatchString(r.Account) && user(historyAddress(r.Chat)) &&
		r == (request{Op: r.Op, Account: r.Account, Chat: r.Chat, Value: r.Value})
}

func (s *session) onlinePeer(account, chat string) onlinePeer {
	lid := s.privatePeer(account, chat)
	t := s.book.chats[chat]
	if lid.IsEmpty() || historyAddress(lid.String()) != lid || t.Group || t.chat.String() != chat || t.disappearing || s.selfChat(t.chat) {
		return onlinePeer{}
	}
	pn := s.book.aliases[lid]
	if !pn.IsEmpty() && (pn.Server != types.DefaultUserServer || historyAddress(pn.String()) != pn ||
		s.self(pn) || s.book.aliases[pn] != lid || s.book.locked[pn]) {
		return onlinePeer{}
	}
	return onlinePeer{account, t, lid, pn}
}

// A scheduled watch also needs a persistent title for scheduleTarget.
// Check eligibility without publishing our presence or subscribing.
func (s *session) canObserve(t *conversation) bool {
	return !t.Group && cleanName(t.Title) != "" && s.onlinePeer(s.account, t.ID).thread == t
}

func (s *session) observePresence(e *events.Presence, now time.Time) {
	if e == nil || !user(e.From) || e.From != e.From.ToNonAD() {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for id, w := range s.online.watches {
		if (e.From != w.peer.lid && e.From != w.peer.phone) || w.started.IsZero() || now.Before(w.started) || now.Before(w.observed) ||
			!now.Before(w.expires) || s.onlinePeer(w.peer.account, id) != w.peer {
			continue
		}
		w.observed, w.available = now, !e.Unavailable
	}
}

func (o *onlineState) clear() presenceClient {
	for _, w := range o.watches {
		if w.timer != nil {
			w.timer.Stop()
		}
	}
	client := o.client
	o.watches, o.client = nil, nil
	return client
}

func stopAvailability(client presenceClient) error {
	if client == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return client.SendPresence(ctx, types.PresenceUnavailable)
}

func (s *session) closePresence() {
	s.online.serial.Lock()
	defer s.online.serial.Unlock()
	s.mu.Lock()
	client := s.online.clear()
	s.mu.Unlock()
	_ = stopAvailability(client)
}

// Only the command and expiry paths hold serial. Event callbacks need s.mu
// alone, including when a presence event arrives during SubscribePresence.
func (s *session) dropPresence(chat string, w *onlineWatch) error {
	s.mu.Lock()
	var client presenceClient
	if w != nil && s.online.watches[chat] == w {
		if w.timer != nil {
			w.timer.Stop()
		}
		delete(s.online.watches, chat)
		if len(s.online.watches) == 0 {
			client = s.online.clear()
		}
	}
	s.mu.Unlock()
	return stopAvailability(client)
}

func (s *session) expirePresence(chat string, w *onlineWatch) {
	s.online.serial.Lock()
	defer s.online.serial.Unlock()
	if !time.Now().Before(w.expires) {
		_ = s.dropPresence(chat, w)
	}
}

func (s *session) presence(ctx context.Context, r request, client presenceClient) response {
	if !r.validPresence() {
		return fail("format")
	}
	s.online.serial.Lock()
	defer s.online.serial.Unlock()
	s.mu.Lock()
	if s.phase != "ready" || s.account != r.Account || s.stopping.Load() || ctx.Err() != nil {
		s.mu.Unlock()
		return fail("unavailable")
	}
	w := s.online.watches[r.Chat]
	peer := s.onlinePeer(r.Account, r.Chat)
	if !*r.Value || peer.thread == nil || w != nil && peer != w.peer {
		s.mu.Unlock()
		if err := s.dropPresence(r.Chat, w); err != nil {
			return networkFailure(err)
		}
		if *r.Value {
			return fail("unavailable")
		}
		return response{"ok": true, "online": false}
	}
	now := time.Now()
	start := len(s.online.watches) == 0
	if w == nil {
		if len(s.online.watches) >= maxOnlineChats {
			s.mu.Unlock()
			return fail("busy")
		}
		if start {
			s.online.watches = make(map[string]*onlineWatch)
			s.online.client = client
		}
		w = &onlineWatch{peer: peer}
		s.online.watches[r.Chat] = w
	} else if !now.Before(w.expires) {
		w.available, w.started, w.subscribed = false, time.Time{}, time.Time{}
	}
	w.expires = now.Add(onlineLifetime)
	if w.timer == nil {
		w.timer = time.AfterFunc(onlineLifetime, func() { s.expirePresence(r.Chat, w) })
	} else {
		w.timer.Reset(onlineLifetime)
	}
	s.mu.Unlock()

	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	var err error
	if start {
		err = client.SendPresence(ctx, types.PresenceAvailable)
	}
	s.mu.Lock()
	if err == nil && ctx.Err() == nil && s.online.watches[r.Chat] == w && s.onlinePeer(r.Account, r.Chat) == peer &&
		time.Since(w.subscribed) >= 15*time.Second {
		w.subscribed = time.Now()
		if w.started.IsZero() {
			w.started = w.subscribed
		}
		s.mu.Unlock()
		err = client.SubscribePresence(ctx, peer.lid)
		s.mu.Lock()
	}
	current := s.online.watches[r.Chat] == w && s.onlinePeer(r.Account, r.Chat) == peer && ctx.Err() == nil
	age := time.Since(w.observed)
	online := w.available && age >= 0 && age < onlineFreshness
	s.mu.Unlock()
	if err != nil || !current {
		_ = s.dropPresence(r.Chat, w)
		if err != nil {
			return networkFailure(err)
		}
		return fail("unavailable")
	}
	return response{"ok": true, "online": online}
}
