package main

import (
	"context"
	"strconv"
	"strings"
	"testing"
	"time"

	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func groupVoiceFixture(t *testing.T) (*server, *simulatedVoice, request, types.BasicCallMeta, *[]response) {
	t.Helper()
	srv, v, q, m, frames := voiceFixture(t)
	m.GroupJID = types.NewJID("111-222", types.GroupServer)
	thread := srv.active.book.ensure(m.GroupJID, 1)
	thread.Title = "Friends"
	q.Chat = thread.ID
	return srv, v, q, m, frames
}

func groupVoiceOffer(m types.BasicCallMeta) *events.CallOffer {
	info := waBinary.Node{Tag: "group_info", Attrs: waBinary.Attrs{"group-jid": m.GroupJID,
		"media": "audio", "transaction-id": "2", "connected-limit": "32"},
		Content: []waBinary.Node{{Tag: "user", Attrs: waBinary.Attrs{"jid": m.CallCreator, "state": "connected"}}}}
	return &events.CallOffer{BasicCallMeta: m, Data: &waBinary.Node{Tag: "offer",
		Attrs:   waBinary.Attrs{"call-id": m.CallID, "call-creator": m.CallCreator, "joinable": "1"},
		Content: []waBinary.Node{info}}}
}

func outgoingGroupFixture(t *testing.T, size int) (*server, *simulatedVoice, request, *types.GroupInfo) {
	t.Helper()
	srv, v, q, m, _ := groupVoiceFixture(t)
	q.Action = "dial_group"
	info := &types.GroupInfo{JID: m.GroupJID, GroupName: types.GroupName{Name: "Friends"}, ParticipantCount: size}
	for i := 0; i < size; i++ {
		id := types.NewJID(strconv.Itoa(1000+i), types.HiddenUserServer)
		info.Participants = append(info.Participants, types.GroupParticipant{JID: id, LID: id})
	}
	s := srv.active
	s.client.Store.LID = info.Participants[0].LID
	s.client.Store.LID.Device = 4
	t.Cleanup(func() { s.client.Store.LID = types.EmptyJID })
	s.groupInfo = func(ctx context.Context, group types.JID) (*types.GroupInfo, error) {
		if _, ok := ctx.Deadline(); !ok || group != m.GroupJID {
			t.Fatal("unbound roster lookup")
		}
		return info, nil
	}
	return srv, v, q, info
}

func TestVoiceGroupDialRequiresExplicitActionAndCallsAllMembers(t *testing.T) {
	for _, size := range []int{3, 32} {
		srv, v, q, info := outgoingGroupFixture(t, size)
		s := srv.active
		info.Participants[1].PhoneNumber = types.NewJID("7001", types.DefaultUserServer)
		info.Participants[1].JID = info.Participants[1].PhoneNumber
		read := s.groupInfo
		s.groupInfo = func(context.Context, types.JID) (*types.GroupInfo, error) {
			t.Fatal("snapshot or invalid command requested membership")
			return nil, nil
		}
		items := s.execute(context.Background(), request{Op: "snapshot", Limit: 10})["items"].([]summary)
		found := false
		for _, row := range items {
			if row.ID == q.Chat {
				found = row.Group && row.VoiceChat
			}
		}
		if !found || !v.group.IsEmpty() || v.dials != 0 {
			t.Fatal("snapshot capability must be passive")
		}
		bad := q
		bad.Action = "dial"
		if srv.execute(bad)["ok"] == true {
			t.Fatal("private fallback")
		}
		bad = q
		bad.ID = q.Ticket
		if srv.execute(bad)["error"] != "format" {
			t.Fatal("offer ID cannot be used to originate a call")
		}
		s.groupInfo = read
		v.during = func() {
			s.event(&events.GroupInfo{JID: types.NewJID("888", types.GroupServer), Leave: []types.JID{info.Participants[1].LID}})
		}
		result := srv.execute(q)
		if result["voice_lane"] != true || result["state"] != "ringing" ||
			v.group != info.JID || len(v.groupTargets) != size-1 || v.dials != 0 || v.prepared != 0 || v.answered != 0 {
			t.Fatalf("group call %d: %v", size, result)
		}
		for i, target := range v.groupTargets {
			if target != info.Participants[i+1].LID.String() {
				t.Fatal("recipient changed")
			}
		}
		if srv.execute(q)["error"] != "busy" {
			t.Fatal("overlapping call")
		}
	}
}

func TestVoiceGroupDialRejectsUnavailableRosterAndStaleSelection(t *testing.T) {
	for _, name := range []string{"small", "large", "absent", "duplicate", "other", "partial", "suspended",
		"community", "anonymous", "announcement", "lookup", "invalid", "no_lid", "blocked", "renamed", "private",
		"locked_after", "switched_after", "replaced_after", "disconnected_after", "member_left"} {
		t.Run(name, func(t *testing.T) {
			size := 4
			if name == "small" {
				size = 2
			} else if name == "large" {
				size = 33
			}
			srv, v, q, info := outgoingGroupFixture(t, size)
			s := srv.active
			switch name {
			case "absent":
				s.client.Store.LID = types.NewJID("8000", types.HiddenUserServer)
			case "duplicate":
				info.Participants[1] = info.Participants[2]
			case "other":
				info.JID = types.NewJID("999", types.GroupServer)
			case "partial":
				info.ParticipantCount++
			case "suspended":
				info.Suspended = true
			case "community":
				info.IsParent = true
			case "anonymous":
				info.IsIncognito = true
			case "announcement":
				info.IsAnnounce = true
			case "lookup":
				s.groupInfo = func(context.Context, types.JID) (*types.GroupInfo, error) { return nil, context.DeadlineExceeded }
			case "invalid":
				info.Participants[1].Error = 403
			case "no_lid":
				info.Participants[1] = types.GroupParticipant{JID: types.NewJID("7001", types.DefaultUserServer)}
			case "blocked":
				s.book.locked[info.Participants[1].LID] = true
			case "renamed":
				info.Name = "Different"
			case "private":
				q.Chat = "1234@lid"
			case "locked_after":
				v.during = func() { s.book.locked[info.JID] = true }
			case "switched_after":
				v.during = func() { s.account = strings.Repeat("b", 32) }
			case "replaced_after":
				v.during = func() { copy := *s.book.chats[q.Chat]; s.book.chats[q.Chat] = &copy }
			case "disconnected_after":
				v.during = s.voice.disconnect
			case "member_left":
				v.during = func() {
					s.event(&events.GroupInfo{JID: info.JID, Leave: []types.JID{info.Participants[1].LID}})
				}
			}
			if result := srv.execute(q); result["error"] != "group_unavailable" || s.voice.active != nil ||
				v.dials != 0 || v.answered != 0 || !v.group.IsEmpty() || v.frames != nil {
				t.Fatalf("unsafe dial: %v", result)
			}
		})
	}
}

func TestGroupVoiceUpgradeFromWhatsmeow(t *testing.T) {
	srv, v, q, m, frames := groupVoiceFixture(t)
	s := srv.active
	if srv.execute(q)["ok"] == true || v.dials != 0 {
		t.Fatal("dial must never start a group call")
	}
	s.event(&events.CallOfferNotice{BasicCallMeta: m, Media: "audio", Type: "group"})
	if len(*frames) != 1 || (*frames)[0]["group"] != true || (*frames)[0]["voice"] != nil {
		t.Fatal("notice alone offered an answer")
	}
	q.Action, q.ID = "accept", (*frames)[0]["id"].(string)
	if srv.execute(q)["ok"] == true || v.prepared != 0 {
		t.Fatal("joined from notice alone")
	}
	original := s.calls.offers[m.CallID]
	timer := original.timer
	// Exercise the pinned parser with group-jid only inside group_info.
	// A cancelled context suppresses Whatsmeow's synchronous network ACK.
	s.client.SynchronousAck = true
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	raw := waBinary.Node{Tag: "call", Attrs: waBinary.Attrs{
		"from": types.NewJID(m.CallID, "call"), "t": strconv.FormatInt(m.Timestamp.Unix()+1, 10),
	}, Content: []waBinary.Node{*groupVoiceOffer(m).Data}}
	for range 2 {
		s.client.DangerousInternals().HandleCallEvent(ctx, &raw)
	}
	if len(*frames) != 2 || (*frames)[1]["id"] != q.ID || (*frames)[1]["time"] != m.Timestamp.Unix() ||
		(*frames)[1]["voice"] != true || (*frames)[1]["group"] != true || (*frames)[1]["rejectable"] != false ||
		original != s.calls.offers[m.CallID] || timer != original.timer || original.offer == nil ||
		original.offer.GroupJID != m.GroupJID || v.prepared != 0 || v.dials != 0 {
		t.Fatal("second ring, missing offer or premature preparation")
	}
	for _, invalid := range []request{
		{Op: q.Op, Action: q.Action, ID: q.ID, Chat: m.CallCreator.String(), Account: q.Account, Ticket: q.Ticket},
		{Op: q.Op, Action: q.Action, ID: strings.Repeat("b", 32), Chat: q.Chat, Account: q.Account, Ticket: q.Ticket},
		{Op: q.Op, Action: q.Action, ID: q.ID, Chat: q.Chat, Account: strings.Repeat("b", 32), Ticket: q.Ticket},
	} {
		if srv.execute(invalid)["ok"] == true || v.prepared != 0 {
			t.Fatal("accepted a different thread, invitation or login")
		}
	}
	v.phase = "connecting"
	if got := srv.execute(q); got["state"] != "connecting" || v.answered != 1 || v.dials != 0 {
		t.Fatal("explicit answer failed", got)
	}
	v.phase = "missed"
	if got := srv.execute(request{Op: q.Op, Action: "poll", Account: q.Account, Ticket: q.Ticket}); got["state"] != "failed" {
		t.Fatal("accepted call was counted as missed", got)
	}
	if srv.execute(q)["ok"] == true || v.prepared != 1 || v.dials != 0 {
		t.Fatal("replayed group invitation")
	}
}

func TestGroupVoiceOfferSource(t *testing.T) {
	for _, source := range []string{"creator", "group", "room"} {
		t.Run(source, func(t *testing.T) {
			srv, v, q, m, frames := groupVoiceFixture(t)
			switch source {
			case "group":
				m.From = m.GroupJID
			case "room":
				m.From = types.NewJID(m.CallID, "call")
			}
			offer := groupVoiceOffer(m)
			if source == "creator" {
				offer.Data.Attrs["group-jid"] = m.GroupJID
				delete(offer.Data.GetChildren()[0].Attrs, "group-jid")
			} else {
				offer.GroupJID = types.EmptyJID
			}
			srv.active.event(offer)
			if len(*frames) != 1 || (*frames)[0]["chat"] != q.Chat || (*frames)[0]["voice"] != true ||
				(*frames)[0]["group"] != true || source != "creator" && !offer.GroupJID.IsEmpty() {
				t.Fatal("wrong routing or mutated event")
			}
			q.Action, q.ID = "accept", (*frames)[0]["id"].(string)
			v.phase = "connected"
			if srv.execute(q)["state"] != "connected" || v.answered != 1 || v.dials != 0 {
				t.Fatal("group answer did not reach the simulated engine")
			}
		})
	}
}

func TestGroupVoiceRejectsUnboundOffers(t *testing.T) {
	other := types.NewJID("555", types.GroupServer)
	stranger := types.NewJID("123456", types.HiddenUserServer)
	for _, scenario := range []string{"missing", "unknown", "conflict", "duplicate", "stale", "blocked", "archived",
		"sender", "room", "id", "creator", "video", "outer_video", "closed", "inner_closed", "no_snapshot", "alias", "unbound_group"} {
		t.Run(scenario, func(t *testing.T) {
			srv, v, q, m, frames := groupVoiceFixture(t)
			s := srv.active
			offer := groupVoiceOffer(m)
			info := offer.Data.GetChildren()[0]
			switch scenario {
			case "missing":
				s.book.forget(s.book.chats[q.Chat])
			case "unknown":
				offer.GroupJID, info.Attrs["group-jid"] = other, other
			case "conflict":
				info.Attrs["group-jid"] = other
			case "duplicate":
				offer.Data.Content = []waBinary.Node{info, info}
			case "stale":
				offer.Timestamp = time.Now().Add(-ringLifetime)
			case "blocked":
				s.book.locked[m.GroupJID] = true
			case "archived":
				s.book.chats[q.Chat].archived = true
			case "sender":
				offer.From = stranger
			case "room":
				offer.From = types.NewJID("other", "call")
			case "id":
				info.Attrs["call-id"] = "other"
			case "creator":
				info.Attrs["call-creator"] = stranger
			case "video":
				info.Attrs["media"] = "video"
			case "outer_video":
				offer.Data.Attrs["media"] = "video"
			case "closed":
				offer.Data.Attrs["joinable"] = "0"
			case "inner_closed":
				info.Attrs["joinable"] = "0"
			case "no_snapshot":
				offer.Data.Content = nil
			case "alias":
				s.book.link(m.CallCreator, types.NewJID("121212121", types.DefaultUserServer))
				offer.CallCreatorAlt = types.NewJID("131313131", types.DefaultUserServer)
			case "unbound_group":
				offer.GroupJID = types.EmptyJID
				delete(info.Attrs, "group-jid")
			}
			s.event(offer)
			if (scenario == "video" || scenario == "outer_video") && (len(*frames) != 1 || (*frames)[0]["video"] != true) {
				t.Fatal("video invitation announced as audio")
			}
			for _, frame := range *frames {
				if frame["voice"] == true || frame["group"] != true || frame["rejectable"] == true {
					t.Fatal("invalid invitation became actionable")
				}
				q.Action, q.ID = "accept", frame["id"].(string)
				if srv.execute(q)["ok"] == true || v.prepared != 0 || v.dials != 0 {
					t.Fatal("accepted an unbound invitation")
				}
			}
		})
	}
}

func TestGroupVoiceNoticeCannotBeRebound(t *testing.T) {
	for _, scenario := range []string{"expired", "earlier", "other_group", "other_creator", "room_ended", "replaced", "login"} {
		t.Run(scenario, func(t *testing.T) {
			srv, v, q, m, frames := groupVoiceFixture(t)
			s := srv.active
			now := m.Timestamp
			s.callEvent(&events.CallOfferNotice{BasicCallMeta: m, Type: "group", Media: "audio"}, now)
			q.Action, q.ID = "accept", (*frames)[0]["id"].(string)
			switch scenario {
			case "expired":
				now = now.Add(ringLifetime)
				m.Timestamp = now
			case "earlier":
				m.Timestamp = m.Timestamp.Add(-time.Second)
			case "other_group":
				m.GroupJID = types.NewJID("222", types.GroupServer)
				s.book.ensure(m.GroupJID, 1).Title = "Friends"
			case "other_creator":
				m.CallCreator = types.NewJID("555", types.HiddenUserServer)
				m.From = m.CallCreator
			case "room_ended":
				m.From = types.NewJID(m.CallID, "call")
				s.callEvent(&events.CallTerminate{BasicCallMeta: m}, now)
			case "replaced":
				s.book.forget(s.book.chats[q.Chat])
				s.book.ensure(m.GroupJID, 1).Title = "Friends"
			case "login":
				s.account = strings.Repeat("b", 32)
				q.Account = s.account
			}
			s.callEvent(groupVoiceOffer(m), now)
			for _, frame := range *frames {
				if frame["id"] != q.ID || frame["voice"] == true {
					t.Fatal("inconsistent offer attached to notice or started a new ring")
				}
			}
			if srv.execute(q)["ok"] == true || v.prepared != 0 || v.dials != 0 {
				t.Fatal("joined a stale or unrelated group call")
			}
		})
	}
}

func TestGroupVoiceRechecksAfterPreparation(t *testing.T) {
	for _, scenario := range []string{"archived", "private", "readonly", "locked", "creator", "alias", "expired", "elsewhere"} {
		t.Run(scenario, func(t *testing.T) {
			srv, v, q, m, frames := groupVoiceFixture(t)
			s := srv.active
			s.event(groupVoiceOffer(m))
			q.Action, q.ID = "accept", (*frames)[0]["id"].(string)
			v.during = func() {
				switch scenario {
				case "archived":
					s.book.chats[q.Chat].archived = true
				case "private":
					s.book.chats[q.Chat].privateHistory = true
				case "readonly":
					s.book.chats[q.Chat].ReadOnly = true
				case "locked":
					s.book.locked[m.GroupJID] = true
				case "creator":
					s.book.locked[m.CallCreator] = true
				case "alias":
					alt := types.NewJID("121212121", types.DefaultUserServer)
					s.book.link(m.CallCreator, alt)
					s.book.locked[alt] = true
				case "expired":
					s.calls.offers[m.CallID].start = time.Now().Add(-ringLifetime)
				case "elsewhere":
					s.event(&events.CallAccept{BasicCallMeta: m})
				}
			}
			if srv.execute(q)["ok"] == true || v.answered != 0 || v.prepared != 1 || v.dials != 0 ||
				len(v.stops) != 1 || v.stops[0] || len(*frames) != 2 || (*frames)[1]["voice"] == true {
				t.Fatal("invalid group accepted or preparation leaked")
			}
		})
	}
}
