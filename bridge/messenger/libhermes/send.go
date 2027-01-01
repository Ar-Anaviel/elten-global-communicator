package libhermes

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf16"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMediaTransport"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// MARK: - Sending messages

// A sent message shows up in its chat right away as a local echo (status pending, ID
// pendingID). The server's confirmation replaces it with the real message (flushWithPending
// tags that with the pendingID), or a "pendingResolved" event reports that it failed.

// outgoing identifies a message being sent: its offline threading ID, which the server's
// confirmation names, and its local echo's ID.
type outgoing struct {
	otid      int64
	otidStr   string
	pendingID string
	confirmed chan string
}

func newOutgoing() outgoing {
	otid := methods.GenerateEpochID()
	return outgoing{otid: otid, otidStr: id64(otid), pendingID: "pending:" + id64(otid)}
}

// emitEcho shows the message being sent in its chat.
func (c *Core) emitEcho(threadID string, out outgoing, text string, mentions []apiMention, replyTo *apiReply, attachments []apiAttachment) {
	if attachments == nil {
		attachments = []apiAttachment{}
	}
	c.emitEvent("message", apiMessage{
		ID:          out.pendingID,
		ThreadID:    threadID,
		SenderID:    c.selfID(),
		IsFromMe:    true,
		Text:        text,
		Timestamp:   time.Now().UnixMilli(),
		Attachments: attachments,
		ReplyTo:     replyTo,
		Reactions:   []apiReaction{},
		Status:      statusPending,
		PendingID:   out.pendingID,
		Mentions:    mentions,
	})
}

// replyPreview is the quote of the message replied to, as far as it's stored.
func (c *Core) replyPreview(replyTo string) *apiReply {
	if replyTo == "" {
		return nil
	}
	reply := &apiReply{MessageID: replyTo}
	if target := c.store.GetMessage(replyTo); target != nil {
		reply.Text = target.Text
		reply.SenderID = target.SenderID
	}
	return reply
}

// sendText sends a text message and attaches supported mention metadata.
func (c *Core) sendText(ctx context.Context, threadID, text, replyTo string, mentions []apiMention) (string, error) {
	t, err := c.thread(threadID)
	if err != nil {
		return "", err
	}
	if t.Type.IsWhatsApp() {
		return c.sendEncryptedText(ctx, t, text, replyTo, mentions)
	}

	out := newOutgoing()
	reply := c.replyPreview(replyTo)
	task := c.newSendTask(t, out, table.TEXT)
	task.Text = text
	mentions, task.MentionData = facebookSendMentions(text, mentions, t, task.ThreadId)
	c.emitEcho(threadID, out, text, mentions, reply, nil)
	if reply != nil {
		replySender, _ := strconv.ParseInt(reply.SenderID, 10, 64)
		task.ReplyMetaData = &socket.ReplyMetaData{ReplyMessageId: replyTo, ReplySourceType: 1, ReplyType: 0, ReplySender: replySender}
	}
	if !c.embedded {
		return "", c.sendFBTask(ctx, t.ID, out, task)
	}
	owner := c.Owner()
	if owner == "" || !t.Visible() || t.IsRequest() || task.ThreadId <= 0 {
		return "", ErrAccount
	}
	out.confirmed = make(chan string, 1)
	if err = c.sendFBTask(ctx, t.ID, out, task); err != nil {
		return "", err
	}
	return c.confirmText(ctx, t, owner, task.ThreadId, out, text, reply, mentions)
}

// Keep the verified destination and encryption mode fixed for a first message.
func (c *Core) sendEncryptedText(ctx context.Context, t *threadRow, text, replyTo string, mentions []apiMention) (string, error) {
	out := newOutgoing()
	reply := c.replyPreview(replyTo)
	message, mentions := encryptedMessageText(text, mentions, t.supportsEveryoneMention())
	c.emitEcho(t.ID, out, text, mentions, reply, nil)
	content := &waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{
			MessageText: message,
		},
	}
	row := &messageRow{Text: text, ReplyTo: reply, Mentions: mentions}
	err := c.sendE2EE(ctx, t, out, content, c.quotedMetadata(replyTo), row)
	return row.ID, err
}

