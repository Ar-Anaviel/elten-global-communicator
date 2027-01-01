package main

import (
	"encoding/json"
	"errors"
)

// Keep credentials in an owned, mutable buffer until Messagix requires a
// string. Never mutate Go strings or assume we own the library's copies.
type secretField []byte

func (s *secretField) UnmarshalJSON(raw []byte) error {
	if len(raw) < 3 || raw[0] != '"' || raw[len(raw)-1] != '"' {
		return errors.New("invalid secret")
	}
	clear(*s)
	*s = append((*s)[:0], raw...)
	return nil
}

func (s secretField) consume() string {
	defer clear(s)
	var value string
	if json.Unmarshal(s, &value) != nil {
		return ""
	}
	return value
}

func (r request) clearCredentials() {
	clear(r.password)
	clear(r.code)
}
