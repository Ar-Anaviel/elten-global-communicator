package main

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.mau.fi/whatsmeow/proto/waE2E"
)

func pollField(text string, limit int) bool {
	return utf8.ValidString(text) && utf8.RuneCountInString(text) <= limit &&
		strings.TrimSpace(text) != "" && strings.IndexFunc(text, unicode.IsControl) < 0
}

func (req request) validPoll() bool {
	if req.Options == nil || req.Value == nil || !validID(req.Chat) || !pollField(req.Text, 255) ||
		req != (request{Op: "send_poll", Chat: req.Chat, Text: req.Text, Value: req.Value, Options: req.Options}) {
		return false
	}
	options := *req.Options
	if len(options) < 2 || len(options) > 12 {
		return false
	}
	for i, option := range options {
		if !pollField(option, 100) {
			return false
		}
		for _, other := range options[:i] {
			if strings.EqualFold(strings.TrimSpace(option), strings.TrimSpace(other)) {
				return false
			}
		}
	}
	return true
}

func pollSummary(poll *waE2E.PollCreationMessage) string {
	var b strings.Builder
	b.WriteString("Ankieta. ")
	b.WriteString(poll.GetName())
	for i, option := range poll.GetOptions() {
		if i >= 12 {
			break
		}
		fmt.Fprintf(&b, "\n%d. %s", i+1, option.GetOptionName())
	}
	return b.String()
}
