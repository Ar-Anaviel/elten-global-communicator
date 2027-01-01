// EGK adaptation of LibHermes encrypted albums (gklka/Hermes 7c5e419), GNU AGPL v3.
package libhermes

import (
	"context"
	"errors"
	"strconv"
	"time"

	"egc.local/sessionvault/transfer"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	"google.golang.org/protobuf/proto"
)

var ErrAlbumStorage = errors.New("Messenger album snapshot unavailable")
var ErrAlbumUncertain = errors.New("Messenger album delivery uncertain")

// The count describes acknowledged items only. Even zero does not authorize
// a retry after publication has started.
func (c *Core) UploadAlbum(ctx context.Context, owner, id, caption string, items transfer.Album, trace *UploadTrace) (string, int, error) {
	if !c.embedded || owner == "" || owner != c.Owner() || !c.Visible(id) {
		return "", 0, ErrAccount
	}
	t, err := c.thread(id)
	if err != nil || !c.mediaDestination(ctx, t, owner) {
		return "", 0, ErrAccount
	}
	start := time.Now()
	files, snapshots, err := prepareAlbum(ctx, items, trace)
	if trace != nil {
		trace.PrepareMS = sinceMS(start)
	}
	if err != nil {
		return "", 0, err
	}
	defer transfer.CloseAlbum(snapshots)
	if err := files[0].setCaption(caption, t.Type.IsWhatsApp()); err != nil {
		return "", 0, err
	}
	if !c.mediaDestination(ctx, t, owner) {
		return "", 0, ErrAccount
	}
	var mid string
	var confirmed int
	if t.Type.IsWhatsApp() {
		mid, confirmed, err = c.sendE2EEAlbum(ctx, t, newOutgoing(), files, owner)
	} else {
		mid, err = c.sendConfirmedFBMedia(ctx, t, owner, files, trace)
		if err == nil {
			confirmed = len(files)
		}
	}
	if errors.Is(err, errNotConnected) {
		err = ErrAccount
	}
	return mid, confirmed, err
}

func prepareAlbum(ctx context.Context, items transfer.Album, trace *UploadTrace) ([]*mediaFile, []transfer.AlbumFile, error) {
	for _, item := range items {
		if !validUploadName(item.Name) {
			return nil, nil, ErrMediaInput
		}
	}
	snapshots, err := transfer.OpenAlbum(ctx, items)
	if errors.Is(err, transfer.ErrInvalidMedia) {
		return nil, nil, ErrMediaInput
	}
	if err != nil {
		if ctx.Err() != nil {
			return nil, nil, ctx.Err()
		}
		return nil, nil, ErrAlbumStorage
	}
	files := make([]*mediaFile, 0, len(items))
	for i, source := range snapshots {
		f, err := prepareUpload(ctx, items[i].Name, "", nil, "", source.File)
		if err == nil {
			f, err = nativeMediaFile(f, source.MIME, source.Details)
		}
		if err != nil {
			transfer.CloseAlbum(snapshots)
			return nil, nil, err
		}
		f.trace, f.unchanged = trace, source.Unchanged
		files = append(files, f)
	}
	return files, snapshots, nil
}

type encryptedAlbum struct {
	client  encryptedMedia
	ready   func() bool
	publish func(outgoing, *waConsumerApplication.ConsumerApplication_Content, *waMsgApplication.MessageApplication_Metadata) (whatsmeow.SendResponse, error)
	store   func(outgoing, *messageRow, whatsmeow.SendResponse)
}

// Measure only the actual uploads, excluding repeated permission checks.
func uploadMediaParts(files []*mediaFile, ready func() bool, upload func(int, *mediaFile) error) error {
	var elapsed time.Duration
	for i, f := range files {
		if !ready() {
			return ErrAccount
		}
		if f.unchanged != nil && !f.unchanged() {
			return ErrAlbumStorage
		}
		start := time.Now()
		err := upload(i, f)
		elapsed += time.Since(start)
		if f.trace != nil {
			f.trace.UploadMS = new(elapsed.Milliseconds())
		}
		if err != nil {
			return err
		}
		if f.unchanged != nil && !f.unchanged() {
			return ErrAlbumStorage
		}
	}
	if !ready() {
		return ErrAccount
	}
	return nil
}

