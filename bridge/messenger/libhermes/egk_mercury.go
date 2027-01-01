// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"strconv"
	"time"

	"github.com/google/go-querystring/query"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/util/random"
)

const mercuryURL = "https://www.facebook.com/ajax/mercury/upload.php?"

func uploadMercuryFile(ctx context.Context, cli *messagix.Client, owner string, thread int64, f *mediaFile) (int64, error) {
	if ctx.Err() != nil || owner == "" || thread <= 0 || !cli.IsAuthenticatedAndLoaded() || cli.GetEndpoint("media_upload") != mercuryURL {
		return 0, ErrAccount
	}
	h := cli.GetHTTP()
	form := h.NewHTTPQuery()
	if form.User != owner || form.FbDtsg == "" {
		return 0, ErrAccount
	}
	values, err := query.Values(form)
	if err != nil {
		return 0, ErrMedia
	}
	headers := h.BuildHeaders(true, false)
	headers.Set("Origin", cli.GetEndpoint("base_url"))
	headers.Set("Referer", cli.GetEndpoint("thread")+strconv.FormatInt(thread, 10)+"/")
	headers.Set("Priority", "u=1, i")
	headers.Set("Sec-Fetch-Dest", "empty")
	headers.Set("Sec-Fetch-Mode", "cors")
	headers.Set("Sec-Fetch-Site", "same-origin")
	return sendMercuryFile(ctx, h.GetHTTPClient(), headers, values.Encode(), f)
}

func sendMercuryFile(ctx context.Context, base *http.Client, headers http.Header, query string, f *mediaFile) (int64, error) {
	if ctx.Err() != nil || base == nil || base.Transport == nil || headers.Get("Cookie") == "" || query == "" {
		return 0, ErrAccount
	}
	var envelope bytes.Buffer
	writer := multipart.NewWriter(&envelope)
	if err := writer.SetBoundary("----WebKitFormBoundary" + random.String(16)); err != nil {
		return 0, ErrMedia
	}
	if f.ptt {
		if err := writer.WriteField("voice_clip", "true"); err != nil {
			return 0, ErrMedia
		}
	}
	part := make(textproto.MIMEHeader)
	part.Set("Content-Disposition", fmt.Sprintf("form-data; name=\"farr\"; filename=\"%s\"", f.filename))
	part.Set("Content-Type", f.mimeType)
	if _, err := writer.CreatePart(part); err != nil {
		return 0, ErrMedia
	}
	split := envelope.Len()
	if err := writer.Close(); err != nil {
		return 0, ErrMedia
	}
	body := io.MultiReader(bytes.NewReader(envelope.Bytes()[:split]), f.stream, bytes.NewReader(envelope.Bytes()[split:]))
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, mercuryURL+query, body)
	if err != nil {
		return 0, ErrMedia
	}
	req.ContentLength = int64(envelope.Len()) + f.stream.Size()
	req.Header = headers
	req.Header.Set("Content-Type", writer.FormDataContentType())
	client := *base
	client.Timeout = time.Hour
	client.Jar = nil
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	res, err := client.Do(req)
	if err != nil {
		return 0, ErrMedia
	}
	defer res.Body.Close()
	const maxReply = 1 << 20
	if res.StatusCode != http.StatusOK || res.ContentLength > maxReply {
		return 0, ErrMedia
	}
	raw, err := io.ReadAll(io.LimitReader(res.Body, maxReply+1))
	defer clear(raw)
	if err != nil || len(raw) > maxReply || ctx.Err() != nil {
		return 0, ErrMedia
	}
	return mercuryAttachmentID(raw, f.mercuryKind)
}

func mercuryAttachmentID(raw []byte, expected string) (int64, error) {
	var response types.MercuryUploadResponse
	if json.Unmarshal(bytes.TrimPrefix(raw, httpclient.AntiJSPrefix), &response) != nil {
		return 0, ErrMedia
	}
	return mercuryResponseID(&response, expected)
}

// Check the server's actual classification before submitting the send task.
// The generic GetFbId helper picks the first nonzero ID, masking ambiguity.
func mercuryResponseID(response *types.MercuryUploadResponse, expected string) (int64, error) {
	if response == nil || response.ErrorCode != 0 || response.Redirect != "" {
		return 0, ErrMedia
	}
	metadata := bytes.TrimSpace(response.Payload.Metadata)
	if len(metadata) == 0 {
		return 0, ErrMedia
	}
	var item types.FileMetadata
	switch metadata[0] {
	case '[':
		var values []types.FileMetadata
		if json.Unmarshal(metadata, &values) != nil || len(values) != 1 {
			return 0, ErrMedia
		}
		item = values[0]
	case '{':
		var values map[string]types.FileMetadata
		if json.Unmarshal(metadata, &values) != nil || len(values) != 1 {
			return 0, ErrMedia
		}
		item = values["0"]
	}
	id := item.GetFbId()
	if id <= 0 {
		return 0, ErrMedia
	}
	if expected != "" {
		var actual string
		for kind, value := range map[string]types.StringOrInt{
			kindVideo: item.VideoID, kindImage: item.ImageID, kindFile: item.FileID,
			kindGIF: item.GifID, kindAudio: item.AudioID,
		} {
			if value == 0 {
				continue
			}
			if actual != "" {
				return 0, ErrMedia
			}
			actual = kind
		}
		if actual != expected {
			return 0, ErrMediaKind
		}
	}
	return id, nil
}
