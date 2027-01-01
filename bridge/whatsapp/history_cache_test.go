package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func historyCycle(t *testing.T, a *archive) (archive, []byte) {
	t.Helper()
	data, err := a.historyBytes()
	if err != nil || len(data) > maxHistoryBytes {
		t.Fatal("serialize history", err)
	}
	again, err := a.historyBytes()
	if err != nil || !bytes.Equal(again, data) {
		t.Fatal("non-deterministic history")
	}
	book, err := parseHistory(data)
	if err != nil {
		t.Fatal("restore history", err)
	}
	return book, data
}

func TestHistoryCacheRestoresInboxAndMetadata(t *testing.T) {
	a := newArchive()
	pn, lid := parseAddress("1234@s.whatsapp.net"), parseAddress("5555@lid")
	me := parseAddress("9999@s.whatsapp.net")
	group := parseAddress("1234-987@g.us")
	a.link(pn, lid)
	a.put(pn, profile{saved: "Łucja"})
	a.setGroupName(group, "Przyjaciele")
	chat := a.ensure(lid, 100)
	chat.pin(true, time.Unix(99, 0))
	chat.muteUntil = -1
	chat.insert(&item{message: message{ID: "one", Time: 100, Text: "Hej", Sender: "Łucja"}, author: pn}, false)
	sent := &item{message: message{ID: "two", Time: 120, Text: "Cześć", Mine: true, ReplyTo: new("one")},
		author: me, sent: true}
	sent.deliveryReceipt(pn.String(), "Łucja", 121)
	chat.insert(sent, false)
	chat.applyEdit(sent, "Cześć!", 122000)
	sent.readReceipt(pn.String(), "Łucja", 123)
	chat.applyReaction(sent, "👍", 123000)
	chat.insert(&item{message: message{ID: "three", Time: 140, Sender: "Łucja", Attachment: true,
		Media: mediaDetails("voice", 300, 2), Voice: true, Duration: 2, Downloadable: true},
		author: pn, download: &mediaDownload{path: "do-not-export-path", key: []byte("do-not-export-key")}}, true)
	g := a.ensure(group, 200)
	g.insert(&item{message: message{ID: "four", Time: 200, Sender: "Łucja", Text: "Gruppa"}, author: lid}, true)
	g.manualUnread, g.ReadOnly = true, true
	a.put(parseAddress("4567@lid"), profile{saved: "unrelated contact"})
	b, raw := historyCycle(t, &a)
	if bytes.Contains(raw, []byte("do-not-export")) || bytes.Contains(raw, []byte("unrelated contact")) ||
		bytes.Contains(raw, []byte("ZG8tbm90LWV4cG9ydC1rZXk=")) {
		t.Fatal("extraneous data in cache")
	}
	if len(b.chats) != 2 || b.lookup(pn) != b.lookup(lid) || b.lookup(group).Title != "Przyjaciele" ||
		!b.lookup(group).manualUnread || !b.lookup(group).ReadOnly || b.lookup(group).messages[0].Sender != "Łucja" {
		t.Fatal("lost address or name")
	}
	got := b.lookup(pn)
	if got.Title != "Łucja" || got.Time != 140 || got.visible() == nil || !*got.visible() || got.muteUntil != -1 ||
		got.Unread != 1 || got.Preview == nil || *got.Preview != "three" || len(pendingReceipts(got.messages)[pn]) != 1 {
		t.Fatal("lost chat metadata")
	}
	reply := got.byID["two"]
	if reply == nil || !reply.sent || !reply.Edited || reply.Text != "Cześć!" || *reply.ReplyTo != "one" ||
		reply.author != me || reply.Reaction != "👍" || reply.status() != "READ" ||
		reply.readers[pn.String()].Time != 123 || reply.delivered[pn.String()] != "Łucja" || reply.deliveredAt[pn.String()] != 121 {
		t.Fatal("lost reply or receipt")
	}
	audio := got.byID["three"]
	if audio == nil || !audio.Attachment || audio.Media.Kind != "voice" || audio.Media.Seconds != 2 ||
		audio.download != nil || audio.Voice || audio.Downloadable || audio.Duration != 0 {
		t.Fatal("invalid restored voice note")
	}
	got.acknowledge(audio)
	got.discard(reply)
	c, _ := historyCycle(t, &b)
	if c.lookup(lid).Unread != 0 || c.lookup(lid).byID["two"] != nil {
		t.Fatal("deleted or read message restored")
	}
}

