package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"egc.local/messenger/libhermes"
	"egc.local/sessionvault/voiceipc"
)

func (*mockInbox) HandleVoice(*voiceCommand) response { return failure("unsupported") }

const voiceTestPrefix = `{"op":"voice_call","account":"10","ticket":"0123456789abcdef0123456789abcdef","action":`

func TestVoiceCommandRequiresExactActionFields(t *testing.T) {
	id := strings.Repeat("b", 64)
	data := strings.Repeat("A", 2560)
	for _, suffix := range []string{
		`"dial","chat":"21"}`,
		`"dial_group","chat":"21","id":"` + id + `"}`,
		`"accept","chat":"21","id":"` + id + `"}`,
		`"decline","chat":"21","id":"` + id + `"}`,
		`"poll"}`, `"end"}`, `"audio"}`, `"audio","audio":"` + data + `"}`,
	} {
		req, ok := parse([]byte(voiceTestPrefix + suffix))
		if !ok || req.voice == nil || req.raw != nil || req.voice.Account != "10" {
			t.Fatal("lost valid command")
		}
		if r := (&server{}).handle(req, time.Now()); r["error"] != "offline" {
			t.Fatal("voice command without an inbox")
		}
	}
	for i, suffix := range []string{
		`"accept","chat":"21"}`, `"decline","chat":"21","id":null}`, `"accept","chat":"21","id":"bad"}`,
		`"dial","chat":"21","id":""}`, `"dial","chat":"10"}`, `"dial","chat":"021"}`,
		`"dial_video","chat":"21"}`, `"accept_video","chat":"21","id":"` + id + `"}`,
		`"cameras","value":true}`, `"camera","index":0,"camera_list":"` + id[:32] + `"}`,
		`"camera_result","camera_list":"` + id[:32] + `"}`, `"camera_cancel","camera_list":"` + id[:32] + `"}`,
		`"audio","index":-1}`,
		`"dial_group","chat":"21"}`, `"dial_group","chat":"10","id":"` + id + `"}`,
		`"dial_group","chat":"21","id":"bad"}`, `"dial_group","chat":"21","id":"` + id + `","audio":null}`,
		`"dial","chat":"9223372036854775808"}`, `"dial","chat":null}`, `"dial","chat":"21","audio":null}`,
		`"poll","chat":""}`, `"poll","id":"` + id + `"}`, `"camera"}`, `"poll","action":"audio"}`,
		`"end","Action":"dial"}`, `"end","extra":false}`, `"audio","audio":null}`, `"audio","audio":""}`,
		`"audio","audio":"` + data[:2556] + `"}`, `"audio","audio":"` + data + `AAAA"}`,
		`"audio","audio":"` + data[:2559] + `="}`, `"audio","audio":"!` + data[1:] + `"}`,
		`"audio","audio":"` + data + `","text":"ignored"}`,
	} {
		if _, ok := parse([]byte(voiceTestPrefix + suffix)); ok {
			t.Fatalf("accepted malformed command %d", i)
		}
	}
	for _, frame := range []string{
		strings.Replace(voiceTestPrefix, "012345", "Ab345", 1) + `"poll"}`,
		strings.Replace(voiceTestPrefix, `"10"`, `"0"`, 1) + `"poll"}`,
		strings.Replace(voiceTestPrefix, "voice_call", "send_voice", 1) + `"audio"}`,
		`{"op":"send","account":"10","audio":"test"}`,
	} {
		if _, ok := parse([]byte(frame)); ok {
			t.Fatal("accepted invalid account, ticket or cross-operation field")
		}
	}
}

