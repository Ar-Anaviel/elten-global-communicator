package main

import (
	"bytes"
	"testing"
	"time"
)

func TestCredentialBuffersAreWiped(t *testing.T) {
	req, valid := parse([]byte(`{"op":"credentials","username":"someone","password":"Ą \" \\ \u007a"}`))
	if !valid || req.password.consume() != `Ą " \ z` {
		t.Fatal("escaped password was not decoded")
	}
	if !bytes.Equal(req.password, make([]byte, len(req.password))) {
		t.Fatal("password was retained")
	}
	for _, line := range []string{
		`{"op":"credentials","username":"someone","password":"demo"}`,
		`{"op":"code","code":"012345"}`,
	} {
		req, valid := parse([]byte(line))
		if !valid {
			t.Fatal("valid test input rejected")
		}
		s := new(server)
		if s.handle(req, time.Now())["error"] != "offline" {
			t.Fatal("unexpected session")
		}
		for _, raw := range []secretField{req.code, req.password} {
			if !bytes.Equal(raw, make([]byte, len(raw))) {
				t.Fatal("credential retained on early return")
			}
		}
	}
}