// facebookSendMentions prepares LightSpeed tags and the same metadata for the local echo.
func facebookSendMentions(text string, mentions []apiMention, thread *threadRow, threadKey int64) ([]apiMention, *socket.MentionData) {
	supportsEveryone := thread.Type == table.GROUP_THREAD && thread.supportsEveryoneMention() && threadKey > 0
	var valid []apiMention
	var tags socket.Mentions
	var textUTF16 []uint16
	for _, m := range mentions {
		tag := socket.Mention{Offset: m.Offset, Length: m.Length}
		if m.UserID == "" {
			// A thread-wide mention targets the destination chat's Facebook thread ID.
			if !supportsEveryone {
				continue
			}
			if textUTF16 == nil {
				textUTF16 = utf16.Encode([]rune(text))
			}
			if !isEveryoneMention(m, textUTF16) {
				continue
			}
			tag.ID, tag.Type = threadKey, socket.MentionTypeThread
		} else {
			userID, err := strconv.ParseInt(m.UserID, 10, 64)
			if err != nil {
				continue
			}
			tag.ID, tag.Type = userID, socket.MentionTypePerson
		}
		valid = append(valid, m)
		tags = append(tags, tag)
	}
	return valid, tags.ToData()
}

func isEveryoneMention(mention apiMention, text []uint16) bool {
	const everyone = "@everyone"
	offset, length := mention.Offset, mention.Length
	return mention.UserID == "" && length == len(everyone) && offset >= 0 && offset <= len(text)-length &&
		strings.EqualFold(string(utf16.Decode(text[offset:offset+length])), everyone)
}

// MARK: Over the Facebook connection

func (c *Core) newSendTask(t *threadRow, out outgoing, sendType table.SendType) *socket.SendMessageTask {
	task := &socket.SendMessageTask{
		ThreadId:         c.fbThreadKey(t.ID),
		Otid:             out.otid,
		Source:           table.MESSENGER_INBOX_IN_THREAD,
		InitiatingSource: table.FACEBOOK_INBOX,
		SendType:         sendType,
		SyncGroup:        syncGroupMain,
	}
	if t.IsRequest() {
		task.Source = table.MESSENGER_INBOX_PENDING_REQUESTS
	}
	return task
}

func (c *Core) sendTasks(task *socket.SendMessageTask) []socket.Task {
	tasks := []socket.Task{task}
	if !c.embedded {
		tasks = append(tasks, &socket.ThreadMarkReadTask{ThreadId: task.ThreadId, LastReadWatermarkTs: time.Now().UnixMilli(), SyncGroup: syncGroupMain})
	}
	return tasks
}

// sendFBTask sends the message. The server
// confirms it in the response or a later sync (resolvePending).
func (c *Core) sendFBTask(ctx context.Context, threadID string, out outgoing, task *socket.SendMessageTask) error {
	cli, err := c.requireClient()
	if err != nil {
		return c.failPending(threadID, out.pendingID, err)
	}
	return c.sendFBTaskOn(ctx, cli, threadID, out, task)
}

func (c *Core) sendFBTaskOn(ctx context.Context, cli *messagix.Client, threadID string, out outgoing, task *socket.SendMessageTask) error {
	var err error
	c.addPending(out, threadID)
	// EGK already waited for this socket before dispatch. Do not start a
	// second, longer reconnect wait after an upload or a previous attempt.
	if !c.embedded {
		err = cli.WaitUntilCanSendMessages(ctx, 30*time.Second)
	} else if ctx.Err() != nil || c.client() != cli || !cli.IsConnected() {
		err = errNotConnected
	}
	if err != nil {
		c.resolvePending(out.otidStr, "", err.Error())
		return err
	}
	resp, err := cli.ExecuteTasks(ctx, c.sendTasks(task)...)
	if err != nil {
		c.resolvePending(out.otidStr, "", err.Error())
		if c.embedded && len(task.AttachmentFBIds) > 1 {
			return ErrAlbumUncertain
		}
		return err
	}
	if resp != nil {
		c.handleTable(resp)
	}
	return nil
}

// MARK: Over the encrypted connection

// consumerMessage wraps message content for the encrypted connection.
func consumerMessage(content *waConsumerApplication.ConsumerApplication_Content) *waConsumerApplication.ConsumerApplication {
	return &waConsumerApplication.ConsumerApplication{
		Payload: &waConsumerApplication.ConsumerApplication_Payload{
			Payload: &waConsumerApplication.ConsumerApplication_Payload_Content{Content: content},
		},
	}
}

// quotedMetadata names the message replied to, for the encrypted connection.
func (c *Core) quotedMetadata(replyTo string) *waMsgApplication.MessageApplication_Metadata {
	if replyTo == "" {
		return nil
	}
	target := c.store.GetMessage(replyTo)
	if target == nil || target.WASender == "" {
		return nil
	}
	return &waMsgApplication.MessageApplication_Metadata{
		QuotedMessage: &waMsgApplication.MessageApplication_Metadata_QuotedMessage{
			StanzaID:    proto.String(target.ID),
			Participant: proto.String(target.WASender),
		},
	}
}

