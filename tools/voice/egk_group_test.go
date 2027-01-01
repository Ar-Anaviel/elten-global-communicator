package meowcaller

import (
	"context"
	"testing"
	"time"

	"github.com/purpshell/meowcaller/signaling"
	"go.mau.fi/whatsmeow"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
)

func egkGroupInvite() *events.CallOffer {
	peer := types.NewJID("300", types.HiddenUserServer)
	group := types.NewJID("12345", types.GroupServer)
	info := waBinary.Node{Tag: "group_info", Attrs: waBinary.Attrs{"media": "audio", "connected-limit": "32", "group-jid": group, "transaction-id": "2"},
		Content: []waBinary.Node{{Tag: "user", Attrs: waBinary.Attrs{"state": "connected", "jid": peer}}}}
	return &events.CallOffer{BasicCallMeta: types.BasicCallMeta{CallID: "SESSION", From: peer, CallCreator: peer, GroupJID: group, Timestamp: time.Now()},
		Data: &waBinary.Node{Tag: "offer", Attrs: waBinary.Attrs{"call-id": "SESSION", "call-creator": peer, "joinable": "1"}, Content: []waBinary.Node{info}}}
}

func TestEGKGroupJoinUsesOnlyRoomControl(t *testing.T) {
	self := types.NewJID("100", types.HiddenUserServer)
	peer := types.NewJID("200", types.HiddenUserServer)
	wa := whatsmeow.NewClient(&store.Device{LID: self}, waLog.Noop)
	defer wa.RemoveEventHandlers()
	c, err := NewVoiceClient(wa, func(*events.CallOffer) bool { return false })
	if err != nil {
		t.Fatal(err)
	}
	var sent []string
	c.eng.sendCallNode = func(_ context.Context, n waBinary.Node) error {
		if n.Tag != "call" || n.Attrs["to"] != types.NewJID("LIVE", "call") || len(n.GetChildren()) != 1 {
			t.Fatal("sent outside room")
		}
		sent = append(sent, n.GetChildren()[0].Tag)
		return nil
	}
	room := &signaling.GroupCallUpdate{CallID: "LIVE", CallCreator: peer, GroupJID: types.NewJID("111", types.GroupServer),
		Media: "audio", TransactionID: 2, ConnectedLimit: 32, Participants: []signaling.GroupCallParticipant{
			{JID: peer, State: "connected"}, {JID: self, State: "invited"},
		}}
	if c.PrepareVoiceRoom(room) != nil || len(sent) != 0 {
		t.Fatal("missing permission")
	}
	room.Joinable = true
	call := c.PrepareVoiceRoom(room)
	defer c.ForgetVoice(room.CallID)
	if call == nil || c.PrepareVoiceRoom(room) != nil || len(sent) != 1 || sent[0] != "preaccept" {
		t.Fatal("missing or duplicate preaccept")
	}
	if call.Answer() != nil || len(sent) != 2 || sent[1] != "accept" || call.State() != CallPhaseConnecting ||
		c.eng.lookup(room.CallID).started {
		t.Fatal("expected room accept and no media until server confirmation")
	}
	c.ForgetVoice(room.CallID)
	call = c.PrepareVoiceRoom(room)
	room.TransactionID++
	room.Joinable = false
	if call == nil || !c.eng.applyGroupUpdate(groupCallUpdateFromSignaling(*room)) || call.Answer() == nil ||
		len(sent) != 3 || sent[2] != "preaccept" {
		t.Fatal("accepted after the server replaced the room selection")
	}
}

