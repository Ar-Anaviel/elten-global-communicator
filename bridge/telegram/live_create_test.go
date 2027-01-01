package main

import (
	"bytes"
	"encoding/json"
	"testing"
)

func createCommand(channel bool) response {
	q := roomCommand()
	delete(q, "id")
	q["channel"] = channel
	return q
}

func emptyChat(basic, channel bool) response {
	chat := roomChat()
	chat["video_chat"] = response{"@type": "videoChat", "group_call_id": 0, "has_participants": false}
	if basic {
		chat["type"] = response{"@type": "chatTypeBasicGroup", "basic_group_id": 17}
	} else {
		chat["type"] = response{"@type": "chatTypeSupergroup", "supergroup_id": 17, "is_channel": channel}
	}
	return chat
}

func roomRights(basic, channel bool) response {
	if basic {
		return response{"@type": "basicGroup", "id": 17, "is_active": true, "upgraded_to_supergroup_id": 0,
			"status": response{"@type": "chatMemberStatusCreator", "is_member": true, "is_anonymous": false}}
	}
	return response{"@type": "supergroup", "id": 17, "is_channel": channel,
		"is_direct_messages_group": false, "is_administered_direct_messages_group": false,
		"status": response{"@type": "chatMemberStatusAdministrator", "rights": response{
			"@type": "chatAdministratorRights", "can_manage_video_chats": true, "is_anonymous": false}}}
}

func (h *callFixture) creationReply(name string, reply response) response {
	h.t.Helper()
	query := h.query(name)
	reply["@extra"] = query["@extra"]
	h.update(reply)
	return query
}

func (h *callFixture) roomUpdate(event response) {
	h.t.Helper()
	event["@client_id"] = 42
	raw, err := json.Marshal(event)
	if err != nil {
		h.t.Fatal(err)
	}
	h.td.events = append(h.td.events, raw)
	if got, ok := h.s.receive(0)["event"].(json.RawMessage); !ok || !bytes.Equal(got, raw) {
		h.t.Fatal("ordinary chat update was swallowed")
	}
}

func (h *callFixture) roomPermission(basic, channel bool, rights response) {
	h.t.Helper()
	h.command("create_room", createCommand(channel), "connecting")
	q := h.creationReply("getChat", emptyChat(basic, channel))
	if q["chat_id"] != float64(-123) {
		h.t.Fatal("unexpected chat")
	}
	q = h.creationReply("getOption", response{"@type": "optionValueInteger", "value": "42"})
	if q["name"] != "my_id" {
		h.t.Fatal("missing account check")
	}
	kind, field := "getSupergroup", "supergroup_id"
	if basic {
		kind, field = "getBasicGroup", "basic_group_id"
	}
	if h.creationReply(kind, rights)[field] != float64(17) {
		h.t.Fatal("wrong group for permission check")
	}
}

func TestVoiceChatCreateRoomAndJoin(t *testing.T) {
	for _, mode := range []string{"basic", "super", "channel"} {
		t.Run(mode, func(t *testing.T) {
			basic, channel := mode == "basic", mode == "channel"
			h, e := fakeRoom(t)
			h.roomPermission(basic, channel, roomRights(basic, channel))
			chat := emptyChat(basic, channel)
			chat["video_chat"].(response)["default_participant_id"] = response{"@type": "messageSenderUser", "user_id": 42}
			other := roomRights(basic, channel)
			other["id"], other["status"] = 18, response{"@type": "chatMemberStatusLeft"}
			h.roomUpdate(response{"@type": "updateSupergroup", "supergroup": other})
			h.creationReply("getChat", chat)
			chat["video_chat"].(response)["group_call_id"] = 52
			h.roomUpdate(response{"@type": "updateChatVideoChat", "chat_id": -123, "video_chat": chat["video_chat"]})
			q := h.creationReply("createVideoChat", response{"@type": "groupCallId", "id": 52})
			if q["chat_id"] != float64(-123) || q["start_date"] != float64(0) ||
				q["is_rtmp_stream"] != false || q["title"] != "" {
				t.Fatal("wrong room creation settings")
			}
			if h.command("poll", nil, "connecting")["room_created"] != true {
				t.Fatal("room creation not confirmed to caller")
			}
			h.creationReply("getChat", chat)
			h.creationReply("getGroupCall", roomCall())
			join := h.creationReply("joinVideoChat", response{"@type": "text", "text": "secret-test"})
			if join["group_call_id"] != float64(52) || join["join_parameters"].(map[string]any)["is_my_video_enabled"] != false {
				t.Fatal("not an audio-only join to the created room")
			}
			e.emit(mediaEvent{State: "connected"})
			r := h.command("poll", nil, "connected")
			if r["room_created"] != true || r["group_call_id"] != int32(52) || r["listen_only"] != channel {
				t.Fatal("wrong owner or channel state")
			}
			h.command("end", nil, "ended")
			h.query("leaveGroupCall")
			if len(h.td.queries) != 0 {
				t.Fatal("leaving a room should not end it for others")
			}
		})
	}
}

