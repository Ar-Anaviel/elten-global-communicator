// EGK adaptation of LibHermes, 2026-12-17. GNU AGPL v3.
package libhermes

import (
	"database/sql"

	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type MessageReceipts struct {
	Readers     []Fields
	Delivered   []string
	DeliveredAt []int64
}

func (c *Core) recordReceipt(thread, id, user string, read bool, at int64) {
	self := c.selfID()
	if self == "" || id == "" || user == "" || user == "0" || user == self || thread == "" {
		return
	}
	if at < 0 || at > 32_503_680_000_000 {
		at = 0
	}
	column := "delivered_at"
	if read {
		column = "read_at"
	}
	_, _ = c.store.db.Exec(`INSERT INTO message_receipts(thread_id,message_id,user_id,`+column+`)
		SELECT ?1,?2,?3,?4 WHERE NOT EXISTS(SELECT 1 FROM messages WHERE id=?2
			AND (thread_id!=?1 OR sender_id!=?5 OR is_unsent OR is_system))
		ON CONFLICT(message_id,user_id) DO UPDATE SET `+column+`=excluded.`+column+`
		WHERE thread_id=excluded.thread_id AND (COALESCE(`+column+`,0)=0
			OR (excluded.`+column+`>0 AND excluded.`+column+`<`+column+`))`, thread, id, user, at, self)
}

func (c *Core) encryptedReceipt(evt *events.Receipt) {
	for _, id := range evt.MessageIDs {
		c.recordReceipt(evt.Chat.User, id, evt.Sender.User, evt.Type == waTypes.ReceiptTypeRead, evt.Timestamp.UnixMilli())
	}
}

func (s *Store) setDeliveredWatermark(thread, user string, ts int64) {
	if ts <= 0 || user == "0" {
		return
	}
	_, _ = s.db.Exec(`INSERT INTO participants(thread_id,user_id,delivered_watermark) VALUES(?,?,?)
		ON CONFLICT(thread_id,user_id) DO UPDATE SET delivered_watermark=excluded.delivered_watermark
		WHERE delivered_watermark<excluded.delivered_watermark`, thread, user, ts)
}

func (c *Core) recordReadAction(thread, user string, watermark, action int64) {
	if watermark <= 0 || action < watermark || user == c.selfID() {
		return
	}
	var mid string
	err := c.store.db.QueryRow(`SELECT MIN(id) FROM messages WHERE thread_id=? AND timestamp=?
		HAVING COUNT(*)=1 AND sender_id=? AND is_unsent=0 AND is_system=0`, thread, watermark, c.selfID()).Scan(&mid)
	if err == nil {
		c.recordReceipt(thread, mid, user, true, action)
	}
}

func (c *Core) receipts(thread, mid string, sent int64, status string) (string, MessageReceipts) {
	var result MessageReceipts
	switch status {
	case statusPending:
		return "PENDING", result
	case "failed":
		return "FAIL_PERMANENT", result
	}
	state := ""
	if status == statusSent {
		state = "SUCCESS"
	}
	rows, err := c.store.db.Query(`
		WITH recipients AS (
			SELECT user_id FROM participants WHERE thread_id=?1 AND ?2>0 AND (read_watermark>=?2 OR delivered_watermark>=?2)
			UNION SELECT user_id FROM message_receipts WHERE thread_id=?1 AND message_id=?3
		)
		SELECT COALESCE(c.name,''), COALESCE(p.nickname,''),
			COALESCE(r.delivered_at, CASE WHEN p.delivered_watermark>=?2 AND ?2>0 THEN 0 END),
			COALESCE(r.read_at, CASE WHEN p.read_watermark>=?2 AND ?2>0 THEN 0 END)
		FROM recipients u LEFT JOIN contacts c ON c.id=u.user_id
		LEFT JOIN participants p ON p.thread_id=?1 AND p.user_id=u.user_id
		LEFT JOIN message_receipts r ON r.thread_id=?1 AND r.message_id=?3 AND r.user_id=u.user_id
		WHERE u.user_id NOT IN ('','0',?4) ORDER BY u.user_id`, thread, sent, mid, c.selfID())
	if err != nil {
		return state, result
	}
	defer rows.Close()
	for rows.Next() {
		var contact, nickname string
		var delivered, read sql.NullInt64
		if err = rows.Scan(&contact, &nickname, &delivered, &read); err != nil {
			continue
		}
		name := firstNonEmpty(personLabel(contact), personLabel(nickname))
		if delivered.Valid {
			result.Delivered = append(result.Delivered, name)
			result.DeliveredAt = append(result.DeliveredAt, delivered.Int64/1000)
		}
		if read.Valid {
			reader := Fields{"name": name}
			if read.Int64 >= 1000 {
				reader["time"] = read.Int64 / 1000
			}
			result.Readers = append(result.Readers, reader)
		}
	}
	if len(result.Readers) > 0 {
		state = "READ"
	} else if len(result.Delivered) > 0 {
		state = "DELIVERED"
	}
	return state, result
}
