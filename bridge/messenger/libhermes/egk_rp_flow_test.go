// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"slices"
	"testing"
	"time"
)

func (m *rpTestMedia) changes() <-chan bool { return nil }

type rpTestMedia struct {
	end     chan struct{}
	prepare func()
	actions []int16
	stages  []rpStage
}

func (m *rpTestMedia) advance(s rpStage) { m.stages = append(m.stages, s) }

func (m *rpTestMedia) offer(_ context.Context, _, _ string, _ *rpSignal, _ *rpGroup) (rpAudioOffer, error) {
	if m.prepare != nil {
		m.prepare()
	}
	return rpTestOffer(), nil
}
func (m *rpTestMedia) update(_ context.Context, s *rpSignal) ([][]byte, error) {
	m.actions = append(m.actions, s.op)
	if s.op == 2 {
		return [][]byte{[]byte("wrapped")}, nil
	}
	return nil, nil
}
func (m *rpTestMedia) done() <-chan struct{} { return m.end }
func (m *rpTestMedia) finish(string, error)  {}
func (m *rpTestMedia) participant(*rpSignal) {}

func TestRPFlow(t *testing.T) {
	for _, scenario := range []string{"dial", "accept", "audio_for_video", "stale", "extra_peer", "cancel", "withdraw", "no_media"} {
		t.Run(scenario, func(t *testing.T) {
			c, event := callFixture(t)
			m := &rpTestMedia{end: make(chan struct{})}
			feed := make(chan rpSignal, 8)
			var sent []int16
			var invitation string
			if scenario == "accept" || scenario == "audio_for_video" || scenario == "stale" || scenario == "withdraw" {
				ring := rpTestRing(t)
				event.CallType = "voice"
				if scenario == "audio_for_video" {
					event.CallType = "video"
					ring.body[4] = int64(1)
				}
				c.SetCallHandler(func(e CallEvent) { invitation = e.ID })
				c.forwardCall(&event, time.Now())
				if !c.matchesCallKind("20", invitation, "accept", time.Now()) || c.matchesCallKind("20", invitation, "accept_video", time.Now()) {
					t.Fatal("only audio acceptance is supported")
				}
				mismatched := rpTestRing(t)
				if event.CallType == "voice" {
					mismatched.body[4] = int64(1)
				}
				if c.matchesInvitation("20", invitation, &mismatched, time.Now()) {
					t.Fatal("ring media type must match the original invitation")
				}
				feed <- ring
				if scenario == "stale" {
					m.prepare = func() {
						event.EventType, event.ParentID, event.ID = callEnded, event.ID, "end"
						c.forwardCall(&event, time.Now())
					}
				}
			}
			f := rpFeed{incoming: feed, transmit: func(_ context.Context, payload []byte) error {
				s, err := parseRPSignal(payload)
				if err != nil {
					t.Fatal(err)
				}
				sent = append(sent, s.op)
				if s.op != 1 {
					return nil
				}
				desc := s.body.fields(1).binary(1)
				tracks, _ := s.body.fields(13)[1].(rpMap)
				if bytes.Count(desc, []byte("\nm=")) != 1 || !bytes.Contains(desc, []byte("\nm=audio ")) || len(tracks) != 1 || tracks["audio"] == nil {
					t.Fatal("expected only the Opus track")
				}
				feed <- rpExample(t, rpFields{1: int32(0), 2: "ROOM:test", 3: s.head.text(3), 6: int32(200)}, rpFields{2: rpFields{}})
				if scenario == "withdraw" {
					event.EventType, event.ParentID, event.ID = callEnded, event.ID, "end"
					c.forwardCall(&event, time.Now())
					return nil
				}
				if scenario == "cancel" {
					close(m.end)
					return nil
				}
				feed <- rpExample(t, rpFields{1: int32(5), 2: "ROOM:another", 3: "7"}, rpFields{10: rpFields{}})
				people := rpMap{"10": rpFields{}, "20": rpFields{}}
				if scenario == "extra_peer" {
					people["99"] = rpFields{}
				}
				feed <- rpExample(t, rpFields{1: int32(6), 2: "ROOM:test", 3: "4"}, rpFields{11: rpFields{1: int64(1), 2: people}})
				feed <- rpExample(t, rpFields{1: int32(5), 2: "ROOM:test", 3: "5"}, rpFields{10: rpFields{}})
				return nil
			}}
			if scenario == "no_media" {
				if err := c.exchangeRPVoice(t.Context(), f, "10", "20", "", "", nil); err != ErrEncryption {
					t.Fatal("missing secure media")
				}
				return
			}
			ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
			defer cancel()
			err := c.exchangeRPVoice(ctx, f, "10", "20", invitation, "", m)
			expected := []int16{1, 14, 17, 12, 0}
			expectedMedia := []int16{2, 11}
			expectedStages := []rpStage{rpOffer, rpJoin, rpJoinSent, rpJoined}
			var want error
			switch scenario {
			case "accept", "audio_for_video":
				expected = append([]int16{9}, expected...)
			case "stale":
				expected, expectedMedia, expectedStages = []int16{9}, nil, []rpStage{rpOffer}
			case "extra_peer":
				expected, expectedMedia, want = []int16{1, 14, 17, 5}, []int16{2}, ErrAccount
			case "cancel":
				expected, expectedMedia = []int16{1, 5}, nil
				expectedStages = expectedStages[:3]
			case "withdraw":
				expected, expectedMedia = []int16{9, 1, 5}, nil
				expectedStages = expectedStages[:3]
			}
			if err != want || !slices.Equal(sent, expected) || !slices.Equal(m.actions, expectedMedia) || !slices.Equal(m.stages, expectedStages) {
				t.Fatalf("err %v, sent %v, media %v, stages %v", err, sent, m.actions, m.stages)
			}
		})
	}
}
