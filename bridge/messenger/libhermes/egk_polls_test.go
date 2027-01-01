// SPDX-License-Identifier: AGPL-3.0-only
package libhermes

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestEGKPollDoesNotTruncateOrMergeOptions(t *testing.T) {
	options := []string{"Łódź", "Kraków", "Żory", "Opole", "Toruń", "Gdynia", "Lublin", "Konin", "Bytom", strings.Repeat("ą", 100)}
	if !ValidPoll(strings.Repeat("ą", 200), options) {
		t.Fatal("Unicode boundary")
	}
	for _, question := range []string{"", "\t", "test\x00", "\u200b", "one\ntwo", strings.Repeat("ą", 201)} {
		if ValidPoll(question, options) {
			t.Error("invalid question")
		}
	}
	for _, answers := range [][]string{nil, {"a"}, {"a", " "}, {"a", "\u2028"}, {"a", "x\x00"},
		{"Łódź", " łódź "}, {"a", strings.Repeat("ą", 101)}, append(slices.Clone(options), "x")} {
		if ValidPoll("?", answers) {
			t.Error("invalid answers")
		}
	}
}

func TestEGKPollRechecksGroupAndOwnerAfterSnapshot(t *testing.T) {
	c := rowFixture(t)
	c.cli = &messagix.Client{}
	group := threadRow{ID: "50", Type: table.GROUP_THREAD, Folder: folderInbox, Name: "Group", LastActivity: 7000}
	c.store.PutThread(&group)
	c.store.AddParticipant("50", "10", "", 0)
	c.store.AddParticipant("50", "20", "", 0)
	available := func() bool {
		rows, _ := c.RowList(40)
		for _, row := range rows {
			if row["id"] == "50" {
				return row["poll_chat"] == true && row["e2ee"] == false
			}
		}
		return false
	}
	if !available() {
		t.Fatal("missing eligible group")
	}
	calls := 0
	create := func(_ context.Context, chat, question string, options []string) error {
		calls++
		if chat != "50" || question != "Dokąd?" || !slices.Equal(options, []string{"Łódź", "Kraków"}) {
			t.Fatal("unexpected target or content")
		}
		return context.DeadlineExceeded
	}
	send := func(owner string) error {
		return c.sendPoll(t.Context(), owner, "50", "Dokąd?", []string{"Łódź", "Kraków"}, create)
	}
	if !errors.Is(send("10"), context.DeadlineExceeded) || calls != 1 {
		t.Fatal("poll must be submitted only once")
	}
	if !errors.Is(send("11"), ErrAccount) {
		t.Fatal("different account")
	}
	checkBlocked := func() {
		t.Helper()
		if available() || !errors.Is(send("10"), ErrAccount) || calls != 1 {
			t.Fatal("poll escaped group eligibility")
		}
	}
	for _, kind := range []table.ThreadType{table.ONE_TO_ONE, table.ENCRYPTED_OVER_WA_GROUP, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, table.MARKETPLACE} {
		c.store.SetThreadType("50", kind)
		checkBlocked()
	}
	for _, folder := range []string{folderE2EECutover, folderRequests, folderFilteredRequests, "spam"} {
		row := group
		row.Folder = folder
		c.store.PutThread(&row)
		checkBlocked()
	}
	group.FBKey = "60"
	c.store.PutThread(&group)
	checkBlocked()
	group.FBKey = ""
	c.store.PutThread(&group)
	c.handleThreadTables(&table.LSTable{LSChangeViewerStatus: []*table.LSChangeViewerStatus{
		{ThreadKey: 50, CannotReplyReason: "blocked"},
	}}, newChangeSet())
	checkBlocked()
	c.updatePollPermissions(&table.LSTable{LSUpdateOrInsertThread: []*table.LSUpdateOrInsertThread{
		{ThreadKey: 50, ThreadType: table.GROUP_THREAD},
	}})
	checkBlocked()
	c.updatePollPermissions(&table.LSTable{LSDeleteThenInsertThread: []*table.LSDeleteThenInsertThread{
		{ThreadKey: 50, ThreadType: table.GROUP_THREAD},
	}})
	if !available() {
		t.Fatal("fresh permissions did not restore poll eligibility")
	}
	c.store.RemoveParticipant("50", "10")
	checkBlocked()
	c.store.AddParticipant("50", "10", "", 0)
	c.store.RemoveParticipant("50", "20")
	checkBlocked()
	c.store.AddParticipant("50", "20", "", 0)
	c.store.Set(kvThreadMap+"50", "60")
	checkBlocked()
}

func TestEGKPollRejectsMissingAndFailedTaskResponses(t *testing.T) {
	if !pollTaskAccepted(&table.LSTable{}) {
		t.Fatal("successful task was rejected")
	}
	for _, reply := range []*table.LSTable{
		nil,
		{LSHandleFailedTask: []*table.LSHandleFailedTask{{}}},
		{LSIssueNewError: []*table.LSIssueNewError{{}}},
		{LSMarkOptimisticMessageFailed: []*table.LSMarkOptimisticMessageFailed{{}}},
	} {
		if pollTaskAccepted(reply) {
			t.Fatal("unconfirmed task reported as sent")
		}
	}
}
