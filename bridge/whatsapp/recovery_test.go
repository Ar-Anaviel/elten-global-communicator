package main

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type recoveryFixture struct {
	s       *session
	handler whatsmeow.EventHandler
	patches map[appstate.WAPatchName][]any
	groups  []*types.GroupInfo
	fail    appstate.WAPatchName
	queries int
}

func recoverySession(t *testing.T) *recoveryFixture {
	s := offline(t)
	s.phase = "ready"
	s.markRead = func(context.Context, []string, time.Time, types.JID, types.JID, ...types.ReceiptType) error {
		t.Fatal("sent a read receipt")
		return nil
	}
	return &recoveryFixture{s: s, patches: make(map[appstate.WAPatchName][]any)}
}

func (f *recoveryFixture) AddEventHandler(fn whatsmeow.EventHandler) uint32 {
	f.handler = fn
	return 1
}

func (f *recoveryFixture) RemoveEventHandler(id uint32) bool {
	if id != 1 {
		return false
	}
	f.handler = nil
	return true
}

func (f *recoveryFixture) FetchAppState(ctx context.Context, patch appstate.WAPatchName, full, onlyOnce bool) error {
	if _, ok := ctx.Deadline(); !ok || !full || onlyOnce {
		return fmt.Errorf("unbounded or incremental recovery")
	}
	for _, ev := range f.patches[patch] {
		f.s.event(ev)
		f.handler(ev)
	}
	if patch == f.fail {
		return context.DeadlineExceeded
	}
	return ctx.Err()
}

func (f *recoveryFixture) GetJoinedGroups(ctx context.Context) ([]*types.GroupInfo, error) {
	f.queries++
	return f.groups, ctx.Err()
}

func readRange(j types.JID, ts int64) *events.MarkChatAsRead {
	return &events.MarkChatAsRead{JID: j, FromFullSync: true, Timestamp: time.Now(),
		Action: &waSyncAction.MarkChatAsReadAction{Read: new(true), MessageRange: &waSyncAction.SyncActionMessageRange{
			LastMessageTimestamp: new(ts), Messages: []*waSyncAction.SyncActionMessage{
				{Key: &waCommon.MessageKey{RemoteJID: new(j.String()), FromMe: new(false), ID: new("last")}, Timestamp: new(ts)},
			},
		}}}
}

func recoveryContact(j types.JID, name string) *events.Contact {
	return &events.Contact{JID: j, FromFullSync: true, Action: &waSyncAction.ContactAction{FullName: new(name)}}
}

func lockedAction(j types.JID) *events.AppState {
	return &events.AppState{Index: []string{appstate.IndexLock, j.String()},
		SyncActionValue: &waSyncAction.SyncActionValue{LockChatAction: &waSyncAction.LockChatAction{Locked: new(true)}}}
}

func TestRecoveryKeepsOnlyExistingNamedChatRanges(t *testing.T) {
	f := recoverySession(t)
	direct := types.NewJID("12025550120", types.DefaultUserServer)
	noName := types.NewJID("12025550121", types.DefaultUserServer)
	noChat := types.NewJID("12025550122", types.DefaultUserServer)
	group := types.NewJID("111", types.GroupServer)
	unrelated := types.NewJID("112", types.GroupServer)
	stamp := time.Now().Unix() - 300
	latest := readRange(direct, stamp)
	latest.Action.MessageRange.Messages = append(latest.Action.MessageRange.Messages, readRange(direct, stamp-1).Action.MessageRange.Messages...)
	f.patches[appstate.WAPatchRegularLow] = []any{
		latest, readRange(direct, stamp-3600), readRange(noName, stamp), readRange(group, stamp-15),
		&events.Pin{JID: noChat, FromFullSync: true, Action: &waSyncAction.PinAction{Pinned: new(true)}},
	}
	f.patches[appstate.WAPatchCriticalUnblockLow] = []any{
		recoveryContact(direct, "Ola"), recoveryContact(noName, "+1 202 555 0121"), recoveryContact(noChat, "Kasia"),
	}
	f.groups = []*types.GroupInfo{
		{JID: group, GroupName: types.GroupName{Name: "Próba"}},
		{JID: unrelated, GroupName: types.GroupName{Name: "Inna grupa"}},
	}
	if err := f.s.recoverFrom(t.Context(), f); err != nil {
		t.Fatal(err)
	}
	if f.handler != nil || len(f.s.book.chats) != 2 || f.queries != 1 {
		t.Fatal("unexpected chat list or handler leak")
	}
	d := f.s.book.lookup(direct)
	if d == nil || !d.ReadOnly || !d.recovered || d.Title != "Ola" || d.Time != stamp || len(d.messages) != 0 || d.Preview != nil {
		t.Fatal("wrong direct chat metadata")
	}
	if d.oldest == nil || d.oldest.Chat != direct || d.oldest.ID != "last" || d.oldest.IsFromMe || d.oldest.Timestamp.Unix() != stamp {
		t.Fatal("invalid paging anchor")
	}
	if g := f.s.book.lookup(group); g == nil || !g.Group || g.Title != "Próba" || !g.ReadOnly {
		t.Fatal("missing or writable recovered group")
	}
}

