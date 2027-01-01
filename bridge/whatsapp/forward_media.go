package main

import (
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
)

// Build a fresh envelope for an upload or forward. Only documents carry
// the original filename. Context is supplied explicitly by the caller.
func mediaEnvelope(file whatsmeow.UploadResponse, meta *mediaInfo, mime, text string, c *waE2E.ContextInfo) *waE2E.Message {
	out := &waE2E.Message{}
	var caption *string
	if text != "" {
		caption = &text
	}
	switch meta.Kind {
	case "document":
		out.DocumentMessage = &waE2E.DocumentMessage{
			FileName: new(meta.Name), Mimetype: &mime, Caption: caption, ContextInfo: c,
			URL: &file.URL, DirectPath: &file.DirectPath, FileSHA256: file.FileSHA256,
			FileEncSHA256: file.FileEncSHA256, MediaKey: file.MediaKey, FileLength: &file.FileLength,
		}
	case "audio", "voice":
		voice := meta.Kind == "voice"
		if voice {
			mime = "audio/ogg; codecs=opus"
		}
		out.AudioMessage = &waE2E.AudioMessage{
			PTT: &voice, Seconds: new(meta.Seconds), Mimetype: &mime, ContextInfo: c,
			URL: &file.URL, DirectPath: &file.DirectPath, FileSHA256: file.FileSHA256,
			FileEncSHA256: file.FileEncSHA256, MediaKey: file.MediaKey, FileLength: &file.FileLength,
		}
	case "photo":
		out.ImageMessage = &waE2E.ImageMessage{
			Mimetype: &mime, Caption: caption, ContextInfo: c,
			URL: &file.URL, DirectPath: &file.DirectPath, FileSHA256: file.FileSHA256,
			FileEncSHA256: file.FileEncSHA256, MediaKey: file.MediaKey, FileLength: &file.FileLength,
		}
	case "video", "animation":
		out.VideoMessage = &waE2E.VideoMessage{
			GifPlayback: new(meta.Kind == "animation"), Seconds: new(meta.Seconds), StreamingSidecar: file.StreamingSidecar,
			Mimetype: &mime, Caption: caption, ContextInfo: c,
			URL: &file.URL, DirectPath: &file.DirectPath, FileSHA256: file.FileSHA256,
			FileEncSHA256: file.FileEncSHA256, MediaKey: file.MediaKey, FileLength: &file.FileLength,
		}
	}
	return out
}
