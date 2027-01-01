// EGK adaptation of LibHermes encrypted albums (gklka/Hermes 7c5e419), GNU AGPL v3.
package libhermes

import (
	"cmp"
	"encoding/json"
	"slices"
	"strings"

	"go.mau.fi/whatsmeow/types/events"
)

// Keep each original row, including its revocation state, read receipts and
// encrypted archive locator. Only the EGK view groups explicitly tagged media.
type albumPart struct {
	ID    string `json:"id"`
	Index uint32 `json:"index"`
	Size  uint32 `json:"size"`
}

const albumIDExpr = `CASE WHEN json_valid(attachments) THEN json_extract(attachments, '$[0].egkAlbum.id') END`

func (row *messageRow) setAlbumPart(evt *events.FBMessage) bool {
	meta := evt.FBApplication.GetMetadata()
	if row.IsSystem || row.IsUnsent || len(row.Attachments) != 1 || row.SenderID == "" ||
		meta.GetGroupID() == "" || meta.GetGroupSize() < 2 || meta.GetGroupIndex() >= meta.GetGroupSize() {
		return false
	}
	a := &row.Attachments[0]
	if a.Album != nil || (a.Kind != kindImage && a.Kind != kindVideo && a.Kind != kindGIF) {
		return false
	}
	a.Album = &albumPart{meta.GetGroupID(), meta.GetGroupIndex(), meta.GetGroupSize()}
	return true
}

// A replay of an old entry may supply missing metadata. Never replace a live
// edit, download descriptor or revocation with an older backup.
func (s *Store) restoreAlbumPart(row *messageRow, evt *events.FBMessage) {
	if row.ThreadID != evt.Info.Chat.User || row.SenderID != evt.Info.Sender.User || !row.setAlbumPart(evt) {
		return
	}
	data, _ := json.Marshal(row.Attachments[0].Album)
	_, _ = s.db.Exec(`UPDATE messages SET attachments=json_set(attachments,'$[0].egkAlbum',json(?))
		WHERE id=? AND thread_id=? AND sender_id=? AND is_unsent=0 AND json_array_length(attachments)=1
		AND json_extract(attachments,'$[0].id')=? AND `+albumIDExpr+` IS NULL`,
		string(data), row.ID, row.ThreadID, row.SenderID, row.Attachments[0].ID)
}

func (m apiMessage) albumPart() *albumPart {
	if len(m.Attachments) > 0 {
		return m.Attachments[0].album
	}
	return nil
}

// Resolve across page boundaries. The newest actual message remains the ID
// used for chat previews, actions and read watermarks, irrespective of the
// order in which the pictures were received.
func (c *Core) albumMessage(m apiMessage) apiMessage {
	part := m.albumPart()
	if part == nil || m.IsUnsent || m.IsSystem {
		return m
	}
	rows := c.store.queryMessages(`SELECT `+messageColumns+` FROM messages
		WHERE thread_id=? AND sender_id=? AND is_unsent=0 AND is_system=0 AND `+albumIDExpr+`=?
		ORDER BY timestamp DESC, id DESC`, m.ThreadID, m.SenderID, part.ID)
	if len(rows) < 2 {
		return m
	}
	positions := make(map[uint32]bool)
	found := false
	for _, row := range rows {
		if len(row.Attachments) != 1 {
			return m
		}
		p := row.Attachments[0].Album
		if p == nil || p.Size != part.Size || p.Index >= part.Size || positions[p.Index] {
			return m
		}
		positions[p.Index] = true
		found = found || row.ID == m.ID
	}
	if !found {
		return m
	}
	members := c.store.APIMessages(rows, c.selfID())
	album := members[0]
	album.Attachments, album.Reactions = nil, nil
	slices.SortFunc(members, func(a, b apiMessage) int {
		return cmp.Compare(a.albumPart().Index, b.albumPart().Index)
	})
	var captions []string
	for _, member := range members {
		if member.Text != "" {
			captions = append(captions, member.Text)
		}
		if album.ReplyTo == nil {
			album.ReplyTo = member.ReplyTo
		}
		album.Attachments = append(album.Attachments, member.Attachments...)
		album.Reactions = append(album.Reactions, member.Reactions...)
	}
	album.Text = strings.Join(captions, "\n")
	return album
}