func TestVoiceGroupDialLaneAndFailure(t *testing.T) {
	s := server{box: &voiceProbeInbox{}}
	defer s.close()
	dial := voiceTestPrefix + `"dial_group","chat":"21","id":"` + strings.Repeat("b", 64) + `"}`
	req, ok := parse([]byte(dial))
	if !ok || s.handle(req, time.Now())["voice_lane"] != true {
		t.Fatal("group voice lane not enabled")
	}
	reply := req.voice.reply("", -1, nil, libhermes.ErrGroupUnavailable)
	if reply["ticket"] != req.voice.Ticket || reply["state"] != "failed" || reply["reason"] != "group_unavailable" {
		t.Fatal("missing verification failure")
	}
}

type voiceProbeInbox struct {
	mockInbox
	input, output []byte
}

func (b *voiceProbeInbox) HandleVoice(q *voiceCommand) response {
	b.input = q.Audio
	b.output = bytes.Clone(q.Audio)
	return q.reply("connected", -1, b.output, nil)
}

func TestVoiceLaneIsBoundToOneMessengerCall(t *testing.T) {
	s := server{box: &voiceProbeInbox{}}
	dial := voiceTestPrefix + `"dial","chat":"21"}`
	req, ok := parse([]byte(dial))
	if !ok || s.handle(req, time.Now())["voice_lane"] != true {
		t.Fatal("voice lane not enabled")
	}
	poll := voiceTestPrefix + `"poll"}`
	for i, line := range []string{poll, dial, strings.Replace(poll, `"10"`, `"11"`, 1), strings.Replace(poll, "012345", "abcdef", 1), `{"op":"hello"}`, poll} {
		if i == 5 {
			s.close()
		}
		var output bytes.Buffer
		stream := s.channel.Split(strings.NewReader("~1:"+line+"\n"), &output)
		normal, err := io.ReadAll(stream)
		stream.Close()
		var reply response
		if err != nil || len(normal) > 0 || json.Unmarshal(output.Bytes(), &reply) != nil || reply["ok"] != (i == 0) {
			t.Fatalf("unexpected dispatch at %d", i)
		}
	}
}

func TestMuteRosterIsOnlyValidOnAudioFrames(t *testing.T) {
	for _, values := range []string{"[]", "[0,0]", "[null]", "[7]", "[-1]", "null", "[1.2]"} {
		if _, ok := parse([]byte(voiceTestPrefix + `"audio","muted":` + values + "}")); ok {
			t.Fatalf("invalid muted roster %s", values)
		}
	}
	if _, ok := parse([]byte(voiceTestPrefix + `"poll","muted":[1]}`)); ok {
		t.Fatal("muted list on poll")
	}
	req, ok := parse([]byte(voiceTestPrefix + `"audio","muted":[0,3]}`))
	if !ok || len(req.voice.Muted) != 2 || *req.voice.Muted[1] != 3 {
		t.Fatal("mute must work with a silent microphone")
	}
}

func TestVoiceRoundtripClearsBothBuffersAndSeparatesInboxCommands(t *testing.T) {
	sample := bytes.Repeat([]byte{0x71, 0x09}, voiceFrameBytes/2)
	frame := voiceTestPrefix + `"audio","audio":"` + base64.StdEncoding.EncodeToString(sample) + `"}`
	box := &voiceProbeInbox{}
	s := server{box: box}
	stream := strings.NewReader(frame + "\n" + `{"op":"snapshot","limit":40}` + "\n")
	var output bytes.Buffer
	s.serve(stream, &output)
	zero := make([]byte, len(sample))
	if box.closed != 1 || !bytes.Equal(box.input, zero) || !bytes.Equal(box.output, zero) {
		t.Fatal("PCM retained or inbox left open")
	}
	lines := bytes.Split(bytes.TrimSpace(output.Bytes()), []byte("\n"))
	var r struct {
		Ticket, State string
		Audio         []byte
		OK            bool
	}
	var next response
	if len(lines) != 2 || json.Unmarshal(lines[0], &r) != nil || !r.OK || r.Ticket != "0123456789abcdef0123456789abcdef" ||
		r.State != "connected" || !bytes.Equal(r.Audio, sample) || json.Unmarshal(lines[1], &next) != nil || next["length"] == nil {
		t.Fatal("invalid voice reply or interrupted inbox")
	}
	for _, partial := range []bool{false, true} {
		w := &mediaWriteProbe{partial: partial}
		pcm := bytes.Clone(sample)
		err := voiceipc.WriteMedia(w, response{"ok": true, "audio": pcm}, pcm)
		if partial && err != io.ErrShortWrite || !partial && err != nil || !bytes.Equal(pcm, zero) ||
			len(w.captured) == 0 || !bytes.Equal(w.captured, make([]byte, len(w.captured))) {
			t.Fatal("audio buffers survived output")
		}
	}
}

