package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"net"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	_ "modernc.org/sqlite"
)

type session struct {
	groupInfo     func(context.Context, types.JID) (*types.GroupInfo, error)
	sendPeer      func(context.Context, *waE2E.Message) (whatsmeow.SendResponse, error)
	retryFile     func(context.Context, *types.MessageInfo, []byte) error
	markRead      func(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error
	sendReadState sendPatch
	client        *whatsmeow.Client
	db            *sql.DB
	ctx           context.Context
	cancel        context.CancelFunc
	firstQR       chan struct{}
	stopping      atomic.Bool
	vault         *vault
	saveMu        sync.Mutex
	remembered    bool
	paired        bool
	retryAt       time.Time
	retries       int
	snapshotReady bool
	storageFailed atomic.Bool
	stopSaves     context.CancelFunc
	savesDone     chan struct{}
	history       historyStore
	calls         callTracker
	voice         voiceSession

	mu           sync.Mutex
	recovery     string
	stopRecovery context.CancelFunc
	recoveryDone chan struct{}
	phase        string
	deadline     time.Time
	account      string
	deleteSecret [32]byte
	book         archive
	probed       *phoneTarget
	groupChoice  *groupSelection
	online       onlineState
	mediaReplies chan *events.Message
	mediaRetry   *pendingMediaRetry
}

func openSession(data []byte) (*session, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	db, err := memoryStore(ctx, data)
	if err != nil {
		return nil, err
	}
	sqlStore := sqlstore.NewWithDB(db, "sqlite3", waLog.Noop)
	if err := sqlStore.Upgrade(ctx); err != nil {
		db.Close()
		return nil, err
	}
	device, err := sqlStore.GetFirstDevice(ctx)
	if err != nil {
		db.Close()
		return nil, err
	}
	if data != nil && device.GetJID().IsEmpty() {
		db.Close()
		return nil, errStorage
	}
	lifetime, stop := context.WithCancel(context.Background())
	client := whatsmeow.NewClient(device, waLog.Noop)
	client.BackgroundEventCtx = lifetime
	client.EnableDecryptedEventBuffer = false
	client.UseRetryMessageStore = false
	client.SetProxy(nil)
	client.SetMediaHTTPClient(mediaHTTPClient())
	s := &session{
		client: client, markRead: client.MarkRead, sendPeer: client.SendPeerMessage, db: db, ctx: lifetime, cancel: stop,
		retryFile:     client.SendMediaRetryReceipt,
		sendReadState: client.SendAppState,
		phase:         "waiting", firstQR: make(chan struct{}, 1),
		book: newArchive(),
	}
	client.AddEventHandler(s.event)
	s.voice.engine = newVoiceEngine(client)
	s.groupInfo = client.GetGroupInfo
	s.calls.reject = client.RejectCall
	return s, nil
}

func (s *session) restore() response {
	if phase := s.status(); terminalPhase(phase) {
		return fail(phase)
	}
	s.restoreHistory()
	timer := time.AfterFunc(18*time.Second, s.cancel)
	defer timer.Stop()
	if err := s.client.ConnectContext(s.ctx); err != nil {
		return networkFailure(err)
	}
	s.startSaves()
	return response{"ok": true}
}

func (s *session) remember(profile string) response {
	if s.vault == nil || (profile != "" && profile != s.vault.profile) {
		return fail("format")
	}
	if phase := s.status(); terminalPhase(phase) {
		return fail(phase)
	} else if !s.snapshotReady || phase != "ready" {
		return fail("busy")
	}
	s.saveMu.Lock()
	defer s.saveMu.Unlock()
	if !s.remembered {
		if s.vault.save(s.db, false) != nil {
			return fail("storage")
		}
		s.remembered = true
	} else if s.stopSaves == nil && s.checkpoint() != nil {
		return fail("storage")
	}
	if s.stopSaves == nil {
		s.startSaves()
	}
	return response{"ok": true}
}

func (s *session) checkpoint() error {
	s.mu.Lock()
	ready := (s.account != "" || s.paired) && !terminalPhase(s.phase)
	s.mu.Unlock()
	if !ready {
		return nil
	}
	err := s.vault.save(s.db, true)
	if err == nil {
		s.checkpointHistory()
	}
	return err
}

func (s *session) startSaves() {
	ctx, stop := context.WithCancel(s.ctx)
	s.stopSaves = stop
	s.savesDone = make(chan struct{})
	go func() {
		defer close(s.savesDone)
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				s.saveChanges()
			}
		}
	}()
}

func (s *session) saveChanges() {
	if s.checkpoint() != nil {
		s.storageFailed.Store(true)
	}
}

