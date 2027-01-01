package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"strconv"
	"strings"
	"time"

	"egc.local/messenger/libhermes"
	"egc.local/sessionvault/messagetext"
	"egc.local/sessionvault/transfer"
)

type inboxCommand struct {
	Target                                    string
	Forward                                   string `json:"forward_token"`
	AttachmentToken                           string `json:"attachment_token"`
	MediaKind                                 string `json:"media_kind"`
	Scope                                     string
	DeleteRevision                            string `json:"delete_revision"`
	E2EE                                      *bool
	Op, Account, Chat, ID, Text, Name, Cursor string
	Options                                   []string
	Pin                                       secretField
	Emoji                                     *string
	Query                                     *string
	Recipient                                 string
	Transfer                                  string
	Items                                     transfer.Album
	Reply                                     string `json:"reply_to"`
	Data                                      []byte
	Limit                                     int
	Value                                     *bool
	Seconds                                   uint32
	Single                                    bool
	Refresh                                   bool
	Opening                                   bool
}

func validMuteSeconds(seconds uint32) bool {
	switch seconds {
	case 900, 3600, 28800, 86400:
		return true
	}
	return false
}

func (q *inboxCommand) unavailable(reason string) response {
	result := failure("unavailable")
	if q.Op == "read" {
		result["read_reason"] = reason
	}
	return result
}

func (q *inboxCommand) readResponse(unread int, reason string, err error) response {
	var result response
	if err != nil {
		if q.Single || errors.Is(err, libhermes.ErrAccount) {
			return q.unavailable(reason)
		}
		result = failure("uncertain")
	} else {
		result = response{"ok": true, "unread": unread}
		if !q.Single {
			result["id"] = q.ID
		}
	}
	if reason != "" {
		result["read_reason"] = reason
	}
	return result
}

func (p *personalInbox) Handle(ctx context.Context, raw []byte) response {
	arrived := time.Now()
	var q inboxCommand
	defer func() {
		clear(q.Data)
		clear(q.Pin)
		clear(q.Options)
	}()
	if json.Unmarshal(raw, &q) != nil {
		return failure("format")
	}
	if q.Op == "restore_history" {
		clear(raw)
	}
	if q.Op == "send_poll" && !libhermes.ValidPoll(q.Text, q.Options) {
		return failure("format")
	}
	if (q.Op == "document" || q.Op == "album") && !messagetext.ValidCaption(q.Text, messagetext.Messenger) {
		return failure("format")
	}
	// All requests on this pipe are serial. A new search or a single attempt
	// to use a result invalidates the previous list even if a check fails.
	var selection recipientList
	if q.Op == "contacts" || q.Op == "start_chat" {
		selection = p.recipients.take()
	}
	return withConnection(ctx, p.engine, &q, arrived, func() error {
		if time.Since(p.checkpoint) > 30*time.Second {
			return p.save()
		}
		return nil
	}, func() response {
		return p.dispatch(ctx, q, selection)
	})
}

func (p *personalInbox) dispatch(ctx context.Context, q inboxCommand, selection recipientList) response {
	c := p.engine
	if q.Op == "snapshot" {
		if q.Limit < 1 || q.Limit > 200 {
			return failure("format")
		}
		rows, more, err := c.Snapshot(q.Limit, q.Account, q.Chat)
		if err != nil {
			return failure("unavailable")
		}
		p.voice.Listen(c)
		return response{"ok": true, "items": rows, "account": c.Owner(), "needs_pin": !c.HistoryReady(),
			"more": more, "reaction_events": c.DrainReactions()}
	}
	if q.Account == "" || q.Account != c.Owner() {
		return q.unavailable("account_changed")
	}
	if q.Op == "schedule_target" {
		title, group := c.ScheduleTarget(q.Account, q.Chat)
		if title == "" {
			return failure("unavailable")
		}
		return response{"ok": true, "account": q.Account, "chat": q.Chat, "title": title, "group": group}
	}
	if q.Op == "contacts" {
		return p.recipients.search(ctx, c, &q)
	}
	if q.Op == "start_chat" {
		return selection.start(ctx, c, &q)
	}
	if q.Op == "restore_history" {
		if err := restoreOnce(ctx, q.Pin, c.Restore); err != nil {
			return historyFailure(err)
		}
		if p.save() != nil {
			return failure("storage")
		}
		return response{"ok": true, "restored": true}
	}
	if q.Chat == "" || !c.Visible(q.Chat) {
		return q.unavailable("thread_unavailable")
	}
	return p.chat(ctx, &q)
}

