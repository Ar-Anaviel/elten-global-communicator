// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestScheduleTargetOutsideInboxPage(t *testing.T) {
	c, _ := callFixture(t)
	c.store.PutThread(&threadRow{ID: "30", Type: table.GROUP_THREAD, Name: "Other", LastActivity: 12000})
	page, more := c.RowList(1)
	if !more || len(page) != 1 || page[0]["id"] != "30" {
		t.Fatal("unexpected first page")
	}
	c.reactions.pending = []pendingReaction{{thread: "30"}}
	target := c.store.GetThread("20")
	target.Name = ""
	for _, kind := range []table.ThreadType{table.ONE_TO_ONE, table.GROUP_THREAD, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP} {
		target.Type = kind
		c.store.PutThread(target)
		rows, _ := c.RowList(2)
		title, group := c.ScheduleTarget("10", "20")
		if title != "Anna" || len(rows) != 2 || title != rows[1]["title"] || group != rows[1]["group"] {
			t.Fatal(title, group)
		}
	}
	if len(c.reactions.pending) != 1 || c.store.GetThread("20").LastRead != 5000 {
		t.Fatal("lookup consumed inbox state")
	}
}

func TestScheduleTargetRejectsHiddenOrUnresolved(t *testing.T) {
	c, _ := callFixture(t)
	reject := func(owner, id string) {
		t.Helper()
		if name, group := c.ScheduleTarget(owner, id); name != "" || group {
			t.Fatal("unexpected target", id)
		}
	}
	reject("11", "20")
	reject("10", "90")
	reject("10", "020")
	reject("10", "999")
	target := c.store.GetThread("20")
	target.Folder = folderRequests
	c.store.PutThread(target)
	reject("10", "20")
	target.Folder, target.Name = folderInbox, "Unknown"
	c.store.PutThread(target)
	reject("10", "20")
	target.Name, target.FBKey, target.Type = "Anna", "35", table.GROUP_THREAD
	c.store.PutThread(target)
	reject("10", "20")
	target.Type, target.FBKey = table.ONE_TO_ONE, ""
	c.store.PutThread(target)
	c.store.EnsureParticipant("20", "45")
	reject("10", "20")
	c.store.RemoveParticipant("20", "45")
	if name, _ := c.ScheduleTarget("10", "20"); name != "Anna" {
		t.Fatal("valid owner and participant")
	}
	c.invalidated.Store(true)
	reject("10", "20")
}