func TestVoiceChatCreateRoomRequiresVerifiedAdmin(t *testing.T) {
	for _, mode := range []string{"owner_left", "inactive", "upgraded", "other", "anonymous", "channel", "normal_user",
		"no_rights", "direct", "missing_status", "unknown", "restricted", "revoked"} {
		t.Run(mode, func(t *testing.T) {
			h, e := fakeRoom(t)
			basic := mode == "owner_left" || mode == "inactive" || mode == "upgraded"
			group := roomRights(basic, false)
			status := group["status"].(response)
			switch mode {
			case "owner_left":
				status["is_member"] = false
			case "inactive":
				group["is_active"] = false
			case "upgraded":
				group["upgraded_to_supergroup_id"] = 34
			case "other":
				group["id"] = 33
			case "anonymous":
				status["rights"].(response)["is_anonymous"] = true
			case "channel":
				group["is_channel"] = true
			case "normal_user":
				status["@type"] = "chatMemberStatusMember"
			case "no_rights":
				status["rights"].(response)["can_manage_video_chats"] = false
			case "direct":
				group["is_direct_messages_group"] = true
			case "missing_status":
				delete(group, "status")
			case "unknown":
				delete(group, "is_channel")
			case "restricted":
				group["restriction_info"] = response{"@type": "restrictionInfo"}
			}
			h.roomPermission(basic, false, group)
			if mode == "revoked" {
				group["status"] = response{"@type": "chatMemberStatusLeft"}
				h.roomUpdate(response{"@type": "updateSupergroup", "supergroup": group})
				h.creationReply("getChat", emptyChat(false, false))
			}
			r := h.command("poll", nil, "failed")
			if len(h.td.queries) != 0 || e.peer != 0 || e.closes != 1 || r["room_created"] != nil {
				t.Fatal("created a room without a current admin right")
			}
		})
	}
}

func TestVoiceChatCreateRoomRejectsUnboundTargets(t *testing.T) {
	h, _ := fakeRoom(t)
	h.command("create_room", roomCommand(), "denied")
	for _, modify := range []func(response){
		func(r response) { r["type"].(response)["supergroup_id"] = 101 },
		func(r response) { r["type"].(response)["is_channel"] = true },
		func(r response) { r["type"].(response)["@type"] = "chatTypePrivate" },
		func(r response) { r["video_chat"].(response)["group_call_id"] = 52 },
		func(r response) { r["video_chat"].(response)["has_participants"] = true },
		func(r response) {
			r["video_chat"].(response)["default_participant_id"] = response{"@type": "messageSenderUser", "user_id": 92}
		},
		func(r response) { delete(r["video_chat"].(response), "group_call_id") },
		func(r response) { delete(r, "video_chat") },
	} {
		h, _ := fakeRoom(t)
		h.roomPermission(false, false, roomRights(false, false))
		chat := emptyChat(false, false)
		modify(chat)
		h.creationReply("getChat", chat)
		h.command("poll", nil, "failed")
		if len(h.td.queries) != 0 {
			t.Fatal("target changed between verification and creation")
		}
	}
}

func TestVoiceChatCreationSurvivesJoinFailureWithoutRetry(t *testing.T) {
	for _, mode := range []string{"cancelled", "timeout", "denied", "late_conflict", "became_anonymous", "join_error"} {
		t.Run(mode, func(t *testing.T) {
			h, _ := fakeRoom(t)
			h.roomPermission(false, false, roomRights(false, false))
			chat := emptyChat(false, false)
			h.creationReply("getChat", chat)
			ack := response{"@type": "groupCallId", "id": 52}
			switch mode {
			case "cancelled":
				if h.command("end", nil, "ended")["room_unconfirmed"] != true {
					t.Fatal("unknown creation outcome concealed")
				}
			case "timeout":
				ack = response{"@type": "error", "code": 500}
			case "denied":
				ack = response{"@type": "error", "code": 403}
			case "late_conflict":
				h.roomUpdate(response{"@type": "updateChatVideoChat", "chat_id": -123,
					"video_chat": response{"@type": "videoChat", "group_call_id": 91}})
			case "became_anonymous":
				rights := roomRights(false, false)
				rights["status"].(response)["rights"].(response)["is_anonymous"] = true
				h.roomUpdate(response{"@type": "updateSupergroup", "supergroup": rights})
			}
			q := h.creationReply("createVideoChat", ack)
			h.update(response{"@type": "groupCallId", "id": 52, "@extra": q["@extra"]})
			if mode == "join_error" {
				chat["video_chat"].(response)["group_call_id"] = 52
				h.creationReply("getChat", chat)
				h.creationReply("getGroupCall", roomCall())
				h.creationReply("joinVideoChat", response{"@type": "error", "code": 400})
			}
			if mode != "cancelled" {
				r := h.command("poll", nil, "failed")
				created := mode == "join_error" || mode == "late_conflict" || mode == "became_anonymous"
				if (r["room_created"] == true) != created || created && r["group_call_id"] != int32(52) ||
					(r["room_unconfirmed"] == true) != (mode == "timeout") {
					t.Fatal("wrong room outcome after failure")
				}
			}
			h.command("create_room", createCommand(false), "busy")
			if len(h.td.queries) != 0 {
				t.Fatal("retried or joined despite cancellation or conflicting status")
			}
		})
	}
}
