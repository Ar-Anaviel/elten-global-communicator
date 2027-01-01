package sessionvault

import (
	"errors"
	"regexp"
)

var (
	ErrStorage     = errors.New("storage")
	profilePattern = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

func ValidProfile(profile string) bool {
	return profilePattern.MatchString(profile)
}

type Protection struct {
	keychain      string
	entropyPrefix string
	limit         int
}

func WhatsApp(limit int) Protection {
	return Protection{keychain: "EltenGlobalCommunicator.WhatsApp.v1", entropyPrefix: "EltenGlobalCommunicator/WhatsApp/1/", limit: limit}
}

func Messenger(limit int) Protection {
	return Protection{keychain: "EltenGlobalCommunicator.Messenger.v1", entropyPrefix: "EltenGlobalCommunicator/Messenger/1/", limit: limit}
}