func TestHistoryCacheEmptyDeletedAndExcluded(t *testing.T) {
	a := newArchive()
	pn, lid := parseAddress("777@s.whatsapp.net"), parseAddress("999@lid")
	a.link(pn, lid)
	for i := 1; i <= 5; i++ {
		j := types.NewJID(fmt.Sprint(i), types.DefaultUserServer)
		c := a.ensure(j, 10)
		c.Title = "secret title"
		c.insert(&item{message: message{ID: "hidden", Text: "secret message", Time: 10}, author: j}, true)
		switch i {
		case 1:
			c.archived = true
		case 2:
			c.disappearing = true
		case 3:
			a.block(j)
		case 4:
			a.forget(c)
		case 5:
			c.recovered = true
		}
	}
	a.block(lid)
	open := parseAddress("888@lid")
	a.ensure(open, 120)
	b, raw := historyCycle(t, &a)
	if bytes.Contains(raw, []byte("secret")) || len(b.chats) != 1 || b.lookup(open).Time != 120 ||
		b.ensure(pn, 123) != nil || b.ensure(lid, 123) != nil {
		t.Fatal("excluded thread or alias restored")
	}
	b.forget(b.lookup(open))
	c, _ := historyCycle(t, &b)
	if len(c.chats) != 0 {
		t.Fatal("stale list after last removal")
	}
	empty := newArchive()
	if d, _ := historyCycle(t, &empty); len(d.chats) != 0 {
		t.Fatal("nonempty fresh list")
	}
}

func TestSavedHistoryRestoresSeveralPagesWithoutChangingPageSize(t *testing.T) {
	a := newArchive()
	peer := types.NewJID("111", types.DefaultUserServer)
	c := a.ensure(peer, 1)
	for i := 1; i <= cachedMessages+9; i++ {
		c.insert(&item{message: message{ID: fmt.Sprint(i), Text: "message", Time: int64(i)}, author: peer}, false)
	}
	b, _ := historyCycle(t, &a)
	stored := b.lookup(peer)
	if len(stored.messages) != cachedMessages || stored.messages[0].ID != "10" {
		t.Fatal("wrong saved history boundary")
	}
	var cursor *string
	for page := 0; page < cachedMessages/pageSize; page++ {
		result := stored.history(cursor)
		rows := result["items"].([]message)
		if len(rows) != pageSize || rows[0].ID != fmt.Sprint(10+cachedMessages-(page+1)*pageSize) {
			t.Fatal("page", page)
		}
		cursor = &rows[0].ID
	}
}