// sendE2EE sends a consumer message over the encrypted connection and stores our copy, row
// (whatsmeow doesn't echo our own messages back).
func (c *Core) sendE2EE(
	ctx context.Context, t *threadRow, out outgoing,
	content *waConsumerApplication.ConsumerApplication_Content,
	meta *waMsgApplication.MessageApplication_Metadata,
	row *messageRow,
) error {
	e2ee, err := c.requireE2EE()
	if err != nil {
		return c.failPending(t.ID, out.pendingID, err)
	}
	resp, err := e2ee.SendFBMessage(ctx, t.chatJID(), consumerMessage(content), meta, whatsmeow.SendRequestExtra{ID: out.otidStr})
	if err != nil {
		return c.failPending(t.ID, out.pendingID, err)
	}
	c.storeSentE2EE(t, out, row, resp)
	return nil
}

// storeSentE2EE stores a message sent over the encrypted connection and replaces its echo.
func (c *Core) storeSentE2EE(t *threadRow, out outgoing, row *messageRow, resp whatsmeow.SendResponse) {
	e2ee, err := c.requireE2EE()
	if err != nil {
		return
	}
	chat := t.chatJID()
	row.ID = resp.ID
	row.ThreadID = t.ID
	row.SenderID = c.selfID()
	row.Timestamp = resp.Timestamp.UnixMilli()
	row.WAChat = chat.String()
	row.WASender = e2ee.Store.ID.ToNonAD().String()
	if c.store.PutMessage(row) == nil {
		c.reconcileStoredMessage(row)
	}
	c.store.BumpThread(t.ID, row.Timestamp, snippetFor(row.Text, len(row.Attachments) > 0), row.SenderID)
	cs := newChangeSet()
	cs.messages[row.ID] = out.pendingID
	cs.thread(t.ID)
	c.flush(cs)
	// Sending reads the chat, as with Facebook messages (sendFBTask), also in the official apps.
	if !c.embedded {
		go c.sendE2EEReadWatermark(context.Background(), t, readMarkAfterSending(resp.Timestamp))
	}
}

// MARK: - Sending files

// mediaFile is a file to send, read from disk.
type mediaFile struct {
	caption                        string
	unchanged                      func() bool
	ptt                            bool
	audioSeconds                   uint32
	videoSeconds                   uint32
	mercuryKind                    string
	trace                          *UploadTrace
	path, filename, mimeType, kind string
	data                           []byte
	stream                         *io.SectionReader
	width, height                  int // pixels
}

func readMediaFile(path string) (*mediaFile, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	f := &mediaFile{path: path, filename: filepath.Base(path), data: data}
	f.mimeType = mime.TypeByExtension(strings.ToLower(filepath.Ext(path)))
	if f.mimeType == "" {
		f.mimeType = http.DetectContentType(data)
	}
	f.mimeType, _, _ = strings.Cut(f.mimeType, ";")
	f.kind = kindForMime(f.mimeType)
	if cfg, _, err := image.DecodeConfig(bytes.NewReader(data)); err == nil {
		f.width, f.height = cfg.Width, cfg.Height
	}
	return f, nil
}

// attachment describes the file as an attachment with the ID.
func (f *mediaFile) attachment(id string) apiAttachment {
	a := apiAttachment{
		ID: id, Kind: f.kind, LocalPath: f.path, Width: f.width, Height: f.height, Filename: f.filename, MimeType: f.mimeType,
	}
	if f.kind == kindAudio {
		a.PTT, a.AudioSeconds = new(f.ptt), f.audioSeconds
	}
	return a
}

func kindForMime(mimeType string) string {
	switch {
	case mimeType == "image/gif":
		return kindGIF
	case strings.HasPrefix(mimeType, "image/"):
		return kindImage
	case strings.HasPrefix(mimeType, "video/"):
		return kindVideo
	case strings.HasPrefix(mimeType, "audio/"):
		return kindAudio
	default:
		return kindFile
	}
}

