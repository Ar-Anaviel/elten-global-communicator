package main

import (
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/purpshell/meowcaller/signaling"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type simulatedRoom struct {
	*simulatedVoice
	room *signaling.GroupCallUpdate
}

func (v *simulatedRoom) prepareRoom(room *signaling.GroupCallUpdate) voiceLink {
	v.room = room
	if v.during != nil {
		v.during()
	}
	return v
}

func roomFixture(t *testing.T) (*server, *simulatedRoom, request, *types.GroupInfo, *waBinary.Node) {
	t.Helper()
	srv, voice, q, group := outgoingGroupFixture(t, 3)
	engine := &simulatedRoom{simulatedVoice: voice}
	srv.active.voice.engine = engine
	q.Action = "join_group"
	info := waBinary.Node{Tag: "group_info", Attrs: waBinary.Attrs{"group-jid": group.JID, "transaction-id": "2",
		"media": "audio", "connected-limit": "32", "joinable": "1"}}
	users := make([]waBinary.Node, len(group.Participants))
	for i, member := range group.Participants {
		users[i] = waBinary.Node{Tag: "user", Attrs: waBinary.Attrs{"jid": member.LID, "state": "connected"}}
	}
	users[0].Attrs["state"] = "invited"
	info.Content = users
	action := waBinary.Node{Tag: "group_update", Attrs: waBinary.Attrs{"call-id": "ROOM", "call-creator": group.Participants[1].LID},
		Content: []waBinary.Node{info}}
	node := &waBinary.Node{Tag: "call", Attrs: waBinary.Attrs{"id": "UPDATE", "from": types.NewJID("ROOM", "call"),
		"t": strconv.FormatInt(time.Now().Unix(), 10)}, Content: []waBinary.Node{action}}
	return srv, engine, q, group, node
}

func snapshotJoin(t *testing.T, s *session, chat string) string {
	t.Helper()
	got := s.execute(t.Context(), request{Op: "snapshot", Limit: 10})
	for _, row := range got["items"].([]summary) {
		if row.ID == chat {
			raw, err := json.Marshal(row)
			if err != nil || strings.Contains(string(raw), "ROOM") || strings.Contains(string(raw), "@lid") {
				t.Fatal("leaked room data")
			}
			return row.VoiceJoin
		}
	}
	return ""
}

func TestVoiceGroupJoinIsExplicitAndNeverDials(t *testing.T) {
	srv, engine, q, group, node := roomFixture(t)
	s := srv.active
	readGroup := s.groupInfo
	s.groupInfo = func(context.Context, types.JID) (*types.GroupInfo, error) {
		t.Fatal("passive update fetched group membership")
		return nil, nil
	}
	ev := &events.UnknownCallEvent{Node: node}
	s.event(ev)
	q.ID = snapshotJoin(t, s, q.Chat)
	s.event(ev)
	if !callToken.MatchString(q.ID) || q.ID != snapshotJoin(t, s, q.Chat) ||
		len(s.calls.offers) > 0 || engine.room != nil || engine.answered != 0 {
		t.Fatal("passive group update emitted a call or changed its token")
	}
	for _, bad := range []request{
		{Op: q.Op, Action: q.Action, Account: q.Account, Ticket: q.Ticket, Chat: q.Chat},
		{Op: q.Op, Action: q.Action, Account: q.Account, Ticket: q.Ticket, ID: q.ID},
		{Op: q.Op, Action: "dial_group", Account: q.Account, Ticket: q.Ticket, Chat: q.Chat, ID: q.ID},
	} {
		if srv.execute(bad)["error"] != "format" {
			t.Fatal("ambiguous request accepted")
		}
	}
	s.groupInfo = readGroup
	engine.phase = "connecting"
	if got := srv.execute(q); got["state"] != "connecting" || got["voice_lane"] != true ||
		engine.room == nil || engine.room.GroupJID != group.JID || engine.room.CallID != "ROOM" ||
		engine.answered != 1 || engine.prepared != 0 || !engine.group.IsEmpty() || engine.dials != 0 ||
		engine.frames == nil || snapshotJoin(t, s, q.Chat) != "" {
		t.Fatal("did not join the selected room", got)
	}
	s.voice.disconnect()
	s.event(ev)
	if srv.execute(q)["error"] != "group_unavailable" || engine.answered != 1 || snapshotJoin(t, s, q.Chat) != "" {
		t.Fatal("replayed join")
	}
}

func TestVoiceGroupJoinRequiresCurrentRoomAndMembership(t *testing.T) {
	for _, mode := range []string{"sender", "recipient", "ambiguous", "expired", "no_group", "not_joinable", "video",
		"self_missing", "already_connected", "full", "wrong_account", "wrong_token", "membership", "ended", "revoked",
		"expired_after", "locked_after", "disconnected_after", "roster_changed_after"} {
		t.Run(mode, func(t *testing.T) {
			srv, engine, q, group, node := roomFixture(t)
			s := srv.active
			action := &node.GetChildren()[0]
			info := &action.GetChildren()[0]
			advertised := false
			switch mode {
			case "sender":
				node.Attrs["from"] = group.Participants[1].LID
			case "recipient":
				node.Attrs["recipient"] = group.Participants[1].LID
			case "ambiguous":
				action.Content = []waBinary.Node{*info, *info}
			case "expired":
				node.Attrs["t"] = strconv.FormatInt(time.Now().Add(-time.Minute).Unix(), 10)
			case "no_group":
				delete(info.Attrs, "group-jid")
			case "not_joinable":
				delete(info.Attrs, "joinable")
			case "video":
				info.Attrs["media"] = "video"
			case "self_missing":
				info.Content = info.GetChildren()[1:]
			case "already_connected":
				info.GetChildren()[0].Attrs["state"] = "connected"
			case "full":
				info.Attrs["connected-limit"] = "2"
			default:
				advertised = true
			}
			s.event(&events.UnknownCallEvent{Node: node})
			q.ID = snapshotJoin(t, s, q.Chat)
			if (q.ID != "") != advertised {
				t.Fatal("wrong room availability")
			}
			if !advertised {
				return
			}
			thread := s.book.chats[q.Chat]
			switch mode {
			case "wrong_account":
				q.Account = strings.Repeat("b", 32)
			case "wrong_token":
				q.ID = strings.Repeat("b", 32)
			case "membership":
				group.Participants = group.Participants[1:]
				group.ParticipantCount--
			case "ended":
				s.event(&events.CallTerminate{BasicCallMeta: types.BasicCallMeta{CallID: "ROOM", From: types.NewJID("ROOM", "call"),
					CallCreator: group.Participants[1].LID, GroupJID: group.JID, Timestamp: time.Now()}})
				s.event(&events.UnknownCallEvent{Node: node})
			case "revoked":
				info.Attrs["joinable"], info.Attrs["transaction-id"] = "0", "3"
				s.event(&events.UnknownCallEvent{Node: node})
			case "expired_after":
				engine.during = func() { thread.joinRoom.stamp = time.Now().Add(-time.Minute) }
			case "locked_after":
				engine.during = func() { s.book.block(group.JID) }
			case "disconnected_after":
				engine.during = func() { s.event(&events.Disconnected{}) }
			case "roster_changed_after":
				engine.during = func() { thread.groupRevision++ }
			}
			if srv.execute(q)["ok"] == true || engine.answered != 0 || engine.dials != 0 || !engine.group.IsEmpty() {
				t.Fatal("unsafe join or fallback")
			}
		})
	}
}