func (s *session) pair(phone string) response {
	label := pairingDisplayName(runtime.GOOS)
	if label == "" {
		return fail("unsupported")
	}
	ctx, cancel := context.WithTimeout(s.ctx, 18*time.Second)
	defer cancel()
	stopTimeout := context.AfterFunc(ctx, s.cancel)
	defer stopTimeout()
	if err := s.client.ConnectContext(s.ctx); err != nil {
		return networkFailure(err)
	}
	select {
	case <-ctx.Done():
		return fail("timeout")
	case <-s.firstQR:
		if s.status() != "waiting" {
			return fail("denied")
		}
	}
	code, err := s.client.PairPhone(ctx, phone, true, whatsmeow.PairClientChrome, label)
	if err != nil {
		return networkFailure(err)
	}
	s.mu.Lock()
	s.deadline = time.Now().Add(150 * time.Second)
	s.mu.Unlock()
	return response{"ok": true, "code": code}
}

func networkFailure(err error) response {
	var networkError net.Error
	switch {
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, whatsmeow.ErrIQTimedOut):
		return fail("timeout")
	case errors.Is(err, whatsmeow.ErrIQLocked), errors.Is(err, whatsmeow.ErrIQRateOverLimit), errors.Is(err, whatsmeow.ErrIQResourceLimit):
		return fail("busy")
	case errors.Is(err, whatsmeow.ErrNotLoggedIn), errors.Is(err, store.ErrDeviceDeleted):
		return fail("expired")
	case errors.Is(err, whatsmeow.ErrNotConnected), errors.Is(err, whatsmeow.ErrIQDisconnected), errors.As(err, &networkError):
		return fail("offline")
	case errors.Is(err, whatsmeow.ErrIQNotAuthorized), errors.Is(err, whatsmeow.ErrIQForbidden), errors.Is(err, whatsmeow.ErrIQNotAllowed):
		return fail("denied")
	case errors.Is(err, whatsmeow.ErrIQBadRequest), errors.Is(err, whatsmeow.ErrPhoneNumberTooShort), errors.Is(err, whatsmeow.ErrPhoneNumberIsNotInternational):
		return fail("format")
	case errors.Is(err, whatsmeow.ErrIQNotFound):
		return fail("unavailable")
	default:
		return fail("service")
	}
}

// PermanentDisconnect means whatsmeow will not reconnect. Only LoggedOut
// confirms unlinking. Never expose raw nodes or upstream descriptions over IPC.
func disconnectReason(event events.PermanentDisconnect) string {
	switch event.(type) {
	case *events.LoggedOut:
		return "expired"
	case *events.StreamReplaced:
		return "wa_replaced"
	case *events.ClientOutdated:
		return "wa_outdated"
	case *events.TemporaryBan:
		return "wa_ban"
	default:
		return "wa_refused"
	}
}

func terminalPhase(phase string) bool {
	switch phase {
	case "expired", "wa_replaced", "wa_outdated", "wa_ban", "wa_refused":
		return true
	}
	return false
}

func (s *session) endSession(event any) {
	reason := "expired"
	if permanent, ok := event.(events.PermanentDisconnect); ok {
		reason = disconnectReason(permanent)
	}
	_, loggedOut := event.(*events.LoggedOut)
	s.mu.Lock()
	if !terminalPhase(s.phase) || loggedOut {
		s.phase = reason
	}
	s.online.clear()
	s.groupChoice = nil
	s.mu.Unlock()
	// Interrupt in-flight requests and any reconnect already queued on a
	// preceding network loss. Let whatsmeow finish its own logout cleanup.
	if reason != "expired" && s.cancel != nil {
		s.cancel()
	}
	s.resetCalls()
	s.signal()
}

func (s *session) status() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.phase == "waiting" && !s.deadline.IsZero() && time.Now().After(s.deadline) {
		s.phase = "expired"
	}
	return s.phase
}

