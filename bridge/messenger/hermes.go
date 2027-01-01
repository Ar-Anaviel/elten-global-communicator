package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/binary"
	"errors"
	"time"

	"egc.local/messenger/libhermes"
	"go.mau.fi/mautrix-meta/pkg/messagix"
)

var (
	errVault        = errors.New("messenger storage failure")
	errInboxBusy    = errors.New("messenger profile busy")
	errInboxExpired = errors.New("messenger session expired")
	errInboxOffline = errors.New("messenger not connected")
)

const maxImage = 64 << 20

type personalInbox struct {
	engine     *libhermes.Core
	voice      libhermes.VoiceSession
	recipients recipientList
	profile    string
	client     *messagix.Client
	db, keys   *sql.DB
	unlock     func()
	checkpoint time.Time
}

func (p *personalInbox) SetCallHandler(send func(libhermes.CallEvent)) {
	p.engine.SetCallHandler(send)
	if send != nil {
		p.voice.Listen(p.engine)
	}
}

func openInbox(ctx context.Context, client *messagix.Client, profile string) (inbox, error) {
	if client == nil {
		return nil, errInboxExpired
	}
	return loadInbox(ctx, client, profile, false)
}

func resumeInbox(ctx context.Context, profile string) (inbox, error) {
	return loadInbox(ctx, nil, profile, true)
}

func loadInbox(ctx context.Context, client *messagix.Client, profile string, resume bool) (inbox, error) {
	unlock, err := lockVault(profile)
	if errors.Is(err, errVaultBusy) {
		return nil, errInboxBusy
	}
	if err != nil {
		return nil, errVault
	}
	p := &personalInbox{profile: profile, unlock: unlock, client: client}
	success := false
	defer func() {
		if !success {
			p.dispose()
		}
	}()
	var data []byte
	if resume {
		data, err = vaultLoad(profile)
		if err != nil || len(data) == 0 {
			clear(data)
			return nil, errVault
		}
	} else {
		saved, problem := savedInbox(profile)
		if problem != nil {
			return nil, errVault
		}
		if saved {
			return nil, errInboxBusy
		}
	}
	if err = p.openLocalData(ctx, data); err != nil {
		return nil, err
	}
	p.engine, err = libhermes.Embedded(ctx, p.db, p.keys)
	if err != nil {
		return nil, errVault
	}
	if resume && !p.engine.HasDevice() {
		return nil, errVault
	}
	err = p.engine.SignIn(ctx, p.client)
	if err != nil {
		if reason := metaLoginError(err); reason != nil {
			return nil, reason
		}
		if errors.Is(err, libhermes.ErrAccount) {
			return nil, errInboxExpired
		}
		if errors.Is(err, libhermes.ErrLocal) {
			return nil, errVault
		}
		if !resume && p.engine.HasDevice() {
			if p.save() != nil {
				return nil, errVault
			}
		}
		if errors.Is(err, libhermes.ErrPending) {
			return nil, errEncryption
		}
		return nil, errInboxOffline
	}
	if p.save() != nil {
		return nil, errVault
	}
	success = true
	return p, nil
}

var errWebConfirmation = errors.New("messenger confirmation required")
var errEncryption = errors.New("encrypted connection pending")

// Consume the decrypted snapshot before starting the engine or signing in.
// The auth decoder and SQLite's Deserialize both copy their input.
func (p *personalInbox) openLocalData(ctx context.Context, data []byte) error {
	defer clear(data)
	var app, keys []byte
	if data != nil {
		parts, err := decodeSession(data)
		if err != nil {
			return errVault
		}
		p.client, err = unmarshalAuth(parts[0])
		if err != nil || p.client == nil {
			return errInboxExpired
		}
		app, keys = parts[1], parts[2]
	}
	var err error
	if p.db, err = memorySQL(ctx, app); err != nil {
		return errVault
	}
	if p.keys, err = memorySQL(ctx, keys); err != nil {
		return errVault
	}
	return nil
}

func memorySQL(ctx context.Context, image []byte) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file::memory:?_pragma=foreign_keys(1)&_pragma=temp_store(2)&_pragma=secure_delete(1)&_pragma=trusted_schema(0)&_pragma=max_page_count(12288)")
	if err != nil {
		return nil, errVault
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if image != nil {
		conn, problem := db.Conn(ctx)
		if problem != nil {
			db.Close()
			return nil, errVault
		}
		problem = conn.Raw(func(driver any) error {
			raw, ok := driver.(interface{ Deserialize([]byte) error })
			if !ok {
				return errVault
			}
			return raw.Deserialize(image)
		})
		conn.Close()
		if problem != nil {
			db.Close()
			return nil, errVault
		}
	}
	return db, nil
}

func imageSQL(ctx context.Context, db *sql.DB) (out []byte, err error) {
	conn, err := db.Conn(ctx)
	if err != nil {
		return nil, errVault
	}
	defer conn.Close()
	err = conn.Raw(func(driver any) error {
		raw, ok := driver.(interface{ Serialize() ([]byte, error) })
		if !ok {
			return errVault
		}
		var e error
		out, e = raw.Serialize()
		return e
	})
	return out, err
}

func decodeSession(data []byte) ([3][]byte, error) {
	var parts [3][]byte
	if len(data) > maxImage || len(data) < 4 || !bytes.Equal(data[:4], []byte("EGM1")) {
		return parts, errVault
	}
	data = data[4:]
	for i := range parts {
		if len(data) < 4 {
			return parts, errVault
		}
		n := int(binary.LittleEndian.Uint32(data))
		data = data[4:]
		if n <= 0 || n > len(data) {
			return parts, errVault
		}
		parts[i], data = data[:n], data[n:]
	}
	if len(data) != 0 {
		return parts, errVault
	}
	return parts, nil
}

func (p *personalInbox) save() error {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	auth, err := marshalAuth(p.client)
	if err != nil || len(auth) == 0 {
		return errVault
	}
	defer clear(auth)
	keys, err := imageSQL(ctx, p.keys)
	if err != nil {
		return errVault
	}
	defer clear(keys)
	cache, err := imageSQL(ctx, p.db)
	if err != nil {
		return errVault
	}
	defer clear(cache)
	size := 16 + len(auth) + len(keys) + len(cache)
	if len(keys) == 0 || len(cache) == 0 || size > maxImage {
		return errVault
	}
	data := make([]byte, 0, size)
	data = append(data, "EGM1"...)
	for _, block := range [][]byte{auth, cache, keys} {
		data = binary.LittleEndian.AppendUint32(data, uint32(len(block)))
		data = append(data, block...)
	}
	defer clear(data)
	if vaultSave(p.profile, data) != nil {
		return errVault
	}
	p.checkpoint = time.Now()
	return nil
}

func (p *personalInbox) dispose() {
	p.recipients = recipientList{}
	if p.engine != nil {
		p.engine.Stop()
	}
	if p.db != nil {
		p.db.Close()
	}
	if p.keys != nil {
		p.keys.Close()
	}
	if p.unlock != nil {
		p.unlock()
		p.unlock = nil
	}
}

func (p *personalInbox) Close() error {
	p.voice.Close()
	if p.unlock == nil {
		return nil
	}
	defer p.dispose()
	if p.engine != nil && !p.engine.Ended() {
		return p.save()
	}
	return nil
}
