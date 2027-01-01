package main

import (
	"context"
	"net/http"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
)

type loginTransport struct{ base http.RoundTripper }
type cancelLoginKey struct{}

func (t loginTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	u := req.URL
	if u.Scheme != "https" || u.User != nil || u.Host != "graph.facebook.com" || req.Host != "" && req.Host != u.Host || u.Opaque != "" || u.RawPath != "" || u.Fragment != "" {
		return nil, httpclient.ErrChallengeRequired
	}
	allowed := req.Method == http.MethodPost && (u.Path == "/graphql" || u.Path == "/auth/create_session_for_app") ||
		req.Method == http.MethodGet && u.Path == "/pwd_key_fetch"
	if !allowed {
		return nil, httpclient.ErrChallengeRequired
	}
	res, err := t.base.RoundTrip(req)
	if cancel, ok := req.Context().Value(cancelLoginKey{}).(context.CancelCauseFunc); ok {
		switch {
		case err != nil:
			cancel(err)
		case res.StatusCode == http.StatusTooManyRequests:
			cancel(httpclient.ErrRateLimited)
		case res.StatusCode >= 500:
			cancel(httpclient.ErrUnexpectedError)
		}
	}
	return res, err
}

func mobileLoginClient(transport http.RoundTripper) *messagix.Client {
	c := newClient()
	client := c.GetHTTP().GetHTTPClient()
	if transport == nil {
		transport = client.Transport
	}
	client.Transport = loginTransport{base: transport}
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return httpclient.ErrCheckpointRequired }
	return c
}