// sendMedia sends files as one message (several photos and videos are one album).
func (c *Core) sendMedia(ctx context.Context, threadID string, paths []string) error {
	if c.embedded {
		return errors.New("file paths are not supported")
	}
	if len(paths) == 0 {
		return errors.New("no files to send")
	}
	t, err := c.thread(threadID)
	if err != nil {
		return err
	}
	files := make([]*mediaFile, 0, len(paths))
	for _, path := range paths {
		f, err := readMediaFile(path)
		if err != nil {
			return err
		}
		files = append(files, f)
	}
	out := newOutgoing()
	attachments := make([]apiAttachment, len(files))
	for i, f := range files {
		attachments[i] = f.attachment(out.pendingID + "-" + strconv.Itoa(i))
	}
	c.emitEcho(threadID, out, "", nil, nil, attachments)
	if t.Type.IsWhatsApp() {
		if len(files) == 1 {
			_, err := c.sendOneE2EEMedia(ctx, t, out, files[0])
			return err
		}
		_, _, err := c.sendE2EEAlbum(ctx, t, out, files, c.Owner())
		return err
	}
	return c.sendFBMedia(ctx, t, out, files, c.Owner())
}

func (f *mediaFile) mercuryUpload() *httpclient.MercuryUploadMedia {
	return &httpclient.MercuryUploadMedia{
		Filename: f.filename, MimeType: f.mimeType, MediaData: f.data, IsVoiceClip: f.ptt,
	}
}

// sendFBMedia uploads the files and sends them in one message.
func (c *Core) sendFBMedia(ctx context.Context, t *threadRow, out outgoing, files []*mediaFile, owner string) error {
	cli, err := c.requireClient()
	if err != nil {
		return c.failPending(t.ID, out.pendingID, err)
	}
	task := c.newSendTask(t, out, table.MEDIA)
	ready := func() bool {
		return !c.embedded || c.client() == cli && c.mediaDestination(ctx, t, owner) && c.fbThreadKey(t.ID) == task.ThreadId
	}
	err = uploadFBParts(task, files, ready, func(f *mediaFile) (int64, error) {
		if f.stream != nil {
			return uploadMercuryFile(ctx, cli, owner, task.ThreadId, f)
		}
		resp, err := cli.GetHTTP().SendMercuryUploadRequest(ctx, task.ThreadId, f.mercuryUpload())
		if err != nil {
			return 0, err
		}
		return mercuryResponseID(resp, f.mercuryKind)
	})
	if err != nil {
		return c.failPending(t.ID, out.pendingID, fmt.Errorf("upload failed: %w", err))
	}
	start := time.Now()
	err = c.sendFBTaskOn(ctx, cli, t.ID, out, task)
	if len(files) > 0 && files[0].trace != nil && (len(files) == 1 || err == nil || errors.Is(err, ErrAlbumUncertain)) {
		files[0].trace.SendMS = sinceMS(start)
	}
	return err
}

// Build one MEDIA task only after every upload has the requested class.
func uploadFBParts(task *socket.SendMessageTask, files []*mediaFile, ready func() bool, upload func(*mediaFile) (int64, error)) error {
	ids := make([]int64, 0, len(files))
	err := uploadMediaParts(files, ready, func(_ int, f *mediaFile) error {
		id, err := upload(f)
		if err != nil {
			return err
		}
		if id <= 0 {
			return ErrMedia
		}
		ids = append(ids, id)
		return nil
	})
	if err != nil {
		return err
	}
	task.AttachmentFBIds = ids
	if len(files) > 0 {
		task.Text = files[0].caption
	}
	return nil
}

// uploadE2EEMedia uploads a file for the encrypted connection: the message content, and the
// attachment as it's stored (with the keys to download it again).
func (c *Core) uploadE2EEMedia(ctx context.Context, e2ee encryptedMedia, f *mediaFile, id string) (*waConsumerApplication.ConsumerApplication_Content, storedAttachment, error) {
	mediaType := whatsmeow.MediaDocument
	switch f.kind {
	case kindImage:
		mediaType = whatsmeow.MediaImage
	case kindAudio:
		mediaType = whatsmeow.MediaAudio
	case kindVideo, kindGIF:
		// Messenger wants GIFs sent as (looping) videos.
		mediaType = whatsmeow.MediaVideo
	}
	uploaded, err := f.uploadEncrypted(ctx, e2ee, mediaType)
	if err != nil {
		return nil, storedAttachment{}, fmt.Errorf("upload failed: %w", err)
	}
	content, err := e2eeMediaContent(f, mediaType, uploaded)
	if err != nil {
		return nil, storedAttachment{}, err
	}
	stored := storedAttachment{
		apiAttachment: f.attachment(id),
		WA: &waMediaInfo{
			MediaType: string(mediaType), Key: uploaded.MediaKey, SHA256: uploaded.FileSHA256,
			EncSHA256: uploaded.FileEncSHA256, DirectPath: uploaded.DirectPath,
		},
	}
	return content, stored, nil
}

