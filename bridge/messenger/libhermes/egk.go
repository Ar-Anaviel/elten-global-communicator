// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"context"
	"database/sql"
	"errors"
	"strconv"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/whatsmeow/store/sqlstore"
	waLog "go.mau.fi/whatsmeow/util/log"
)

var ErrAccount = errors.New("messenger account mismatch")
var ErrLocal = errors.New("messenger store unavailable")
var ErrPending = errors.New("encrypted connection pending")

// Embedded uses two private in-memory databases owned by the caller. There
// is no browser session, media cache or application log on disk.
func Embedded(ctx context.Context, db, keys *sql.DB) (*Core, error) {
	if err := initStoreSchema(ctx, db); err != nil {
		return nil, ErrLocal
	}
	c := &Core{embedded: true, log: zerolog.Nop(), store: &Store{db: db}, pending: make(map[string]pendingSend), retryNow: make(chan struct{}, 1)}
	c.wa = sqlstore.NewWithDB(keys, "sqlite", waLog.Noop)
	if err := c.wa.Upgrade(ctx); err != nil {
		return nil, ErrLocal
	}
	return c, nil
}

func (c *Core) SignIn(ctx context.Context, cli *messagix.Client) error {
	user, tbl, err := cli.LoadMessagesPage(ctx)
	if err != nil {
		return err
	}
	ck := cli.GetCookies()
	if ck == nil || user == nil || user.GetFBID() <= 0 || user.GetFBID() != ck.GetUserID() {
		return ErrAccount
	}
	self := id64(user.GetFBID())
	existing := c.store.Get("egk.owner")
	if existing != "" && existing != self {
		return ErrAccount
	}
	if c.store.Get(kvWADeviceID) != "" && c.loadDevice(ctx, user.GetFBID()) == nil {
		return ErrLocal
	}
	c.store.Set("egk.owner", self)
	c.mu.Lock()
	c.cookies = ck
	c.account = accountFromUser(user)
	c.mu.Unlock()
	if err := c.restoreReadPositions(ctx, ""); err != nil {
		return ErrLocal
	}
	c.attach(cli, tbl)
	return c.waitForSignIn(ctx)
}

func (c *Core) rememberSessionError(err error) {
	if cause := sessionRejection(err); cause != nil {
		c.sessionError.CompareAndSwap(nil, &cause)
		c.invalidated.Store(true)
	}
}

func (c *Core) SessionError() error {
	if cause := c.sessionError.Load(); cause != nil {
		return *cause
	}
	return nil
}

func (c *Core) waitForSignIn(ctx context.Context) error {
	ticker := time.NewTicker(120 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
		case <-ticker.C:
		}
		if err := c.SessionError(); err != nil {
			return err
		}
		if ctx.Err() != nil {
			return ErrPending
		}
		if c.client() == nil {
			return ErrAccount
		}
		if c.Online() {
			return nil
		}
	}
}

func (c *Core) Stop()         { c.disconnect() }
func (c *Core) Owner() string { return c.selfID() }
func (c *Core) Online() bool {
	cli, e := c.client(), c.e2eeClient()
	return cli != nil && cli.IsConnected() && e != nil && e.IsConnected() && e.IsLoggedIn()
}
func (c *Core) Ended() bool        { return c.client() == nil || c.invalidated.Load() }
func (c *Core) HasDevice() bool    { return c.store.Get(kvWADeviceID) != "" }
func (c *Core) HistoryReady() bool { return c.historyStatus().Ready }
func (c *Core) Restore(ctx context.Context, pin string) error {
	status, err := c.restoreHistory(ctx, pin)
	if err != nil {
		return err
	}
	if !status.Ready {
		return ErrLocal
	}
	return nil
}

func (c *Core) inbox(limit int, extra string) (string, []apiConversation, bool) {
	c.mu.Lock()
	name := ""
	if c.account != nil {
		name = c.account.Name
	}
	c.mu.Unlock()
	rows := c.store.ListThreads()
	chats := make([]apiConversation, 0, min(len(rows), limit))
	more := false
	for _, row := range rows {
		if row.IsRequest() || !row.Visible() {
			continue
		}
		if len(chats) >= limit && row.ID != extra {
			more = true
			if extra == "" {
				break
			}
			continue
		}
		chats = append(chats, c.store.Conversation(row, c.selfID()))
		if row.ID == extra {
			extra = ""
		}
	}
	return name, chats, more
}