func TestEGKGroupDialAcceptsOnlyMatchingRoomAck(t *testing.T) {
	ev := egkGroupInvite()
	self := types.NewJID("100", types.HiddenUserServer)
	self.Device = 3
	room := types.NewJID(ev.CallID, "call")
	other := types.NewJID("400", types.HiddenUserServer)
	wa := whatsmeow.NewClient(&store.Device{LID: self}, waLog.Noop)
	defer wa.RemoveEventHandlers()
	c, err := NewVoiceClient(wa, func(*events.CallOffer) bool { return false })
	if err != nil {
		t.Fatal(err)
	}
	if c.eng.requireRawCallAdapter() == nil {
		t.Fatal("general call link API enabled")
	}
	for _, opts := range []GroupCallOptions{
		{GroupJID: ev.GroupJID.String()},
		{VerifyGroup: func() bool { return true }},
		{GroupJID: ev.GroupJID.String(), Video: true, VerifyGroup: func() bool { return true }},
	} {
		if _, err := c.GroupCallWithOptions(context.Background(), []string{ev.CallCreator.String(), other.String()}, opts); err == nil {
			t.Fatal("missing gate, ad-hoc call or video")
		}
	}
	// No network or audio. Supply the same pending offer state as the
	// engine would install after successful device discovery.
	call := &Call{eng: c.eng, id: ev.CallID, phase: CallPhaseCalling}
	defer c.ForgetVoice(ev.CallID)
	m := c.eng.entry(ev.CallID)
	m.call, m.direction, m.group = call, CallDirectionOutgoing, true
	m.creator, m.from, m.voiceGroup, m.voiceOfferID = self, room, ev.GroupJID, "REQ"
	m.voiceTargets = []types.JID{ev.CallCreator, other}
	ack := func() *waBinary.Node {
		info := egkGroupInvite().Data.GetChildren()[0]
		info.Attrs["call-id"], info.Attrs["call-creator"] = ev.CallID, self
		return &waBinary.Node{Tag: "ack", Attrs: waBinary.Attrs{"class": "call", "from": room,
			"type": "offer", "id": "REQ"}, Content: []waBinary.Node{info}}
	}
	for i, alter := range []func(*waBinary.Node){
		func(n *waBinary.Node) { n.Attrs["id"] = "other" },
		func(n *waBinary.Node) { n.Attrs["type"] = "link_join" },
		func(n *waBinary.Node) { n.Attrs["from"] = other },
		func(n *waBinary.Node) { n.GetChildren()[0].Attrs["media"] = "video" },
		func(n *waBinary.Node) { n.GetChildren()[0].Attrs["call-creator"] = other },
		func(n *waBinary.Node) { n.GetChildren()[0].Attrs["call-id"] = "different" },
		func(n *waBinary.Node) { delete(n.GetChildren()[0].Attrs, "group-jid") },
		func(n *waBinary.Node) { n.GetChildren()[0].Attrs["group-jid"] = types.NewJID("987", types.GroupServer) },
		func(n *waBinary.Node) {
			n.GetChildren()[0].GetChildren()[0].Attrs["jid"] = types.NewJID("222", types.HiddenUserServer)
		},
		func(n *waBinary.Node) { n.Content = append(n.GetChildren(), n.GetChildren()[0]) },
	} {
		n := ack()
		alter(n)
		c.eng.onCallAck(n)
		if call.VoiceGroupConfirmed() || m.groupUpdate != nil || m.started {
			t.Fatalf("invalid group ack %d", i)
		}
	}
	m.direction = CallDirectionIncoming
	c.eng.onCallAck(ack())
	if m.groupUpdate != nil {
		t.Fatal("outbound ack applied to incoming call")
	}
	m.direction = CallDirectionOutgoing
	c.eng.onCallAck(ack())
	if !call.VoiceGroupConfirmed() || m.groupUpdate.TransactionID != 2 || m.started {
		t.Fatal("expected a verified roster without starting media")
	}
	replayed := ack()
	replayed.GetChildren()[0].Attrs["transaction-id"] = "3"
	c.eng.onCallAck(replayed)
	if m.groupUpdate.TransactionID != 2 {
		t.Fatal("replayed ack changed the active roster")
	}
}