// e2eeMediaContent is the message content for an uploaded file.
func e2eeMediaContent(f *mediaFile, mediaType whatsmeow.MediaType, uploaded whatsmeow.UploadResponse) (*waConsumerApplication.ConsumerApplication_Content, error) {
	thumbW, thumbH := clampTo400(f.width, f.height)
	transport := &waMediaTransport.WAMediaTransport{
		Integral: &waMediaTransport.WAMediaTransport_Integral{
			FileSHA256:        uploaded.FileSHA256,
			MediaKey:          uploaded.MediaKey,
			FileEncSHA256:     uploaded.FileEncSHA256,
			DirectPath:        &uploaded.DirectPath,
			MediaKeyTimestamp: proto.Int64(time.Now().Unix()),
		},
		Ancillary: &waMediaTransport.WAMediaTransport_Ancillary{
			FileLength: proto.Uint64(uploaded.FileLength),
			Mimetype:   &f.mimeType,
			// Messenger's mobile apps won't show media without thumbnail dimensions.
			Thumbnail: &waMediaTransport.WAMediaTransport_Ancillary_Thumbnail{
				ThumbnailWidth:  proto.Uint32(uint32(thumbW)),
				ThumbnailHeight: proto.Uint32(uint32(thumbH)),
			},
			ObjectID: &uploaded.ObjectID,
		},
	}
	width, height := proto.Uint32(uint32(f.width)), proto.Uint32(uint32(f.height))

	content := &waConsumerApplication.ConsumerApplication_Content{}
	var err error
	switch mediaType {
	case whatsmeow.MediaAudio:
		msg := &waConsumerApplication.ConsumerApplication_AudioMessage{PTT: proto.Bool(f.ptt)}
		err = msg.Set(&waMediaTransport.AudioTransport{
			Integral:  &waMediaTransport.AudioTransport_Integral{Transport: transport},
			Ancillary: &waMediaTransport.AudioTransport_Ancillary{Seconds: proto.Uint32(f.audioSeconds)},
		})
		content.Content = &waConsumerApplication.ConsumerApplication_Content_AudioMessage{AudioMessage: msg}
	case whatsmeow.MediaImage:
		msg := &waConsumerApplication.ConsumerApplication_ImageMessage{}
		err = msg.Set(&waMediaTransport.ImageTransport{
			Integral:  &waMediaTransport.ImageTransport_Integral{Transport: transport},
			Ancillary: &waMediaTransport.ImageTransport_Ancillary{Width: width, Height: height},
		})
		content.Content = &waConsumerApplication.ConsumerApplication_Content_ImageMessage{ImageMessage: msg}
	case whatsmeow.MediaVideo:
		msg := &waConsumerApplication.ConsumerApplication_VideoMessage{}
		var seconds *uint32
		if f.videoSeconds > 0 {
			seconds = &f.videoSeconds
		}
		err = msg.Set(&waMediaTransport.VideoTransport{
			Integral: &waMediaTransport.VideoTransport_Integral{Transport: transport},
			Ancillary: &waMediaTransport.VideoTransport_Ancillary{
				Width: width, Height: height, Seconds: seconds, GifPlayback: proto.Bool(f.kind == kindGIF),
			},
		})
		content.Content = &waConsumerApplication.ConsumerApplication_Content_VideoMessage{VideoMessage: msg}
	default:
		msg := &waConsumerApplication.ConsumerApplication_DocumentMessage{FileName: proto.String(f.filename)}
		err = msg.Set(&waMediaTransport.DocumentTransport{
			Integral:  &waMediaTransport.DocumentTransport_Integral{Transport: transport},
			Ancillary: &waMediaTransport.DocumentTransport_Ancillary{},
		})
		content.Content = &waConsumerApplication.ConsumerApplication_Content_DocumentMessage{DocumentMessage: msg}
	}
	if err == nil && f.caption != "" {
		message, _ := encryptedMessageText(f.caption, nil, false)
		if image := content.GetImageMessage(); image != nil {
			image.Caption = message
		} else if video := content.GetVideoMessage(); video != nil {
			video.Caption = message
		} else {
			return nil, ErrCaptionUnsupported
		}
	}
	return content, err
}

// clampTo400 fits the size into 400×400 (the thumbnail size Messenger expects).
func clampTo400(w, h int) (int, int) {
	if w <= 0 || h <= 0 {
		return 400, 400
	}
	if w > h && w > 400 {
		return 400, h * 400 / w
	} else if h > 400 {
		return w * 400 / h, 400
	}
	return w, h
}
