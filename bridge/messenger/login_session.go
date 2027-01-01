package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"github.com/google/uuid"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/mautrix-meta/pkg/messagix/useragent"
)

var errAuth = errors.New("invalid Messenger session")

type savedAuth struct {
	Version int                               `json:"version"`
	Session *types.NativeSession              `json:"session"`
	Cookies map[cookies.MetaCookieName]string `json:"cookies"`
}

func (a *savedAuth) valid() bool {
	n := a.Session
	if a.Version != 1 || n == nil || n.AppID != useragent.MessengerLiteIOSAppID || n.AccessToken == "" || len(n.AccessToken) > 16384 || n.DeviceID == uuid.Nil || n.FamilyDeviceID == uuid.Nil || len(a.Cookies) > 128 {
		return false
	}
	for k, v := range a.Cookies {
		c := http.Cookie{Name: string(k), Value: v}
		if len(c.Name) > 128 || len(v) > 16384 || c.Valid() != nil {
			return false
		}
	}
	for _, k := range cookies.FBRequiredCookies {
		if a.Cookies[k] == "" {
			return false
		}
	}
	return true
}

func marshalAuth(c *messagix.Client) ([]byte, error) {
	if c == nil || c.Platform != mobilePlatform || c.GetCookies().GetUserID() <= 0 {
		return nil, errAuth
	}
	a := savedAuth{1, c.MessengerLite.GetNativeSession(), c.GetCookies().GetAll()}
	if !a.valid() {
		return nil, errAuth
	}
	raw, err := json.Marshal(a)
	if err != nil || len(raw) > 256*1024 {
		clear(raw)
		return nil, errAuth
	}
	return raw, nil
}

func unmarshalAuth(raw []byte) (*messagix.Client, error) {
	if len(raw) == 0 || len(raw) > 256*1024 {
		return nil, errAuth
	}
	var a savedAuth
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if d.Decode(&a) != nil || d.Decode(new(any)) != io.EOF {
		return nil, errAuth
	}
	return a.client()
}

func (a *savedAuth) client() (*messagix.Client, error) {
	if !a.valid() {
		return nil, errAuth
	}
	c := newClient()
	c.GetCookies().UpdateValues(a.Cookies)
	if c.GetCookies().GetUserID() <= 0 {
		return nil, errAuth
	}
	c.MessengerLite.SetNativeSession(a.Session)
	return c, nil
}
