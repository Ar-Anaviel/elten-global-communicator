package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"io"
	"time"

	"egc.local/sessionvault"
)

const maxSessionSize = 64 << 20

var (
	vaultProtection = sessionvault.WhatsApp(maxSessionSize)
	errStorage      = sessionvault.ErrStorage
)

type vault struct {
	profile string
	path    string
	lock    vaultLock
	changes int64
	written bool
}

func (v *vault) read() ([]byte, error) {
	f, err := v.openSealed()
	if err != nil {
		return nil, errStorage
	}
	defer f.Close()
	sealed, err := io.ReadAll(io.LimitReader(f, maxSessionSize+1))
	if err != nil {
		return nil, errStorage
	}
	payload, err := v.crypt(sealed, false)
	if err != nil || len(payload) <= sha256.Size {
		clear(payload)
		return nil, errStorage
	}
	data := payload[sha256.Size:]
	hash := sha256.Sum256(data)
	if !bytes.Equal(hash[:], payload[:sha256.Size]) || !bytes.HasPrefix(data, []byte("SQLite format 3\x00")) {
		clear(payload)
		return nil, errStorage
	}
	return data, nil
}

func (v *vault) save(db *sql.DB, replace bool) error {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	var changes int64
	if err := db.QueryRowContext(ctx, "SELECT total_changes()").Scan(&changes); err != nil {
		return errStorage
	}
	if replace && v.written && v.changes == changes {
		if saved, err := v.exists(); err != nil || !saved {
			return errStorage
		}
		return nil
	}
	data, err := deviceImage(ctx, db)
	if err != nil {
		return errStorage
	}
	defer clear(data)
	hash := sha256.Sum256(data)
	payload := append(hash[:], data...)
	defer clear(payload)
	sealed, err := v.crypt(payload, true)
	if err != nil || v.commit(sealed, replace) != nil {
		return errStorage
	}
	v.changes = changes
	v.written = true
	return nil
}

// Consume the image. modernc SQLite copies it before Deserialize returns.
func memoryStore(ctx context.Context, data []byte) (*sql.DB, error) {
	defer clear(data)
	db, err := sql.Open("sqlite", "file::memory:?_pragma=foreign_keys(1)&_pragma=temp_store(2)&_pragma=secure_delete(1)&_pragma=trusted_schema(0)")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if data == nil {
		return db, nil
	}
	conn, err := db.Conn(ctx)
	if err == nil {
		err = conn.Raw(func(driver any) error {
			d, ok := driver.(interface{ Deserialize([]byte) error })
			if !ok {
				return errStorage
			}
			return d.Deserialize(data)
		})
		conn.Close()
	}
	if err != nil {
		db.Close()
		return nil, errStorage
	}
	return db, nil
}

func serialize(ctx context.Context, db *sql.DB) ([]byte, error) {
	conn, err := db.Conn(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	var size int64
	if err := conn.QueryRowContext(ctx, "SELECT page_count*page_size FROM pragma_page_count, pragma_page_size").Scan(&size); err != nil || size <= 0 || size > maxSessionSize {
		return nil, errStorage
	}
	var data []byte
	err = conn.Raw(func(driver any) error {
		d, ok := driver.(interface{ Serialize() ([]byte, error) })
		if !ok {
			return errStorage
		}
		var e error
		data, e = d.Serialize()
		return e
	})
	return data, err
}

func deviceImage(ctx context.Context, source *sql.DB) ([]byte, error) {
	raw, err := serialize(ctx, source)
	if err != nil {
		return nil, err
	}
	db, err := memoryStore(ctx, raw)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	var allowed bool
	if err := db.QueryRowContext(ctx, `
        SELECT (SELECT count(*) FROM whatsmeow_device) = 1 AND NOT EXISTS (
            SELECT 1 FROM sqlite_schema WHERE type IN ('table','view','trigger') AND name NOT IN (
                'whatsmeow_version','whatsmeow_device','whatsmeow_identity_keys','whatsmeow_pre_keys',
                'whatsmeow_sessions','whatsmeow_sender_keys','whatsmeow_app_state_sync_keys',
                'whatsmeow_app_state_version','whatsmeow_app_state_mutation_macs','whatsmeow_privacy_tokens',
                'whatsmeow_nct_salt','whatsmeow_lid_map','whatsmeow_contacts','whatsmeow_chat_settings',
                'whatsmeow_message_secrets','whatsmeow_event_buffer','whatsmeow_retry_buffer'
            )
        )`).Scan(&allowed); err != nil || !allowed {
		return nil, errStorage
	}
	if _, err := db.ExecContext(ctx, `
        PRAGMA temp_store=MEMORY;
        PRAGMA secure_delete=ON;
        DELETE FROM whatsmeow_contacts;
        DELETE FROM whatsmeow_chat_settings;
        DELETE FROM whatsmeow_message_secrets;
        DELETE FROM whatsmeow_event_buffer;
        DELETE FROM whatsmeow_retry_buffer;
        VACUUM;
    `); err != nil {
		return nil, err
	}
	return serialize(ctx, db)
}
