package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"io"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

type approvalInbox struct {
	mockInbox
	link  testInboxConnection
	sends int
}

func (b *approvalInbox) Handle(ctx context.Context, raw []byte) response {
	var q inboxCommand
	if json.Unmarshal(raw, &q) != nil {
		return failure("format")
	}
	return withConnection(ctx, &b.link, &q, time.Now(), func() error { return nil }, func() response {
		b.sends++
		return response{"ok": true, "id": "sent"}
	})
}

func TestSendApprovalPipe(t *testing.T) {
	for _, scenario := range []string{"ready", "continue", "cancel", "nonce", "eof", "partial", "timeout", "owner", "shutdown", "transport"} {
		t.Run(scenario, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				input, toServer := io.Pipe()
				fromServer, output := io.Pipe()
				defer toServer.Close()
				defer fromServer.Close()
				b := &approvalInbox{}
				b.link.owner = "10"
				b.link.wait = func(context.Context, string, string, string) error { return nil }
				if scenario != "ready" {
					b.link.recheck = func(context.Context) bool { return scenario != "transport" }
				}
				s := server{box: b}
				done := make(chan struct{})
				go func() {
					defer close(done)
					defer output.Close()
					defer input.Close()
					s.serve(input, output)
				}()
				enc, dec := json.NewEncoder(toServer), json.NewDecoder(fromServer)
				send := func(v response) {
					t.Helper()
					if err := enc.Encode(v); err != nil {
						t.Fatal(err)
					}
				}
				read := func() response {
					t.Helper()
					var out response
					if err := dec.Decode(&out); err != nil {
						t.Fatal(err)
					}
					return out
				}
				send(response{"op": "send", "account": "10", "chat": "20", "text": "test"})
				wantReason, wantSends := "send_wait", 0
				if scenario == "ready" {
					wantSends = 1
				} else {
					frame := read()
					nonce, _ := frame["nonce"].(string)
					if _, err := hex.DecodeString(nonce); err != nil || len(nonce) != 32 || strings.ToLower(nonce) != nonce ||
						frame["event"] != "send_ready" || len(frame) != 2 || b.sends != 0 {
						t.Fatal("bad approval event", frame)
					}
					ack := response{"op": "continue_send", "nonce": nonce}
					switch scenario {
					case "continue":
						wantSends = 1
					case "cancel":
						ack["op"] = "cancel_send"
					case "nonce":
						ack["nonce"] = "wrong"
					case "eof":
						toServer.Close()
					case "partial":
						raw, _ := json.Marshal(ack)
						if _, err := toServer.Write(raw); err != nil {
							t.Fatal(err)
						}
						toServer.Close()
					case "timeout":
						time.Sleep(3 * time.Second)
					case "owner":
						b.link.owner = "11"
						wantReason = "unavailable"
					case "shutdown":
						b.link.ended = true
						wantReason = "expired"
					case "transport":
						wantReason = "unavailable"
					}
					if scenario != "timeout" && scenario != "eof" && scenario != "partial" {
						send(ack)
					}
				}
				reply := read()
				if wantSends == 1 && reply["ok"] != true || wantSends == 0 && reply["error"] != wantReason {
					t.Fatal("unexpected response", reply)
				}
				switch scenario {
				case "nonce", "timeout", "eof", "partial":
					// No second scanner can consume a stale confirmation.
				default:
					send(response{"op": "close"})
					if read()["ok"] != true {
						t.Fatal("out of sync")
					}
				}
				<-done
				if b.sends != wantSends || b.closed != 1 {
					t.Fatal("wrong send or close count", b.sends, b.closed)
				}
			})
		})
	}
}

func TestSendApprovalRejectsUnpromptedOrMalformedInput(t *testing.T) {
	nonce := strings.Repeat("a", 32)
	valid := `{"nonce":"` + nonce + `","op":"continue_send"}`
	if _, ok := parse([]byte(valid)); ok {
		t.Fatal("accepted unsolicited confirmation")
	}
	if approved, keep := parseSendApproval([]byte(valid), nonce); !approved || !keep {
		t.Fatal("confirmation refused")
	}
	for _, line := range []string{
		`{}`, `[]`, `{"op":"continue_send"}`, valid + `{}`,
		strings.Replace(valid, "\"nonce\"", "\"key\"", 1),
		strings.Replace(valid, "continue_send", "close", 1),
		strings.Replace(valid, "}", `,"op":"continue_send"}`, 1),
		strings.Replace(valid, "}", `,"extra":false}`, 1),
	} {
		if allow, keep := parseSendApproval([]byte(line), nonce); allow || keep {
			t.Fatal("accepted invalid approval", line)
		}
	}
	c := testInboxConnection{owner: "10", wait: func(context.Context, string, string, string) error { return nil }, recheck: func(context.Context) bool { return true }}
	got := withConnection(t.Context(), &c, &inboxCommand{Op: "send", Account: "10", Chat: "20"}, time.Now(), func() error { return nil }, func() response {
		t.Fatal("dispatched without caller")
		return nil
	})
	if got["error"] != "send_wait" {
		t.Fatal(got)
	}
}