func TestVoiceReplyExposesOnlyApprovedState(t *testing.T) {
	q := voiceCommand{Ticket: "0123456789abcdef0123456789abcdef", Action: "audio"}
	for _, caseErr := range []struct {
		err  error
		code string
	}{
		{libhermes.ErrEncryption, "encryption"}, {libhermes.ErrPending, "busy"},
		{libhermes.ErrAccount, "unavailable"}, {errors.New("private detail"), "service"},
	} {
		pcm := bytes.Repeat([]byte{3}, voiceFrameBytes)
		r := q.reply("connected", -1, pcm, caseErr.err)
		if len(r) != 2 || r["ok"] != false || r["error"] != caseErr.code || !bytes.Equal(pcm, make([]byte, len(pcm))) {
			t.Fatal("private detail escaped")
		}
	}
	for _, state := range []string{"unknown", "ended", "dialling", "declined"} {
		pcm := bytes.Repeat([]byte{2}, voiceFrameBytes)
		r := q.reply(state, 20, pcm, nil)
		if r["error"] != "service" || !bytes.Equal(pcm, make([]byte, len(pcm))) {
			t.Fatal("audio outside a connected call")
		}
	}
	if q.reply("connected", 33, []byte{1}, nil)["ok"] != false || q.reply("connected", 33, nil, nil)["duration"] != nil ||
		q.reply("ended", 86401, nil, nil)["duration"] != nil || q.reply("ended", 33, nil, nil)["duration"] != 33 {
		t.Fatal("invalid PCM size or duration")
	}
	q.Action = "decline"
	if q.reply("connected", -1, nil, nil)["ok"] != false || q.reply("declined", -1, nil, nil)["ok"] != true {
		t.Fatal("decline acknowledged by a different action")
	}
}

func TestVoiceCapabilityMatchesMediaSupport(t *testing.T) {
	if (diagnostic()["voice_call"] == "pcm48") != libhermes.VoiceSupported() {
		t.Fatal("media support mismatch")
	}
	if !libhermes.VoiceSupported() {
		s := server{box: &personalInbox{}}
		if requestServer(t, &s, voiceTestPrefix+`"dial","chat":"20"}`)["error"] != "unsupported" {
			t.Fatal("unsupported transport accepted")
		}
	}
}

func TestVoiceStageAllowlist(t *testing.T) {
	q := voiceCommand{Ticket: "0123456789abcdef0123456789abcdef", Action: "poll"}
	for _, stage := range []string{"invitation", "offer", "join", "join_sent", "joined", "connected"} {
		for _, state := range []string{"connecting", "ended", "failed"} {
			r := q.stagedReply(state, -1, nil, stage, nil)
			if r["stage"] != stage || len(r) != 4 {
				t.Fatal("missing stage or unexpected diagnostics")
			}
		}
	}
	if q.stagedReply("failed", -1, nil, "private detail", nil)["stage"] != nil ||
		q.stagedReply("failed", -1, nil, "joined", libhermes.ErrEncryption)["stage"] != nil {
		t.Fatal("leaked stage or private error detail")
	}
	q.Action = "decline"
	if q.stagedReply("declined", -1, nil, "joined", nil)["stage"] != nil {
		t.Fatal("decline reported a join")
	}
}
