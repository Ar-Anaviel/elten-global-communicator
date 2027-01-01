package main

import (
	"slices"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type rosterSimulation struct {
	*simulatedVoice
	read func() []voiceMember
}

func (v *rosterSimulation) prepare(ev *events.CallOffer) voiceLink {
	v.simulatedVoice.prepare(ev)
	return v
}
func (v *rosterSimulation) groupMembers() []voiceMember { return v.read() }

func voiceRosterFixture(t *testing.T) (*server, *rosterSimulation, request, types.BasicCallMeta) {
	t.Helper()
	srv, v, q, m, frames := groupVoiceFixture(t)
	s := srv.active
	me := parseAddress("111@s.whatsapp.net")
	s.client.Store.ID, s.client.Store.LID = &me, parseAddress("222@lid")
	t.Cleanup(func() { s.client.Store.ID, s.client.Store.LID = nil, types.EmptyJID })
	source := &rosterSimulation{simulatedVoice: v}
	s.voice.engine = source
	s.event(groupVoiceOffer(m))
	q.Action, q.ID = "accept", (*frames)[0]["id"].(string)
	v.phase = "connecting"
	if got := srv.execute(q); got["state"] != "connecting" || got["participants"] != nil {
		t.Fatal("premature roster", got)
	}
	q.Action, q.ID, q.Chat = "audio", "", ""
	v.phase = "connected"
	return srv, source, q, m
}

func readyVoiceRoster(t *testing.T, r *voiceRoster) {
	t.Helper()
	select {
	case rows := <-r.pending:
		ready := make(chan []voiceMember, 1)
		ready <- rows
		r.pending = ready
	case <-time.After(2 * time.Second):
		t.Fatal("blocked roster")
	}
}

func TestVoiceRosterDoesNotBlockAudioOrExposeIdentifiers(t *testing.T) {
	srv, source, q, m := voiceRosterFixture(t)
	s := srv.active
	r := s.voice.active.roster
	if r == nil {
		t.Fatal("no group roster")
	}
	pn, hidden := parseAddress("48123456789@s.whatsapp.net"), parseAddress("333@lid")
	s.book.link(m.CallCreator, pn)
	s.book.put(pn, profile{saved: "Łucja"})
	s.book.put(hidden, profile{saved: "Hidden"})
	s.book.put(parseAddress("444@lid"), profile{push: "User 48123456789"})
	s.book.put(parseAddress("555@lid"), profile{title: "777@lid"})
	blockedPN := parseAddress("48654321987@s.whatsapp.net")
	s.book.locked[blockedPN] = true
	release := make(chan struct{})
	source.read = func() []voiceMember {
		<-release
		return []voiceMember{
			{jid: m.CallCreator}, {jid: pn}, {jid: hidden},
			{jid: parseAddress("111@s.whatsapp.net")}, {jid: parseAddress("222@lid")},
			{jid: parseAddress("444@lid")}, {jid: parseAddress("555@lid")},
			{jid: parseAddress("48123456780@s.whatsapp.net")},
			{jid: parseAddress("888@lid"), pn: blockedPN},
		}
	}
	for range 2 {
		if got := srv.execute(q); got["participants"] != nil || got["state"] != "connected" {
			t.Fatal("audio waited for an unavailable roster")
		}
	}
	close(release)
	readyVoiceRoster(t, r)
	s.book.locked[hidden] = true
	got := srv.execute(q)
	names, ok := got["participants"].([]string)
	if !ok || !slices.Equal(names, []string{"Łucja", "", "", ""}) {
		t.Fatal("visible names did not match the filtered roster")
	}
	q.Action = "poll"
	if got = srv.execute(q); got["participants"] != nil || r.pending != nil {
		t.Fatal("poll bypassed the audio refresh limit")
	}
	r.next = time.Now().Add(-time.Second)
	source.read = func() []voiceMember { return []voiceMember{} }
	srv.execute(q)
	readyVoiceRoster(t, r)
	names, ok = srv.execute(q)["participants"].([]string)
	if !ok || names == nil || len(names) != 0 {
		t.Fatal("old group roster was not cleared")
	}
}

func TestVoiceRosterRejectsChangedGroupAndInvalidData(t *testing.T) {
	srv, source, _, m := voiceRosterFixture(t)
	s := srv.active
	r := s.voice.active.roster
	for _, invalid := range [][]voiceMember{
		nil, make([]voiceMember, 257), {{jid: m.GroupJID}}, {{jid: m.CallCreator, pn: m.GroupJID}},
	} {
		source.read = func() []voiceMember { return invalid }
		if r.snapshot(s) != nil {
			t.Fatal("ambiguous participant data accepted")
		}
	}
	source.read = func() []voiceMember { return []voiceMember{{jid: m.CallCreator}} }
	now := time.Now()
	r.refresh(s, now, response{})
	readyVoiceRoster(t, r)
	s.book.locked[m.GroupJID] = true
	result := response{}
	r.refresh(s, now, result)
	if names, ok := result["participants"].([]string); !ok || names == nil || len(names) != 0 {
		t.Fatal("roster survived group lock")
	}
	delete(s.book.locked, m.GroupJID)
	client := s.client
	s.client = nil
	if r.snapshot(s) != nil {
		t.Fatal("roster survived disconnect")
	}
	s.client = client
	s.account = "another"
	if r.snapshot(s) != nil {
		t.Fatal("roster survived login change")
	}
}