func (c *Core) Visible(id string) bool {
	row := c.store.GetThread(id)
	return row != nil && row.Visible() && !row.IsRequest()
}

func (c *Core) Page(ctx context.Context, id string, before int64, limit int) (apiMessagesPage, error) {
	row := c.store.GetThread(id)
	if row == nil || !c.Visible(id) {
		return apiMessagesPage{}, ErrAccount
	}
	// The newest encrypted page is refreshed separately. Do not retry a
	// failed request through automatic backfill on every local history poll.
	encrypted := row.Type.IsWhatsApp() && c.HistoryReady()
	if encrypted {
		c.store.prepareHistoryCoverage(id)
	}
	archive := encrypted && c.store.Get(historyEndKey+id) == ""
	localOnly := archive && c.store.Get(historyHeadKey+id) == ""
	var page apiMessagesPage
	if localOnly {
		// No verified interval yet. Keep the local view available offline
		// without advancing any archive cursor or claiming remote coverage.
		local := c.store.ListMessages(id, before, limit)
		page = c.messagesPage(local, len(local) >= limit)
	} else {
		if archive && before > 0 {
			// A page of disconnected cached messages cannot fill a gap.
			cursor, _ := strconv.ParseInt(c.store.Get(historyCursorKey+id), 10, 64)
			local := c.store.listMessagesInRange(id, before, cursor, limit)
			if len(local) < limit && cursor > 0 {
				if _, err := c.fetchSecureHistory(ctx, id, cursor, limit); err != nil && len(local) == 0 {
					return apiMessagesPage{}, err
				}
			}
		}
		page = c.listMessages(id, before, limit, archive)
	}
	if limit > 0 && len(page.Messages) >= limit && (localOnly || !c.canFetchOlder(id)) {
		// A full page (including timestamp ties) may be the entire local
		// history. Keep server pagination intact while it can still backfill.
		err := c.store.db.QueryRowContext(ctx, `SELECT EXISTS(
			SELECT 1 FROM messages WHERE thread_id=? AND timestamp>=0 AND timestamp<?
		)`, id, page.Messages[0].Timestamp).Scan(&page.HasMore)
		if err != nil {
			return apiMessagesPage{}, ErrLocal
		}
	}
	return page, nil
}
func (c *Core) HasMessage(id, mid string) bool {
	m := c.store.GetMessage(mid)
	return m != nil && m.ThreadID == id && !m.IsUnsent
}
func (c *Core) Send(ctx context.Context, id, text, reply string) (string, error) {
	if reply != "" && !c.HasMessage(id, reply) {
		return "", ErrAccount
	}
	return c.sendText(ctx, id, text, reply, nil)
}
func (c *Core) Edit(ctx context.Context, id, mid, text string) error {
	row := c.store.GetMessage(mid)
	if row == nil || row.ThreadID != id || !row.toAPI(c.selfID(), nil).canEdit(time.Now()) {
		return ErrAccount
	}
	return c.editMessage(ctx, id, mid, text)
}
func (c *Core) React(ctx context.Context, id, mid, emoji string) error {
	row := c.store.GetMessage(mid)
	if row == nil || row.ThreadID != id || row.IsUnsent || row.IsSystem {
		return ErrAccount
	}
	if emoji == "" && c.store.Reaction(mid, c.selfID()) == "" {
		return ErrAccount
	}
	return c.react(ctx, id, mid, emoji)
}
func (c *Core) Mute(ctx context.Context, id string, muted bool, duration time.Duration) error {
	return c.muteThread(ctx, id, muted, duration)
}
func (c *Core) MarkRead(ctx context.Context, id, mid string) (int, error) {
	return c.readThrough(ctx, id, mid, true, c.publishRead)
}