func (p *personalInbox) chat(ctx context.Context, q *inboxCommand) (answer response) {
	c := p.engine
	if q.Transfer != "" {
		var stop context.CancelFunc
		ctx, stop = transfer.Watch(ctx, q.Transfer)
		defer stop()
		if ctx.Err() != nil {
			return failure("media_storage")
		}
	}
	var err error
	switch q.Op {
	case "call_thread":
		path, group := c.CallThread(q.Account, q.Chat, q.ID)
		if path == "" {
			return failure("unavailable")
		}
		return response{"ok": true, "account": q.Account, "chat": q.Chat, "group": group, "thread_path": path}
	case "history":
		var before int64
		if q.Cursor != "" {
			before, err = strconv.ParseInt(q.Cursor, 10, 64)
			if err != nil || before <= 0 {
				return failure("format")
			}
		}
		recent := "local"
		if before == 0 {
			recent, err = c.RefreshRecent(ctx, q.Chat, q.Refresh, q.Opening)
			if errors.Is(err, libhermes.ErrAccount) {
				return failure("unavailable")
			}
		}
		rows, cursor, err := c.HistoryRows(ctx, q.Chat, before)
		if err != nil {
			if ctx.Err() != nil {
				return failure("timeout")
			}
			return failure("service")
		}
		return response{"ok": true, "items": rows, "cursor": cursor, "recent_status": recent,
			"recent_failed": recent == "cached" || recent == "pin"}
	case "info":
		msg, receipts, _, err := c.MessageDetails(q.Chat, q.ID)
		if err != nil {
			return failure("unavailable")
		}
		if msg["deleted"] == true {
			return response{"ok": true, "message": msg}
		}
		return response{"ok": true, "message": msg, "readers": receipts.Readers,
			"delivered": receipts.Delivered, "delivered_at": receipts.DeliveredAt}
	case "media":
		var file *os.File
		keep := false
		if q.Transfer != "" {
			file, err = transfer.Create(q.Transfer)
			if err != nil {
				return failure("media_storage")
			}
			defer func() {
				if !keep {
					_ = os.Remove(file.Name())
				}
			}()
		}
		data, name, err := c.DownloadSelected(ctx, q.Chat, q.ID, q.AttachmentToken, file)
		size := int64(len(data))
		if file != nil {
			info, statErr := file.Stat()
			closeErr := file.Close()
			if err == nil {
				if statErr != nil || closeErr != nil || info.Size() == 0 {
					return failure("media_storage")
				}
				size = info.Size()
			}
		}
		if errors.Is(err, libhermes.ErrAccount) {
			return failure("unavailable")
		}
		if errors.Is(err, libhermes.ErrMediaHost) {
			return failure("media_host")
		}
		if errors.Is(err, libhermes.ErrMediaLimit) {
			return failure("media_response")
		}
		if _, storage := errors.AsType[*os.PathError](err); storage {
			return failure("media_storage")
		}
		if err != nil {
			return failure("media_network")
		}
		if c.Ended() || c.Owner() != q.Account || !c.HasMessage(q.Chat, q.ID) || ctx.Err() != nil {
			clear(data)
			return failure("unavailable")
		}
		result := response{"ok": true, "id": q.ID, "size": size, "name": name}
		if file != nil {
			keep = true
			result["transfer"] = q.Transfer
		} else {
			result["data"] = data
		}
		if q.AttachmentToken != "" {
			result["attachment_token"] = q.AttachmentToken
		}
		return result
	case "forward":
		if q.E2EE == nil || q.ID == "" || q.Target == "" || q.Chat == q.Target || len(q.Forward) != 32 {
			return failure("format")
		}
		err = c.Forward(ctx, q.Chat, q.ID, q.Target, q.Text, q.Forward, *q.E2EE)
		if errors.Is(err, libhermes.ErrMedia) || errors.Is(err, libhermes.ErrMediaLimit) {
			return failure("media_response")
		}
	case "send_poll":
		err = c.SendPoll(ctx, q.Account, q.Chat, q.Text, q.Options)
		if err == nil {
			// Messenger accepts a creation task without returning a message ID.
			return response{"ok": true, "account": q.Account, "chat": q.Chat}
		}
	case "send", "edit":
		if strings.TrimSpace(q.Text) == "" || !messagetext.Fits(q.Text, messagetext.Messenger) {
			return failure("format")
		}
		if q.Op == "send" {
			q.ID, err = c.Send(ctx, q.Chat, q.Text, q.Reply)
			if err == nil && q.ID == "" {
				return failure("uncertain")
			}
		} else {
			err = c.Edit(ctx, q.Chat, q.ID, q.Text)
		}
	case "delete":
		err = c.Delete(ctx, q.Account, q.Chat, q.ID, q.Scope, q.DeleteRevision)
		if err == nil {
			result := response{"ok": true, "account": q.Account, "chat": q.Chat, "id": q.ID, "scope": q.Scope}
			if q.Scope == "everyone" {
				if msg, _, _, e := c.MessageDetails(q.Chat, q.ID); e == nil && msg["deleted"] == true && q.Account == c.Owner() {
					result["message"] = msg
				}
			}
			return result
		}
		if errors.Is(err, libhermes.ErrDeleteUnsupported) {
			return failure("unsupported")
		}
	case "react":
		// Only an explicit empty string removes a reaction.
		if q.Emoji == nil {
			return failure("format")
		}
		switch *q.Emoji {
		case "", "❤️", "❤", "😆", "😮", "😢", "😡", "👍", "👎", "😂", "🙏":
		default:
			return failure("format")
		}
		err = c.React(ctx, q.Chat, q.ID, *q.Emoji)
	case "mute":
		if q.Value == nil || q.Seconds != 0 && (!*q.Value || !validMuteSeconds(q.Seconds)) {
			return failure("format")
		}
		err = c.Mute(ctx, q.Chat, *q.Value, time.Duration(q.Seconds)*time.Second)
	case "read":
		return q.readResponse(c.ReadWithReason(ctx, q.Account, q.Chat, q.ID, !q.Single))
	case "document", "album", "send_voice":
		start := time.Now()
		trace := &libhermes.UploadTrace{Origin: "upload"}
		defer func() {
			if answer != nil {
				trace.ElapsedMS = time.Since(start).Milliseconds()
				answer["media_trace"] = trace
				if answer["ok"] == true && q.Text != "" {
					if status := c.CaptionStatus(q.Account, q.Chat, q.ID, q.Text); status != "" {
						answer["caption_status"] = status
					}
				}
			}
		}()
		if q.Op == "album" {
			if !transfer.ValidAlbum(q.Items) {
				return failure("format")
			}
			watched, stop := transfer.WatchAlbum(ctx, q.Items)
			defer stop()
			if watched.Err() != nil {
				return failure("media_storage")
			}
			var confirmed int
			q.ID, confirmed, err = c.UploadAlbum(watched, q.Account, q.Chat, q.Text, q.Items, trace)
			if err != nil || q.ID == "" {
				return albumFailure(err, confirmed)
			}
			break
		}
		var file *os.File
		if q.Transfer != "" {
			file, err = transfer.Open(q.Transfer)
			if err != nil {
				return failure("media_storage")
			}
			defer file.Close()
		}
		q.ID, err = c.Upload(ctx, q.Chat, q.Name, q.MediaKind, q.Text, q.Data, q.Op == "send_voice", file, trace)
		if errors.Is(err, libhermes.ErrCaptionUnsupported) {
			return failure("caption_unsupported")
		}
		if errors.Is(err, libhermes.ErrMediaKind) {
			return failure("media_kind_unsupported")
		}
		if errors.Is(err, libhermes.ErrMediaInput) {
			return failure("format")
		}
		if errors.Is(err, libhermes.ErrMedia) {
			return failure("media_response")
		}
		if err == nil && q.ID == "" {
			return failure("uncertain")
		}
	default:
		return failure("unsupported")
	}
	if errors.Is(err, libhermes.ErrAccount) {
		return failure("unavailable")
	}
	if _, storage := errors.AsType[*os.PathError](err); storage && (q.Op == "forward" || q.Transfer != "") {
		return failure("media_storage")
	}
	if err != nil {
		return failure("uncertain")
	}
	return response{"ok": true, "id": q.ID}
}

func albumFailure(err error, confirmed int) response {
	if confirmed > 0 || err == nil || errors.Is(err, libhermes.ErrAlbumUncertain) {
		r := failure("uncertain")
		r["confirmed_count"] = confirmed
		return r
	}
	if _, storage := errors.AsType[*os.PathError](err); storage || errors.Is(err, libhermes.ErrAlbumStorage) {
		return failure("media_storage")
	}
	switch {
	case errors.Is(err, libhermes.ErrMediaKind):
		return failure("media_kind_unsupported")
	case errors.Is(err, libhermes.ErrMediaInput):
		return failure("format")
	case errors.Is(err, libhermes.ErrAccount), errors.Is(err, context.Canceled):
		return failure("unavailable")
	case errors.Is(err, context.DeadlineExceeded):
		return failure("timeout")
	default:
		return failure("media_response")
	}
}