func BenchmarkReopenHistory(b *testing.B) {
	for _, count := range []int{pageSize, cachedMessages} {
		b.Run(fmt.Sprint(count), func(b *testing.B) {
			a := newArchive()
			for i := 1; i <= 40; i++ {
				peer := types.NewJID(fmt.Sprint(i), types.DefaultUserServer)
				c := a.ensure(peer, 1)
				for n := 1; n <= count; n++ {
					c.insert(&item{message: message{ID: fmt.Sprint(n), Time: int64(n), Text: "Sample message"}, author: peer}, false)
				}
			}
			data, err := a.historyBytes()
			if err != nil {
				b.Fatal(err)
			}
			b.ReportAllocs()
			b.SetBytes(int64(len(data)))
			for b.Loop() {
				if _, err := parseHistory(data); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

func TestHistoryCacheBounded(t *testing.T) {
	a := newArchive()
	group := a.ensure(parseAddress("1000-1@g.us"), 1)
	group.insert(&item{message: message{ID: "last", Time: 1, Text: "unread group post"}, author: parseAddress("3000@lid")}, true)
	text := strings.Repeat("<", 500)
	for i := 2; i <= maxChats; i++ {
		j := types.NewJID(fmt.Sprint(i), types.DefaultUserServer)
		c := a.ensure(j, 1)
		for n := 1; n <= 50; n++ {
			c.insert(&item{message: message{ID: fmt.Sprint(n), Time: int64(i*100 + n), Text: text}, author: j}, false)
		}
	}
	b, data := historyCycle(t, &a)
	recent := b.lookup(types.NewJID(fmt.Sprint(maxChats), types.DefaultUserServer))
	if len(data) > maxHistoryBytes || len(b.chats) != maxChats || len(recent.messages) != pageSize ||
		recent.messages[0].ID != "11" || recent.messages[pageSize-1].ID != "50" {
		t.Fatal("recent list or messages truncated")
	}
	oldest := b.lookup(group.chat)
	if oldest == nil || oldest.unreadCount() != 1 || len(oldest.messages) != 1 || !oldest.messages[0].Unread || oldest.messages[0].Text != "unread group post" {
		t.Fatal("other chats consumed the cache before the only unread group message")
	}
}

func TestHistoryCacheRecoveryAnchors(t *testing.T) {
	a := newArchive()
	for i := 1; i <= 6; i++ {
		j := types.NewJID(fmt.Sprint(i), types.HiddenUserServer)
		c := a.ensure(j, 70)
		c.Title, c.ReadOnly, c.recovered = "Jan", true, true
		c.oldest = &types.MessageInfo{
			MessageSource: types.MessageSource{Chat: j, IsFromMe: true},
			ID:            "anchor", Timestamp: time.Unix(60, 0), PushName: "not saved",
		}
		switch i {
		case 2:
			c.oldest.ID = ""
		case 3:
			c.oldest.Chat = types.NewJID("99", types.HiddenUserServer)
		case 4:
			c.Title = ""
		case 5:
			c.oldest.Timestamp = time.Time{}
		case 6:
			c.ReadOnly = false
		}
	}
	b, data := historyCycle(t, &a)
	j := parseAddress("1@lid")
	c := b.lookup(j)
	if len(b.chats) != 1 || c == nil || !c.ReadOnly || !c.recovered || c.oldest == nil ||
		c.oldest.Chat != j || c.oldest.ID != "anchor" || !c.oldest.IsFromMe || c.oldest.Timestamp.Unix() != 60 ||
		len(c.messages) > 0 || bytes.Contains(data, []byte("not saved")) {
		t.Fatal("invalid recovery anchor")
	}
	if _, err := parseHistory(bytes.Replace(data, []byte(`"ReadOnly":true`), []byte(`"ReadOnly":false`), 1)); err == nil {
		t.Fatal("accepted writable recovered shell")
	}
}

func TestHistoryDeliveryTimesAreOptionalAndValidated(t *testing.T) {
	a := newArchive()
	chat := a.ensure(parseAddress("456@s.whatsapp.net"), 100)
	sent := &item{message: message{ID: "one", Time: 100, Text: "hello", Mine: true}, author: parseAddress("999@s.whatsapp.net")}
	sent.deliveryReceipt(chat.ID, "Marta", 0)
	sent.readReceipt(chat.ID, "Marta", 120)
	chat.insert(sent, false)
	b, legacy := historyCycle(t, &a)
	info := b.lookup(chat.chat).byID["one"].info()
	if bytes.Contains(legacy, []byte("DeliveredAt")) || info["delivered_at"].([]int64)[0] != 0 ||
		info["readers"].([]reader)[0].Time != 120 {
		t.Fatal("legacy delivery time must stay unknown")
	}
	sent.deliveryReceipt(chat.ID, "Marta", 1700000000123)
	_, data := historyCycle(t, &a)
	for _, invalid := range []string{
		`"DeliveredAt":{"456@s.whatsapp.net":-1}`,
		`"DeliveredAt":{"456@s.whatsapp.net":1700000000000}`,
		`"DeliveredAt":{"789@s.whatsapp.net":110}`,
	} {
		bad := bytes.Replace(data, []byte(`"DeliveredAt":{"456@s.whatsapp.net":1700000000}`), []byte(invalid), 1)
		if _, err := parseHistory(bad); err == nil {
			t.Fatal("invalid or unmatched delivery time accepted")
		}
	}
}

func TestHistoryCacheAliasLinkedLate(t *testing.T) {
	a := newArchive()
	pn, lid := parseAddress("456@s.whatsapp.net"), parseAddress("654@lid")
	a.ensure(pn, 123)
	a.ensure(lid, 234)
	a.link(pn, lid)
	b, _ := historyCycle(t, &a)
	if len(b.chats) != 1 || b.lookup(pn) != b.lookup(lid) || b.lookup(pn).Time != 234 {
		t.Fatal("aliases not resolved to latest chat")
	}
}

func TestHistoryCacheRejectsInvalidInput(t *testing.T) {
	a := newArchive()
	j := parseAddress("1234@lid")
	c := a.ensure(j, 7)
	c.insert(&item{message: message{ID: "ok", Time: 7, Text: "hello"}, author: j}, true)
	_, data := historyCycle(t, &a)
	var image historyImage
	if err := json.Unmarshal(data, &image); err != nil {
		t.Fatal(err)
	}
	m := image.Chats[0].Messages[0]
	image.Chats[0].Messages = append(image.Chats[0].Messages, m)
	duplicate, _ := json.Marshal(image)
	for i, bad := range [][]byte{
		nil, []byte("{}"), []byte(`{"Version":1,"Chats":null}`), make([]byte, maxHistoryBytes+1), data[:len(data)-1], duplicate,
		bytes.Replace(data, []byte(`"Version":1`), []byte(`"Version":1,"Version":1`), 1),
		bytes.Replace(data, []byte(`"Version":1`), []byte(`"Version":2`), 1),
		bytes.Replace(data, []byte(`"Version":1`), []byte(`"Version":1,"key":"bogus"`), 1),
		bytes.ReplaceAll(data, []byte("1234@lid"), []byte("1234@broadcast")),
		bytes.ReplaceAll(data, []byte("1234@lid"), []byte("not-a-number@lid")),
		bytes.ReplaceAll(data, []byte(`"Author":"1234@lid"`), []byte(`"Author":"5678@lid"`)),
		[]byte(`{"Version":1,"Chats":[` + strings.Repeat("{},", maxChats) + `{}]}`),
	} {
		if _, err := parseHistory(bad); err == nil {
			t.Errorf("accepted damaged input %d", i)
		}
	}
}