func (s *session) event(raw any) {
	if s.stopping.Load() {
		return
	}
	// Historical deletions must never delete later live messages, but they
	// can still disqualify an unfilled placeholder in a delayed sync.
	switch e := raw.(type) {
	case *events.DeleteForMe:
		s.mu.Lock()
		s.book.deleteFromDevice(e)
		s.mu.Unlock()
		if e.FromFullSync {
			s.excludePlaceholder(e.ChatJID, e.MessageID, 0)
		}
		return
	case *events.DeleteChat:
		s.excludePlaceholder(e.JID, "", e.Timestamp.Unix())
	case *events.ClearChat:
		s.excludePlaceholder(e.JID, "", e.Timestamp.Unix())
	case *events.UndecryptableMessage:
		if e.IsUnavailable || e.UnavailableType != events.UnavailableTypeUnknown || e.DecryptFailMode != events.DecryptFailShow {
			s.excludePlaceholder(e.Info.Chat, e.Info.ID, 0)
		}
	}
	if recoveryReplay(raw) {
		return
	}
	switch event := raw.(type) {
	case *events.UnknownCallEvent:
		s.observeVoiceRoom(event.Node, time.Now())
	case *events.CallOffer, *events.CallOfferNotice, *events.CallAccept, *events.CallReject, *events.CallTerminate:
		if end, ok := raw.(*events.CallTerminate); ok {
			s.endVoiceRoom(end.BasicCallMeta)
		}
		s.callEvent(event, time.Now())
	case *events.QR:
		s.signal()
	case *events.PairSuccess:
		s.confirmPairing(event.ID)
	case *events.Connected:
		device := s.client.Store.GetJID()
		own := device.ToNonAD()
		if own.IsEmpty() {
			return
		}
		if s.vault != nil && !s.saved() {
			s.confirmPairing(device)
		}
		hash := sha256.Sum256([]byte("egc/whatsapp/" + own.String()))
		s.mu.Lock()
		account := hex.EncodeToString(hash[:16])
		if terminalPhase(s.phase) {
			// A delayed Connected event must not restart a terminated session.
			s.mu.Unlock()
			return
		}
		if s.account == "" || s.account == account {
			s.account = account
			s.phase = "ready"
			if s.recovery == "pending" && s.recoveryDone == nil {
				s.startRecovery()
			}
		} else {
			s.phase = "expired"
		}
		s.mu.Unlock()
	case *events.PairError, *events.PairPasskeyError, *events.PairPasskeyRequest, events.PermanentDisconnect:
		s.endSession(event)
	case *events.Disconnected:
		s.mu.Lock()
		s.probed = nil
		s.groupChoice = nil
		s.online.clear()
		s.book.typing = typingState{}
		for _, t := range s.book.chats {
			if t.joinRoom != nil {
				t.joinRoom.revoke(false)
			}
		}
		if s.phase == "ready" || s.phase == "waiting" {
			s.phase = "offline"
		}
		s.mu.Unlock()
		s.resetCalls()
	case *events.HistorySync:
		s.syncHistory(event.Data)
	case *events.Message:
		s.incoming(event)
	case *events.MediaRetry:
		s.receiveMediaRetry(event)
	case *events.ChatPresence:
		s.chatPresence(event, time.Now())
	case *events.Presence:
		s.observePresence(event, time.Now())
	case *events.AppState:
		if j := recoveryLock(event); !j.IsEmpty() {
			s.mu.Lock()
			s.book.block(j)
			s.mu.Unlock()
		}
	case *events.Pin:
		s.mu.Lock()
		if state := s.book.pinFor(event.JID); state != nil && event.Action != nil && event.Action.Pinned != nil {
			state.pin(event.Action.GetPinned(), event.Timestamp)
		}
		s.mu.Unlock()
	case *events.Archive:
		s.mu.Lock()
		if state := s.book.pinFor(event.JID); state != nil && event.Action != nil && event.Action.Archived != nil {
			state.setArchived(event.Action.GetArchived(), event.Timestamp)
		}
		s.mu.Unlock()
	case *events.Receipt:
		s.receipt(event)
	case *events.Contact, *events.PushName, *events.BusinessName, *events.AppStateSyncComplete, *events.GroupInfo, *events.JoinedGroup:
		s.profileEvent(event)
	case *events.Mute:
		s.mu.Lock()
		if thread := s.book.lookup(event.JID); thread != nil {
			thread.muteUntil = muteTime(event.Action.GetMuted(), event.Action.GetMuteEndTimestamp())
			thread.muteChanged = true
		}
		s.mu.Unlock()
	case *events.MarkChatAsRead:
		s.mu.Lock()
		s.book.markFromDevice(event)
		s.mu.Unlock()
	case *events.DeleteChat:
		s.mu.Lock()
		s.book.forgetReads(event.JID)
		s.book.forget(s.book.lookup(event.JID))
		s.mu.Unlock()
	case *events.ClearChat:
		s.mu.Lock()
		s.book.forgetReads(event.JID)
		s.book.forget(s.book.lookup(event.JID))
		s.mu.Unlock()
	}
}

func (s *session) signal() {
	select {
	case s.firstQR <- struct{}{}:
	default:
	}
}

func (s *session) close() bool {
	return s.finish(false) == ""
}

func (s *session) finish(logout bool) string {
	s.stopping.Store(true)
	s.closePresence()
	s.calls.delivery.Release()
	defer s.calls.delivery.Wait()
	s.resetCalls()
	s.client.RemoveEventHandlers()
	if s.stopRecovery != nil {
		s.stopRecovery()
		<-s.recoveryDone
	}
	if s.stopSaves != nil {
		s.stopSaves()
		<-s.savesDone
	}
	reason := ""
	// The user has explicitly requested local deletion. Network failure
	// during Logout must never leave a resumable session on this device.
	if logout && s.vault != nil && s.remembered && s.vault.forget() != nil {
		reason = "storage"
	}
	if (logout || !s.remembered) && !s.client.Store.GetJID().IsEmpty() {
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		if s.client.Logout(ctx) != nil && reason == "" {
			reason = "offline"
		}
		cancel()
	}
	s.cancel()
	s.client.Disconnect()
	if s.vault != nil {
		defer s.vault.close()
		if !logout && s.remembered && s.checkpoint() != nil {
			reason = "storage"
		}
	}
	s.db.Close()
	return reason
}