func TestEGKGroupExplicitAdmissionAndControl(t *testing.T) {
	wa := whatsmeow.NewClient(&store.Device{}, waLog.Noop)
	defer wa.RemoveEventHandlers()
	c, err := NewVoiceClient(wa, func(*events.CallOffer) bool { return false })
	if err != nil {
		t.Fatal(err)
	}
	var nodes []waBinary.Node
	c.eng.sendCallNode = func(ctx context.Context, n waBinary.Node) error {
		if deadline, ok := ctx.Deadline(); n.Tag == "call" && (!ok || time.Until(deadline) > 5*time.Second) {
			t.Fatal("group controls must have a bounded lifetime")
		}
		nodes = append(nodes, n)
		return nil
	}
	ev := egkGroupInvite()
	room := types.NewJID(ev.CallID, "call")
	wa.DangerousInternals().DispatchEvent(ev)
	if !c.SupportsVoiceOffer(ev) || len(nodes) != 0 || c.eng.lookup(ev.CallID) != nil {
		t.Fatal("invitation must be passive")
	}
	call := c.PrepareVoice(ev)
	if call == nil || call.Peer() != ev.CallCreator || call.State() != CallPhaseRinging ||
		len(nodes) != 1 || nodes[0].GetChildren()[0].Tag != "preaccept" || nodes[0].Attrs["to"] != room {
		t.Fatal("room preaccept")
	}
	if call.Answer() != nil || call.Answer() == nil || len(nodes) != 2 || nodes[1].GetChildren()[0].Tag != "accept" || nodes[1].Attrs["to"] != room {
		t.Fatal("single room accept")
	}
	if call.State() != CallPhaseConnecting || c.eng.lookup(ev.CallID).started {
		t.Fatal("no media without server state")
	}
	child := *ev.Data
	child.Tag = "group_update"
	child.GetChildren()[0].Attrs["transaction-id"] = "3"
	node := &waBinary.Node{Tag: "call", Attrs: waBinary.Attrs{"id": "UPDATE", "from": ev.From}, Content: []waBinary.Node{child}}
	if c.eng.handleVoiceGroup(node) {
		t.Fatal("accepted roster from a user")
	}
	node.Attrs["from"] = room
	if !c.eng.handleVoiceGroup(node) || len(nodes) != 3 || nodes[2].Tag != "ack" || nodes[2].Attrs["type"] != "group_update" {
		t.Fatal("typed ack")
	}
	if c.eng.lookup(ev.CallID).groupUpdate.TransactionID != 3 {
		t.Fatal("roster did not advance")
	}
	roster := c.eng.lookup(ev.CallID).groupUpdate
	if !voiceGroupMember(roster, ev.From) || voiceGroupMember(roster, types.NewJID("99", types.HiddenUserServer)) {
		t.Fatal("group control not scoped to the roster")
	}
	if state, ok := call.GroupState(); !ok || state.TransactionID != 3 || len(state.Participants) != 1 || state.Participants[0].JID != ev.From {
		t.Fatal("accepted call has no usable participant list")
	}
	child.GetChildren()[0].Attrs["group-jid"] = types.NewJID("999", types.GroupServer)
	if c.eng.handleVoiceGroup(node) {
		t.Fatal("wrong group")
	}
	if c.eng.groupTerminated(ev.BasicCallMeta) {
		t.Fatal("leaving user ended group")
	}
	if call.Hangup() != nil || c.eng.lookup(ev.CallID) != nil || len(nodes) != 4 || nodes[3].Attrs["to"] != room || nodes[3].GetChildren()[0].Tag != "terminate" {
		t.Fatal("room hangup")
	}
	if c.eng.handleVoiceGroup(node) {
		t.Fatal("control after close")
	}
}

func TestEGKGroupInvitationBoundaries(t *testing.T) {
	wa := whatsmeow.NewClient(&store.Device{}, waLog.Noop)
	defer wa.RemoveEventHandlers()
	c, err := NewVoiceClient(wa, func(*events.CallOffer) bool { return false })
	if err != nil {
		t.Fatal(err)
	}
	for i, corrupt := range []func(*events.CallOffer){
		func(ev *events.CallOffer) { ev.GroupJID = types.EmptyJID },
		func(ev *events.CallOffer) { ev.CallID = "other" },
		func(ev *events.CallOffer) { ev.From = types.NewJID("7", types.HiddenUserServer) },
		func(ev *events.CallOffer) { ev.Data.Attrs["joinable"] = "0" },
		func(ev *events.CallOffer) { ev.Data.GetChildren()[0].Attrs["joinable"] = "0" },
		func(ev *events.CallOffer) { ev.Data.Attrs["media"] = "video" },
		func(ev *events.CallOffer) { ev.Data.GetChildren()[0].Attrs["is_call_ended"] = "1" },
		func(ev *events.CallOffer) { ev.Data.Attrs["is_call_ended"] = "1" },
		func(ev *events.CallOffer) { ev.Timestamp = time.Now().Add(-time.Minute) },
		func(ev *events.CallOffer) { ev.Data.GetChildren()[0].Attrs["media"] = "video" },
		func(ev *events.CallOffer) { ev.Data.GetChildren()[0].Content = nil },
		func(ev *events.CallOffer) { ev.Data.Attrs["group-jid"] = types.NewJID("777", types.GroupServer) },
	} {
		ev := egkGroupInvite()
		corrupt(ev)
		if c.SupportsVoiceOffer(ev) || c.PrepareVoice(ev) != nil {
			t.Fatalf("invalid offer %d", i)
		}
	}
	c.eng.sendCallNode = func(context.Context, waBinary.Node) error { return errVoice }
	if c.PrepareVoice(egkGroupInvite()) != nil || c.eng.lookup("SESSION") != nil {
		t.Fatal("retained failed invitation")
	}
}
