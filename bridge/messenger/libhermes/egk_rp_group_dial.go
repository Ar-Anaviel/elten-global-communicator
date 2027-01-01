// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"maps"
	"slices"
	"strings"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/types"
)

// The inbox advertises a local selection only. No lookup, invitation or media
// is sent to Messenger until the user explicitly chooses to call the group.
func (c *Core) outgoingGroup(owner string, t *threadRow) *rpGroup {
	if t == nil || t.Type != table.ENCRYPTED_OVER_WA_GROUP || t.Folder != folderInbox ||
		!callNumericID(t.FBKey) || t.FBKey == owner || c.store.Get(kvThreadMap+t.FBKey) != t.ID ||
		(t.FBKey != t.ID && c.store.GetThread(t.FBKey) != nil) || c.callThreadPath(t.ID) != "/messages/e2ee/t/"+t.FBKey+"/" {
		return nil
	}
	members := c.groupMembers(owner, t.ID)
	if len(members) < 2 || len(members) >= rpMaxAudio {
		return nil
	}
	if _, conflict := members[t.FBKey]; conflict {
		return nil
	}
	c.calls.Lock()
	defer c.calls.Unlock()
	now := time.Now()
	for _, pending := range c.calls.seen {
		if pending.group && pending.event.Chat == t.ID && pending.event.State == "incoming" && now.Sub(pending.start) < time.Minute {
			return nil
		}
	}
	group := newRPGroup(t.ID, members)
	group.thread = t.FBKey
	group.called = make(map[string]int64, len(members))
	return group
}

func (g *rpGroup) dialID(owner string) string {
	if g == nil || g.thread == "" {
		return ""
	}
	fields := []string{"egk/messenger/voice-group", owner, g.chat, g.thread}
	fields = append(fields, slices.Sorted(maps.Keys(g.members))...)
	sum := sha256.Sum256([]byte(strings.Join(fields, "/")))
	return hex.EncodeToString(sum[:])
}

// GetGroupInfo uses the same encrypted Messenger session and group address
// as SendFBMessage. A missing, partial or mismatched response never sends a
// ring, even if the cached membership would have permitted it.
func (g *rpGroup) verify(ctx context.Context, owner string, get func(context.Context, types.JID) (*types.GroupInfo, error)) error {
	if ctx.Err() != nil || get == nil || g.thread == "" || len(g.members) < 2 || len(g.members) >= rpMaxAudio {
		return ErrGroupUnavailable
	}
	jid := types.NewJID(g.chat, types.GroupServer)
	info, err := get(ctx, jid)
	if err != nil || ctx.Err() != nil || info == nil || info.JID != jid || info.Suspended || info.IsParent ||
		info.IsAnnounce || info.IsDefaultSubGroup || !info.LinkedParentJID.IsEmpty() || info.IsIncognito ||
		info.ParticipantCount != 0 && info.ParticipantCount != len(info.Participants) {
		return ErrGroupUnavailable
	}
	if len(info.Participants) != len(g.members)+1 {
		return ErrGroupChanged
	}
	seen := make(map[string]bool, len(info.Participants))
	for _, participant := range info.Participants {
		user := participant.JID.User
		if participant.Error != 0 || participant.AddRequest != nil || !callNumericID(user) || seen[user] ||
			participant.JID != types.NewJID(user, types.MessengerServer) {
			return ErrGroupUnavailable
		}
		if _, member := g.members[user]; user != owner && !member {
			return ErrGroupChanged
		}
		seen[user] = true
	}
	if !seen[owner] {
		return ErrGroupChanged
	}
	return nil
}

// Each recipient answers independently. A decline by one must not end the
// call for others. Wait for the initial roster to settle before starting
// the initial sender session, including when a peer's keys arrive first.
func (g *rpGroup) dialState() (string, bool) {
	var pending, ringing, connecting, joined, missed, declined bool
	for user := range g.members {
		switch g.called[user] {
		case 0, 6, 13, 14:
			pending = true
		case 7:
			ringing = true
		case 8:
			connecting = true
		case 9:
			joined = true
		case 2:
			missed = true
		case 3, 11:
			declined = true
		}
	}
	switch {
	case joined || connecting:
		return "connecting", joined && !connecting && !ringing && !pending
	case ringing:
		return "ringing", false
	case pending:
		return "dialling", false
	case missed:
		return "missed", false
	case declined:
		return "declined", false
	default:
		return "failed", false
	}
}

func (m *rpMedia) groupRoster(ctx context.Context, s *rpSignal) error {
	g := m.group
	if err := g.roster(m.keys.owner, s); err != nil {
		return err
	}
	if g.called != nil {
		state, _ := g.dialState()
		switch state {
		case "declined", "failed", "missed":
			m.finish(state, nil)
			return nil
		default:
			m.mu.Lock()
			if m.ended.IsZero() && m.connected.IsZero() {
				m.state = state
			}
			m.mu.Unlock()
		}
	}
	return m.enableGroupAudio(ctx)
}
