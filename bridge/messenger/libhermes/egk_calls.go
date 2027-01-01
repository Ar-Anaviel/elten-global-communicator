// EGK adaptation of LibHermes, 2026-12-15. GNU AGPL v3.
package libhermes

import (
	"crypto/sha256"
	"encoding/hex"
	"strconv"
	"strings"
	"sync"
	"time"

	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// CallEvent deliberately excludes the transport's raw node, JIDs and server data.
type CallEvent struct {
	Event      string `json:"event"`
	ID         string `json:"id"`
	Chat       string `json:"chat"`
	Name       string `json:"name"`
	State      string `json:"state"`
	Video      bool   `json:"video"`
	Voice      bool   `json:"voice,omitempty"`
	Group      bool   `json:"group,omitempty"`
	Duration   int64  `json:"duration,omitempty"`
	Muted      bool   `json:"muted,omitempty"`
	Time       int64  `json:"time"`
	Rejectable bool   `json:"rejectable"`
	ThreadPath string `json:"thread_path,omitempty"`
}

type callRecord struct {
	start   time.Time
	event   CallEvent
	group   bool
	caller  string
	route   [sha256.Size]byte
	stop    chan struct{}
	claimed bool
}

// A chat can get a second call at exactly the time the first one ends.
// Only the matching parent notification can withdraw this invitation.
func (r callRecord) available(peer string, now time.Time) bool {
	return r.event.Voice && (!r.event.Video || !r.group) && r.event.State == "incoming" &&
		r.event.Chat == peer && now.Sub(r.start) < time.Minute && r.stop != nil && !r.claimed
}

func (r *callRecord) withdraw() {
	if r.stop != nil {
		close(r.stop)
		r.stop = nil
	}
	r.event.Voice, r.event.Rejectable = false, false
	r.route = [sha256.Size]byte{}
}

type callFeed struct {
	sync.Mutex
	send func(CallEvent)
	seen map[string]callRecord
}

// SetCallHandler is installed after the ready reply. Removing it also waits
// for any pending write before the session is disposed.
func (c *Core) SetCallHandler(send func(CallEvent)) {
	c.calls.Lock()
	defer c.calls.Unlock()
	for _, record := range c.calls.seen {
		record.withdraw()
	}
	c.calls.send = send
	c.calls.seen = nil
	if send != nil {
		c.calls.seen = make(map[string]callRecord)
	}
}

func callNumericID(id string) bool {
	n, err := strconv.ParseInt(id, 10, 64)
	return err == nil && n > 0 && id64(n) == id
}

// Only use a resolved encrypted web thread. The generic browser fallback
// can use a chat ID which is different from the encrypted thread's FB key.
func (c *Core) callThreadPath(chat string) string {
	const prefix = "/messages/e2ee/t/"
	path := c.browserThreadPath(chat)
	if !strings.HasPrefix(path, prefix) || !strings.HasSuffix(path, "/") {
		return ""
	}
	key := strings.TrimSuffix(strings.TrimPrefix(path, prefix), "/")
	if !callNumericID(key) {
		return ""
	}
	if alias := c.store.Get(kvWebMap + key); alias != "" && alias != chat {
		return ""
	}
	// A partial sync may have left two threads claiming the same web key.
	var conflict bool
	if err := c.store.db.QueryRow("SELECT EXISTS(SELECT 1 FROM threads WHERE fb_key=? AND id<>?)", key, chat).Scan(&conflict); err != nil || conflict {
		return ""
	}
	return path
}

// CallThread checks the current account and thread still match the user's
// selection. An incoming invitation may acquire its web mapping after it
// started ringing, but must never switch to a different destination.
func (c *Core) CallThread(owner, chat, invitation string) (string, bool) {
	if !callNumericID(owner) || !callNumericID(chat) || owner == chat || c.Ended() || c.Owner() != owner {
		return "", false
	}
	t := c.store.GetThread(chat)
	if t == nil || !t.Visible() || t.IsRequest() || !t.Type.IsWhatsApp() {
		return "", false
	}
	group := !t.Type.IsOneToOne()
	if !group {
		if direct, err := c.directDestination(owner, chat); err != nil || direct == nil || !direct.Type.IsWhatsApp() {
			return "", false
		}
	}
	path := c.callThreadPath(chat)
	if path == "" {
		return "", false
	}
	if invitation != "" {
		f := &c.calls
		f.Lock()
		defer f.Unlock()
		r, ok := f.seen[invitation]
		if !ok || r.claimed || r.event.Chat != chat || r.group != group || r.event.State != "incoming" ||
			time.Since(r.start) >= time.Minute || r.event.ThreadPath != "" && r.event.ThreadPath != path {
			return "", false
		}
		r.event.ThreadPath = path
		f.seen[invitation] = r
	}
	if c.Ended() || c.Owner() != owner {
		return "", false
	}
	return path, group
}

func (f *callFeed) trim(now time.Time, id string) {
	var oldest string
	for k, r := range f.seen {
		if now.Sub(r.start) <= 2*time.Minute || (r.claimed && r.stop != nil) {
			continue
		}
		// An answer can precede the final duration by hours. The route
		// must expire promptly even while retaining the correlation ID.
		if (r.event.State == "incoming" || r.event.State == "answered") && r.event.Duration == 0 &&
			now.Sub(r.start) <= 24*time.Hour {
			r.route = [sha256.Size]byte{}
			f.seen[k] = r
			if oldest == "" || r.start.Before(f.seen[oldest].start) {
				oldest = k
			}
		} else if now.Unix()-r.event.Time > 120 {
			delete(f.seen, k)
		}
	}
	if _, known := f.seen[id]; !known && oldest != "" && len(f.seen) >= 64 {
		delete(f.seen, oldest)
	}
}

func (c *Core) forwardCall(e *events.FBCallEvent, now time.Time) {
	if e == nil || e.Timestamp.After(now.Add(incomingCallClockSkew)) || e.Timestamp.Before(now.Add(-24*time.Hour)) {
		return
	}
	chat, actor := e.Chat.User, e.Actor.User
	if !callNumericID(chat) || !callNumericID(actor) || e.Actor.Server != waTypes.MessengerServer ||
		(e.Chat.Server != waTypes.MessengerServer && e.Chat.Server != waTypes.GroupServer) {
		return
	}
	self := c.Owner()
	if self == "" || chat == self || (e.Chat.Server == waTypes.MessengerServer && actor != chat && actor != self) {
		return
	}
	parent := e.ParentID
	switch e.EventType {
	case callStarted:
		if actor == self || parent != "" || (e.CallType != "voice" && e.CallType != "video") ||
			e.Timestamp.Before(now.Add(-incomingCallWindow)) {
			return
		}
		parent = e.ID
	case "declined", "answered":
		// A third party answering a group call has not answered for us.
		if actor != self {
			return
		}
	case callEnded, callMissed:
	default:
		return
	}
	if parent == "" || len(parent) > 256 {
		return
	}
	key := sha256.Sum256([]byte(self + "\x00" + e.Chat.ToNonAD().String() + "\x00" + parent))
	id := hex.EncodeToString(key[:])
	f := &c.calls
	f.Lock()
	defer f.Unlock()
	if f.send == nil || c.Ended() || c.Owner() != self {
		return
	}
	f.trim(now, id)
	r, known := f.seen[id]
	if !known && len(f.seen) >= 64 {
		return
	}
	// A missed event can arrive on its own after reconnecting. Without
	// a start, require an explicit remote caller and a known media kind.
	orphan := !known && e.EventType == callMissed && actor != self &&
		(e.CallType == "voice" || e.CallType == "video")
	if e.EventType == callStarted || orphan {
		if known {
			return
		}
		t := c.store.GetThread(chat)
		if t == nil || !t.Visible() || t.IsRequest() || !t.Type.IsWhatsApp() || t.chatJID().Server != e.Chat.Server {
			return
		}
		name := personLabel(t.Name)
		if name == "" {
			name = personLabel(c.store.ContactName(actor))
		}
		r = callRecord{start: e.Timestamp, group: !t.Type.IsOneToOne(), event: CallEvent{
			Event: "call", ID: id, Chat: chat, Name: name, State: "incoming",
			Muted: t.MuteUntil == -1 || t.MuteUntil > now.UnixMilli(),
			Video: e.CallType == "video", Time: e.Timestamp.Unix(), ThreadPath: c.callThreadPath(chat),
		}}
		r.caller, r.event.Group = actor, r.group
		if orphan {
			r.event.State = callMissed
		} else if (!r.event.Video || !r.group) && len(e.ServerInfoData) > 0 && len(e.ServerInfoData) <= 8192 {
			allowed := false
			if r.group {
				_, allowed = c.groupMembers(self, chat)[actor]
			} else {
				allowed = c.privateVoicePeer(self, chat) == nil
			}
			if allowed {
				r.route = sha256.Sum256([]byte(e.ServerInfoData))
				r.stop = make(chan struct{})
				// Keep the invitation type for history and matching. An answer
				// always offers only the microphone, even for private video rings.
				r.event.Voice = true
				r.event.Rejectable = !r.group
			}
		}
	} else {
		if !known {
			if !e.Timestamp.Before(now.Add(-incomingCallWindow)) {
				f.seen[id] = callRecord{start: e.Timestamp}
			}
			return
		}
		if e.Timestamp.Before(r.start) || e.Timestamp.Unix() < r.event.Time {
			return
		}
		// Once we have sent the join, an "answered" notification from our
		// account may refer to this device. It cannot prove a remote pickup.
		// A later end must still stop media, even with no duration attached.
		if e.EventType != "answered" || !r.claimed {
			r.withdraw()
			f.seen[id] = r
		}
		duration := int64(0)
		if e.EventType == callEnded && e.Duration > 0 && e.Duration <= 24*time.Hour {
			duration = int64(e.Duration / time.Second)
		}
		switch r.event.State {
		case "incoming":
			r.event.State = e.EventType
		case "answered", callEnded:
			if r.event.Duration != 0 {
				return
			}
			if r.event.State == callEnded && e.EventType == callMissed {
				r.event.State = callMissed
			} else if duration == 0 {
				return
			}
		default:
			return
		}
		r.event.Duration = duration
		r.event.Voice = false
		r.event.Rejectable = false
		r.route = [sha256.Size]byte{}
		r.event.Time = e.Timestamp.Unix()
	}
	f.seen[id] = r
	f.send(r.event)
}
