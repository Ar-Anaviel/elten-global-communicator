package main

import (
	"testing"
	"time"
)

func TestCallWriteDoesNotBlockSessionCleanup(t *testing.T) {
	s, err := newSession()
	if err != nil {
		t.Fatal(err)
	}
	started, resume := make(chan struct{}), make(chan struct{})
	var frames []response
	s.calls.setWriter(func(event response) error {
		close(started)
		<-resume
		frames = append(frames, event)
		return nil
	})
	go func() {
		s.calls.mu.Lock()
		defer s.calls.mu.Unlock()
		s.signalCall(&incomingCall{id: "synthetic"}, "incoming", time.Now())
	}()
	<-started
	finished := make(chan bool, 1)
	go func() { finished <- s.close() }()
	select {
	case <-s.ctx.Done():
	case <-time.After(5 * time.Second):
		t.Error("a blocked event held the call lock during shutdown")
	}
	select {
	case <-finished:
		close(resume)
		t.Fatal("the terminal reply could overtake the call event")
	default:
	}
	close(resume)
	select {
	case ok := <-finished:
		if !ok || len(frames) != 1 || frames[0]["event"] != "call" || frames[0]["id"] != "synthetic" {
			t.Fatal("event was lost or repeated on close")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("session did not close after the reader resumed")
	}
}