func (c *Core) sendE2EEAlbum(ctx context.Context, t *threadRow, out outgoing, files []*mediaFile, owner string) (string, int, error) {
	e2ee, err := c.requireE2EE()
	if err != nil {
		return "", 0, c.failPending(t.ID, out.pendingID, err)
	}
	album := encryptedAlbum{
		client: e2ee,
		ready: func() bool {
			return !c.embedded || e2ee == c.e2eeClient() && e2ee.IsConnected() && e2ee.IsLoggedIn() && c.mediaDestination(ctx, t, owner)
		},
		publish: func(part outgoing, content *waConsumerApplication.ConsumerApplication_Content, meta *waMsgApplication.MessageApplication_Metadata) (whatsmeow.SendResponse, error) {
			return e2ee.SendFBMessage(ctx, t.chatJID(), consumerMessage(content), meta, whatsmeow.SendRequestExtra{ID: part.otidStr})
		},
		store: func(part outgoing, row *messageRow, resp whatsmeow.SendResponse) {
			// A cancelled transfer can still receive an acknowledgement.
			if !c.embedded || e2ee == c.e2eeClient() && c.mediaDestination(context.WithoutCancel(ctx), t, owner) {
				c.storeSentE2EE(t, part, row, resp)
			}
		},
	}
	mid, count, err := c.transmitAlbum(ctx, out, files, album)
	if err != nil && count == 0 {
		return "", 0, c.failPending(t.ID, out.pendingID, err)
	}
	return mid, count, err
}

// The encrypted protocol has no atomic group submission. Upload and check
// every part before sending the first. Keep each acknowledged original ID
// for EGK's existing album projection, revocations and read receipts.
func (c *Core) transmitAlbum(ctx context.Context, out outgoing, files []*mediaFile, album encryptedAlbum) (string, int, error) {
	type prepared struct {
		content *waConsumerApplication.ConsumerApplication_Content
		stored  storedAttachment
	}
	parts := make([]prepared, 0, len(files))
	err := uploadMediaParts(files, album.ready, func(i int, f *mediaFile) error {
		content, stored, err := c.uploadE2EEMedia(ctx, album.client, f, strconv.Itoa(i))
		if err != nil {
			return err
		}
		if c.embedded && !validEncryptedMedia(stored.WA) {
			return ErrMedia
		}
		parts = append(parts, prepared{content, stored})
		return nil
	})
	if err != nil {
		return "", 0, err
	}
	var newest whatsmeow.SendResponse
	var first whatsmeow.SendResponse
	row := &messageRow{}
	if !c.embedded {
		// Standalone Hermes uses a single aggregate echo, even on partial success.
		defer func() {
			if len(row.Attachments) > 0 {
				album.store(out, row, first)
			}
		}()
	}
	var elapsed time.Duration
	used := make(map[string]bool, len(parts))
	for i, part := range parts {
		meta := &waMsgApplication.MessageApplication_Metadata{
			GroupID:    proto.String(out.otidStr),
			GroupSize:  proto.Uint32(uint32(len(parts))),
			GroupIndex: proto.Uint32(uint32(i)),
		}
		current := out
		if i > 0 {
			for used[current.otidStr] {
				current = newOutgoing()
			}
		}
		used[current.otidStr] = true
		if ctx.Err() != nil || !album.ready() {
			if i > 0 {
				return "", i, ErrAlbumUncertain
			}
			return "", 0, ErrAccount
		}
		start := time.Now()
		resp, err := album.publish(current, part.content, meta)
		elapsed += time.Since(start)
		if trace := files[i].trace; trace != nil {
			trace.SendMS = new(elapsed.Milliseconds())
		}
		if c.embedded && i == 0 && (errors.Is(err, whatsmeow.ErrNotLoggedIn) || errors.Is(err, whatsmeow.ErrClientIsNil) ||
			errors.Is(err, whatsmeow.ErrRecipientADJID) || errors.Is(err, whatsmeow.ErrUnknownServer)) {
			return "", 0, ErrAccount
		}
		if c.embedded && (err != nil || resp.ID != current.otidStr || resp.Timestamp.Unix() <= 0) {
			return "", i, ErrAlbumUncertain
		}
		if err != nil {
			return "", i, err
		}
		if i == 0 {
			first = resp
		}
		if resp.Timestamp.After(newest.Timestamp) || resp.Timestamp.Equal(newest.Timestamp) && resp.ID > newest.ID {
			newest = resp
		}
		if c.embedded {
			part.stored.Album = &albumPart{ID: out.otidStr, Size: uint32(len(parts)), Index: uint32(i)}
			album.store(current, &messageRow{Text: files[i].caption, Attachments: []storedAttachment{part.stored}}, resp)
		} else {
			row.Attachments = append(row.Attachments, part.stored)
		}
	}
	return newest.ID, len(parts), nil
}
