package transfer

import (
	"mime"
	"strings"
)

// VideoExtension is for native video messages, never generic documents.
// Never turn an arbitrary MIME subtype into a system file association.
var videoExtensions = map[string]string{
	"video/mp4": ".mp4", "video/quicktime": ".mov", "video/x-quicktime": ".mov",
	"video/3gpp": ".3gp", "video/3gp": ".3gp", "video/3gpp2": ".3g2",
	"video/3g2": ".3g2", "video/x-m4v": ".m4v", "video/m4v": ".m4v",
	"video/webm": ".webm", "video/x-matroska": ".mkv", "video/matroska": ".mkv",
	"video/x-msvideo": ".avi", "video/avi": ".avi", "video/x-ms-wmv": ".wmv",
	"video/mpeg": ".mpeg", "video/mp2t": ".ts", "video/ogg": ".ogv",
	"video/x-flv": ".flv",
}

func VideoExtension(contentType string) string {
	typ, _, err := mime.ParseMediaType(contentType)
	if err != nil || !strings.HasPrefix(typ, "video/") || strings.Contains(typ, "*") {
		return ""
	}
	if ext, ok := videoExtensions[typ]; ok {
		return ext
	}
	return ".video"
}

func IsVideoExtension(ext string) bool {
	ext = strings.ToLower(ext)
	if ext == ".video" || ext == ".mpg" {
		return true
	}
	for _, mapped := range videoExtensions {
		if ext == mapped {
			return true
		}
	}
	return false
}