func TestRecoveryRejectsHiddenStaleAndUnrelatedRanges(t *testing.T) {
	f := recoverySession(t)
	stamp := time.Now().Unix() - 60
	j := func(n int) types.JID { return types.NewJID(fmt.Sprint(n), types.GroupServer) }
	empty, mismatch, invalid := readRange(j(6), stamp), readRange(j(7), stamp), readRange(j(8), stamp)
	empty.Action.MessageRange.Messages = nil
	mismatch.Action.MessageRange.Messages[0].Key.RemoteJID = new(j(1).String())
	invalid.Action.MessageRange.Messages[0].Timestamp = nil
	f.patches[appstate.WAPatchRegularLow] = []any{
		readRange(j(1), stamp), readRange(j(2), stamp), readRange(j(3), stamp), readRange(j(4), stamp),
		readRange(j(5), stamp-91*86400), empty, mismatch, invalid, readRange(j(9), stamp+1800),
		lockedAction(j(1)), &events.Archive{JID: j(2), FromFullSync: true, Action: &waSyncAction.ArchiveChatAction{Archived: new(true)}},
	}
	f.patches[appstate.WAPatchRegularHigh] = []any{
		&events.DeleteChat{JID: j(3), FromFullSync: true}, &events.ClearChat{JID: j(4), FromFullSync: true},
	}
	if err := f.s.recoverFrom(t.Context(), f); err != nil || len(f.s.book.chats) != 0 || f.queries != 0 {
		t.Fatal("invalid candidates reached group lookup")
	}
}

func TestRecoveryHonoursAliasesAndLiveMessages(t *testing.T) {
	f := recoverySession(t)
	stamp := time.Now().Unix() - 120
	a, b := types.NewJID("10", types.DefaultUserServer), types.NewJID("11", types.HiddenUserServer)
	live := types.NewJID("12", types.DefaultUserServer)
	contact := recoveryContact(a, "Jedna osoba")
	contact.Action.LidJID = new(b.String())
	f.patches[appstate.WAPatchRegularLow] = []any{readRange(a, stamp), readRange(live, stamp), sampleEvent(live, "new", stamp+20)}
	f.patches[appstate.WAPatchRegularHigh] = []any{
		&events.DeleteChat{JID: b, FromFullSync: true}, &events.DeleteChat{JID: live, FromFullSync: true},
	}
	f.patches[appstate.WAPatchCriticalUnblockLow] = []any{contact}
	if err := f.s.recoverFrom(t.Context(), f); err != nil {
		t.Fatal(err)
	}
	c := f.s.book.lookup(live)
	if len(f.s.book.chats) != 1 || c == nil || c.ReadOnly || c.recovered || c.Time != stamp+20 || c.byID["new"] == nil {
		t.Fatal("removed alias restored or live chat overwritten")
	}
	f.s.event(&events.DeleteChat{JID: live})
	if len(f.s.book.chats) != 0 {
		t.Fatal("real deletion ignored")
	}
}

func TestRecoveryDoesNotPublishPartialResults(t *testing.T) {
	for _, patch := range []appstate.WAPatchName{appstate.WAPatchRegularLow, appstate.WAPatchRegularHigh, appstate.WAPatchCriticalUnblockLow} {
		f := recoverySession(t)
		peer := types.NewJID("12", types.DefaultUserServer)
		f.patches[appstate.WAPatchRegularLow] = []any{readRange(peer, time.Now().Unix()-50)}
		f.patches[appstate.WAPatchCriticalUnblockLow] = []any{recoveryContact(peer, "Marta")}
		f.fail = patch
		if err := f.s.recoverFrom(t.Context(), f); !errors.Is(err, context.DeadlineExceeded) || f.handler != nil || len(f.s.book.chats) != 0 {
			t.Fatalf("failed recovery published results at %s", patch)
		}
	}
	f := recoverySession(t)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err := f.s.recoverFrom(ctx, f); !errors.Is(err, context.Canceled) || f.handler != nil {
		t.Fatal("cancelled recovery")
	}
}

func TestRecoveryNeverGuessesMessageDirectionOrReusesDeletedKeys(t *testing.T) {
	f := recoverySession(t)
	ts := time.Now().Unix() - 3
	j, gone := types.NewJID("13", types.DefaultUserServer), types.NewJID("14", types.DefaultUserServer)
	action := readRange(j, ts)
	action.Action.MessageRange.LastMessageTimestamp = nil
	action.Action.MessageRange.Messages[0].Key.FromMe = nil
	f.patches[appstate.WAPatchRegularLow] = []any{action, readRange(gone, ts)}
	f.patches[appstate.WAPatchRegularHigh] = []any{
		&events.DeleteForMe{ChatJID: j, MessageID: "different", FromFullSync: true},
		&events.DeleteForMe{ChatJID: gone, MessageID: "last", FromFullSync: true},
	}
	f.patches[appstate.WAPatchCriticalUnblockLow] = []any{recoveryContact(j, "A"), recoveryContact(gone, "B")}
	if err := f.s.recoverFrom(t.Context(), f); err != nil {
		t.Fatal(err)
	}
	c := f.s.book.lookup(j)
	if c == nil || c.Time != ts || c.oldest != nil || len(f.s.book.chats) != 1 {
		t.Fatal("unknown direction fabricated, or unrelated deletion applied")
	}
}
