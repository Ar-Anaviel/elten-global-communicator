package main

import (
	"crypto/sha256"
	"encoding/hex"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// Keep only bounded, chat-specific fingerprints in the same encrypted,
// device-bound image as the history. They survive chat eviction, but no
// message contents, names, media keys or account-independent ID list do.
type deletionIndex struct {
	order  []string
	seen   map[string]bool
	linked map[types.JID]bool
}

func (d *deletionIndex) add(key string) {
	if d.seen[key] {
		return
	}
	if d.seen == nil {
		d.seen = make(map[string]bool)
	}
	if len(d.order) >= maxHistoryLocks {
		delete(d.seen, d.order[0])
		d.order = d.order[1:]
	}
	d.seen[key] = true
	d.order = append(d.order, key)
}

func deletionKey(chat types.JID, id string) string {
	sum := sha256.Sum256([]byte(chat.String() + "\x00" + id))
	return hex.EncodeToString(sum[:16])
}

func (a *archive) deleted(chat types.JID, id string) bool {
	if len(a.deletions.seen) == 0 || id == "" || chat.IsEmpty() {
		return false
	}
	chat = chat.ToNonAD()
	alt := a.aliases[chat]
	return a.deletions.seen[deletionKey(chat, id)] || !alt.IsEmpty() && a.deletions.seen[deletionKey(alt, id)]
}

// The phone-number and LID copies can arrive before their link. Once the
// link is verified, a previously hidden copy must not remain on screen.
func (a *archive) reconcileDeletions(j, alt types.JID) {
	if len(a.deletions.seen) == 0 {
		return
	}
	// A group may carry the sender's LID on the revoke and a phone JID on
	// the original. Check only newly linked senders in the next name pass.
	if a.deletions.linked == nil {
		a.deletions.linked = make(map[types.JID]bool)
	}
	a.deletions.linked[j], a.deletions.linked[alt] = true, true
	for _, chat := range []types.JID{j, alt} {
		if t := a.chats[chat.String()]; t != nil {
			for i := len(t.messages) - 1; i >= 0; i-- {
				if e := t.messages[i]; a.deleted(chat, e.ID) {
					a.deletions.add(deletionKey(chat, e.ID))
					t.discard(e)
				} else if !e.Deleted && a.revoked(chat, e) {
					t.replaceRevoked(e)
				}
			}
		}
	}
}

func (a *archive) markDeleted(chat types.JID, id string) {
	chat = chat.ToNonAD()
	if !validChat(chat) || !validID(id) {
		return
	}
	if chat.Server == types.GroupServer {
		a.excludeMissingID(chat, id, 0)
	}
	for _, j := range []types.JID{chat, a.aliases[chat]} {
		if !j.IsEmpty() {
			a.deletions.add(deletionKey(j, id))
			if t := a.chats[j.String()]; t != nil {
				t.discard(t.byID[id])
				if t.oldest != nil && t.oldest.ID == id {
					t.oldest = nil
				}
			}
		}
	}
}

func (a *archive) deleteFromDevice(event *events.DeleteForMe) {
	chat := event.ChatJID.ToNonAD()
	if t := a.lookup(chat); t != nil {
		if e := t.byID[event.MessageID]; e != nil {
			// A delayed full sync must not remove a later live row.
			if event.FromFullSync && (e.live || event.Action == nil || event.Timestamp.Unix() < e.Time) {
				return
			}
			if event.Action != nil {
				stamp := unixTime(event.Action.GetMessageTimestamp())
				sender := event.SenderJID.ToNonAD()
				if e.Mine != event.IsFromMe || stamp != 0 && stamp != e.Time ||
					!sender.IsEmpty() && e.author != sender && a.aliases[sender] != e.author {
					return
				}
			}
		}
	}
	if !event.FromFullSync || event.Action != nil {
		a.markDeleted(chat, event.MessageID)
	}
}
