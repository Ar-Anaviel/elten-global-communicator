// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"context"
	"encoding/json"
	"net/http"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-meta/pkg/messagix/dgw"
)

const rpEndpoint = "gateway.facebook.com/ws/rpsignaling"

// Use only the logged-in Messenger transport. Messagix 0.2612 constructs its
// own query; add the unified-stream option on this single upgrade request.
// A redirect must never carry session cookies or change the target.
type rpUpgrade struct {
	base  http.RoundTripper
	owner string
}

func (u rpUpgrade) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Scheme != "https" || req.URL.Host != "gateway.facebook.com" || req.URL.EscapedPath() != "/ws/rpsignaling" ||
		req.URL.User != nil || req.Method != http.MethodGet || req.Header.Get("Cookie") == "" ||
		req.Header.Get("Origin") != "https://www.facebook.com" || req.Header.Get("Upgrade") != "websocket" ||
		(req.Host != "" && req.Host != req.URL.Host) || u.base == nil {
		return nil, ErrAccount
	}
	q := req.URL.Query()
	if q.Get("x-dgw-uuid") != u.owner || !callNumericID(u.owner) || q.Get("x-dgw-appid") != webDGWAppID {
		return nil, ErrAccount
	}
	q.Set("x-dgw-app-useUnifiedStream", "true")
	clone := req.Clone(req.Context())
	clone.URL.RawQuery = q.Encode()
	return u.base.RoundTrip(clone)
}

type rpFeed struct {
	initial  *rpSignal
	incoming <-chan rpSignal
	transmit func(context.Context, []byte) error
	// The listener and the active job read this stream serially. Preserve
	// invitations to other rooms while waiting for one particular call.
	pending func(rpSignal) error
}

// An RP stream belongs to one login. A lost session cancels the consumer;
// a fresh socket must never inherit a pending join or replay old audio.
func (c *Core) runRPSignalling(ctx context.Context, owner string, serve func(context.Context, rpFeed) error) error {
	c.mu.Lock()
	cli, login := c.cli, c.connCtx
	c.mu.Unlock()
	if ctx.Err() != nil || login == nil || login.Err() != nil || cli == nil || serve == nil ||
		!c.Online() || !callNumericID(owner) || c.Owner() != owner {
		return ErrAccount
	}
	dial := cli.GetHTTP().GetWebsocketDialer()
	if dial == nil || dial.HTTPClient == nil || dial.HTTPClient.Transport == nil {
		return ErrPending
	}
	httpClient := *dial.HTTPClient
	httpClient.Transport = rpUpgrade{base: httpClient.Transport, owner: owner}
	httpClient.Jar = nil
	httpClient.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	dial.HTTPClient = &httpClient

	root, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(login, cancel)
	defer stop()
	valid := func() bool {
		return root.Err() == nil && !c.invalidated.Load() && c.client() == cli && c.Owner() == owner
	}
	streamReady := make(chan *dgw.PersistentStream, 1)
	incoming := make(chan rpSignal, 16)
	sock := dgw.NewSocket(dgw.SocketOptions{
		Origin: "https://www.facebook.com", WSURL: "wss://" + rpEndpoint,
		Facebook: true, LoggingID: true, AppStreamGroup: "group1", AppID: webDGWAppID,
		UserID: owner, DialOpts: *dial, Log: zerolog.Nop(),
		GetCookies: func() string {
			cookies := cli.GetCookies()
			if !valid() || cookies == nil || id64(cookies.GetUserID()) != owner {
				return ""
			}
			return cookies.String()
		},
		OnConnect: func(ctx context.Context, s *dgw.Socket, _ func(error)) error {
			if !valid() {
				return ErrAccount
			}
			stream, err := s.EstablishStream(ctx, dgw.StreamInit{
				LogName: "rpsignaling", Parameters: json.RawMessage("{}"),
				OnClose: func(dgw.EndOfDataReason) { cancel() },
				FrameHandler: func(_ context.Context, b []byte) error {
					if !valid() {
						return ErrAccount
					}
					frame, err := parseRPSignal(b)
					if err != nil {
						cancel()
						return errRPFrame
					}
					select {
					case incoming <- frame:
						return nil
					default:
						frame.erase()
						cancel()
						return errRPFrame
					}
				},
			})
			if err != nil {
				return ErrPending
			}
			streamReady <- stream
			return nil
		},
	})
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer cancel()
		_ = sock.Connect(root)
	}()
	defer func() {
		cancel()
		<-done
		for len(incoming) > 0 {
			frame := <-incoming
			frame.erase()
		}
	}()
	select {
	case <-root.Done():
		return ErrPending
	case <-time.After(12 * time.Second):
		return ErrPending
	case stream := <-streamReady:
		if !valid() {
			return ErrAccount
		}
		return serve(root, rpFeed{incoming: incoming, transmit: func(sendCtx context.Context, b []byte) error {
			if !valid() || len(b) == 0 || len(b) > maxRPFrame {
				return ErrAccount
			}
			timeout, stop := context.WithTimeout(sendCtx, 5*time.Second)
			defer stop()
			if stream.SendData(timeout, b) != nil {
				return ErrPending
			}
			return nil
		}})
	}
}
