//go:build egk_voice

package main

import (
	"encoding/binary"
	"math"
	"testing"

	mc "github.com/purpshell/meowcaller"
	"github.com/purpshell/meowcaller/mlow"
	"go.mau.fi/whatsmeow/types"
)

func TestVoiceMeowRosterRequiresConfirmedConnectedMembers(t *testing.T) {
	peer := types.NewADJID("444", types.LIDDomain, 2)
	state := mc.GroupCallState{Participants: []mc.GroupCallParticipant{
		{JID: peer, State: "connected"},
		{JID: types.NewJID("555", types.HiddenUserServer), State: "invited"},
		{JID: types.NewJID("666", types.HiddenUserServer), State: "ringing"},
		{JID: types.NewJID("777", types.HiddenUserServer), State: "disconnected"},
	}}
	if connectedVoiceMembers(state) != nil {
		t.Fatal("unconfirmed roster")
	}
	state.TransactionID = 1
	if members := connectedVoiceMembers(state); len(members) != 1 || members[0].jid != peer.ToNonAD() {
		t.Fatal("wrong participants")
	}
	state.Participants = state.Participants[1:]
	if members := connectedVoiceMembers(state); members == nil || len(members) != 0 {
		t.Fatal("empty roster must clear the old list")
	}
	state.Participants = make([]mc.GroupCallParticipant, 257)
	if connectedVoiceMembers(state) != nil {
		t.Fatal("oversized roster")
	}
}

func TestVoiceLiveCodecRoundTrip(t *testing.T) {
	const tone = 470
	if mc.FrameSamples != voiceFrame || mc.SampleRate != 16000 {
		t.Fatal("incompatible audio format")
	}
	encoder, decoder := mlow.NewMlowEncoder(), mlow.NewMlowDecoder()
	var sender, receiver voicePCM
	defer sender.Close()
	defer receiver.Close()
	var energy, projection, quadrature float64
	n := 0
	for block := 0; block < 16; block++ {
		for packet := 0; packet < 3; packet++ {
			raw := make(documentBytes, pcmBytes)
			for i := 0; i < pcmBytes/2; i++ {
				at := (block*3+packet)*pcmBytes/2 + i
				wave := math.Sin(2 * math.Pi * tone * float64(at) / 48000)
				binary.LittleEndian.PutUint16(raw[2*i:], uint16(int16(9000*wave)))
			}
			sender.exchange(&raw)
		}
		samples, err := sender.ReadFrame()
		if err != nil || len(samples) != mc.FrameSamples {
			t.Fatal("capture")
		}
		encoded, err := encoder.Encode(samples)
		if err != nil || len(encoded) == 0 {
			t.Fatal("encode")
		}
		if err = receiver.WriteFrame(decoder.Decode(encoded)); err != nil {
			t.Fatal("decode")
		}
		for packet := 0; packet < 3; packet++ {
			raw := receiver.exchange(nil)
			if len(raw) != pcmBytes {
				t.Fatal("playout")
			}
			if block < 3 {
				continue // codec startup
			}
			for i := 0; i < len(raw); i += 2 {
				x := float64(int16(binary.LittleEndian.Uint16(raw[i:]))) / 32768
				phase := 2 * math.Pi * tone * float64(n) / 48000
				projection += x * math.Cos(phase)
				quadrature += x * math.Sin(phase)
				energy += x * x
				n++
			}
		}
	}
	if energy/float64(n) < 0.00001 || 2*(projection*projection+quadrature*quadrature) < 0.1*energy*float64(n) {
		t.Fatalf("synthetic tone lost: power %.6f, tone fraction %.6f", energy/float64(n), 2*(projection*projection+quadrature*quadrature)/(energy*float64(n)))
	}
}

func TestVoiceOutcome(t *testing.T) {
	for reason, want := range map[string]string{
		"rejected": "declined", "no_answer": "missed", "hangup": "ended",
		"media_ended": "failed", "server:synthetic": "failed", "failed": "failed",
	} {
		if got := voiceOutcome(reason); got != want {
			t.Errorf("%s: got %s, want %s", reason, got, want)
		}
	}
}
