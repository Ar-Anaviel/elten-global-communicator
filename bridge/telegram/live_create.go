package main

import "encoding/json"

// createVideoChat is an administrative action visible to other users. It
// creates an ordinary chat-bound room, never an encrypted conference.
type roomCreation struct {
	basic                       bool
	groupID, user               int64
	authorised, issued, created bool
	rejected, conflict          bool
	announced                   int32
}

type tdRoomRights struct {
	Type        string    `json:"@type"`
	ID          int64     `json:"id"`
	Active      bool      `json:"is_active"`
	Upgraded    *int64    `json:"upgraded_to_supergroup_id"`
	Channel     *bool     `json:"is_channel"`
	Direct      *bool     `json:"is_direct_messages_group"`
	AdminDirect *bool     `json:"is_administered_direct_messages_group"`
	Restriction *struct{} `json:"restriction_info"`
	Status      struct {
		Type      string `json:"@type"`
		Member    bool   `json:"is_member"`
		Anonymous *bool  `json:"is_anonymous"`
		Rights    struct {
			Type      string `json:"@type"`
			Manage    bool   `json:"can_manage_video_chats"`
			Anonymous *bool  `json:"is_anonymous"`
		} `json:"rights"`
	} `json:"status"`
}

func (r *roomCreation) permitted(group tdRoomRights, channel bool) bool {
	if group.ID != r.groupID {
		return false
	}
	if r.basic {
		if group.Type != "basicGroup" || !group.Active || group.Upgraded == nil || *group.Upgraded != 0 {
			return false
		}
	} else if group.Type != "supergroup" || group.Channel == nil || *group.Channel != channel ||
		group.Direct == nil || *group.Direct || group.AdminDirect == nil || *group.AdminDirect || group.Restriction != nil {
		return false
	}
	// Joining as the user's own account must not reveal an anonymous admin.
	status := group.Status
	switch status.Type {
	case "chatMemberStatusCreator":
		return status.Member && status.Anonymous != nil && !*status.Anonymous
	case "chatMemberStatusAdministrator":
		rights := status.Rights
		return rights.Type == "chatAdministratorRights" && rights.Manage && rights.Anonymous != nil && !*rights.Anonymous
	}
	return false
}

func (r *roomCreation) lostRights(event json.RawMessage, kind string, channel bool) bool {
	if !r.authorised || r.basic != (kind == "updateBasicGroup") {
		return false
	}
	var update struct {
		Basic tdRoomRights `json:"basic_group"`
		Super tdRoomRights `json:"supergroup"`
	}
	err := json.Unmarshal(event, &update)
	group := update.Super
	if r.basic {
		group = update.Basic
	}
	if group.ID != r.groupID || err == nil && r.permitted(group, channel) {
		return false
	}
	if r.issued && !r.created {
		// Still consume the result, but never proceed to an automatic join
		// after the creator became anonymous or lost the required rights.
		r.conflict = true
		return false
	}
	return true
}

func (r *roomCreation) sameTarget(chat tdRoomChat) bool {
	if chat.Block != nil && string(chat.Block) != "null" {
		return false
	}
	if sender := chat.Video.Default; sender != nil && (sender.Type != "messageSenderUser" ||
		sender.User <= 0 || sender.User >= 1<<53 || r.user != 0 && sender.User != r.user) {
		return false
	}
	if r.basic {
		return chat.Type.Type == "chatTypeBasicGroup" && chat.Type.Basic == r.groupID && chat.Type.Super == 0
	}
	return chat.Type.Type == "chatTypeSupergroup" && chat.Type.Channel != nil &&
		chat.Type.Super == r.groupID && chat.Type.Basic == 0
}

func (r *roomCreation) observe(v tdVideoChat) bool {
	if !r.issued {
		return v.matches(0) && v.Participants != nil && !*v.Participants
	}
	// TDLib can announce the room to the chat before replying to the creator.
	// Only the matching createVideoChat reply establishes that we created it.
	if v.ID == nil || *v.ID <= 0 || !v.matches(*v.ID) || r.announced != 0 && r.announced != *v.ID {
		r.conflict = true
	} else {
		r.announced = *v.ID
	}
	return true
}

func (s *server) advanceCreation(c *liveCall, event json.RawMessage, kind string) {
	g := c.group
	r := g.creation
	switch g.pending {
	case "getChat":
		var chat tdRoomChat
		if kind != "chat" || json.Unmarshal(event, &chat) != nil || !chat.matches(c) ||
			chat.Video.Participants == nil || *chat.Video.Participants || r.issued {
			break
		}
		if r.groupID == 0 {
			r.basic = chat.Type.Type == "chatTypeBasicGroup"
			r.groupID = chat.Type.Super
			if r.basic {
				r.groupID = chat.Type.Basic
			}
			if r.groupID <= 0 || r.groupID >= 1<<53 || !r.sameTarget(chat) {
				break
			}
			s.requestGroup(c, response{"@type": "getOption", "name": "my_id"})
			return
		}
		if !r.authorised || !r.sameTarget(chat) {
			break
		}
		r.issued = true
		s.requestGroup(c, response{"@type": "createVideoChat", "chat_id": c.peer, "title": "",
			"start_date": 0, "is_rtmp_stream": false})
		return
	case "getOption":
		var me struct {
			ID int64 `json:"value,string"`
		}
		if kind != "optionValueInteger" || json.Unmarshal(event, &me) != nil || me.ID <= 0 || me.ID >= 1<<53 {
			break
		}
		r.user, g.self = me.ID, me.ID
		if r.basic {
			s.requestGroup(c, response{"@type": "getBasicGroup", "basic_group_id": r.groupID})
		} else {
			s.requestGroup(c, response{"@type": "getSupergroup", "supergroup_id": r.groupID})
		}
		return
	case "getBasicGroup", "getSupergroup":
		var rights tdRoomRights
		if json.Unmarshal(event, &rights) != nil || !r.permitted(rights, g.channel) {
			break
		}
		r.authorised = true
		g.generation++
		s.requestGroup(c, response{"@type": "getChat", "chat_id": c.peer})
		return
	case "createVideoChat":
		var id struct {
			ID   int32 `json:"id"`
			Code int   `json:"code"`
		}
		if json.Unmarshal(event, &id) != nil || kind != "groupCallId" || id.ID <= 0 {
			r.rejected = kind == "error" && id.Code >= 400 && id.Code < 500 && r.announced == 0
			break
		}
		r.created, c.id = true, id.ID
		if r.conflict || r.announced != 0 && r.announced != c.id {
			break
		}
		g.generation++
		s.requestGroup(c, response{"@type": "getChat", "chat_id": c.peer})
		return
	}
	s.releaseMedia("failed", false)
}
