package main

import (
	"runtime/debug"
	"sync"

	"github.com/rs/zerolog"
	"go.mau.fi/libsignal/ecc"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/bloks"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/util/exhttp"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/util/keys"

	"egc.local/messenger/libhermes"
)

const mobilePlatform = types.MessengerLiteIOS

func newClient() *messagix.Client {
	return messagix.NewClient(&cookies.Cookies{Platform: mobilePlatform}, zerolog.Nop(), &messagix.Config{ClientSettings: exhttp.SensibleClientSettings})
}

func messengerVersion() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range info.Deps {
			if dep.Path == "go.mau.fi/mautrix-meta" && dep.Replace == nil {
				return dep.Version
			}
		}
	}
	return ""
}

func checkCrypto(client *messagix.Client) bool {
	identity := keys.NewKeyPair()
	defer clear(identity.Priv[:])
	preKey := identity.CreateSignedPreKey(1)
	defer clear(preKey.Priv[:])
	client.SetDevice(&store.Device{IdentityKey: identity, SignedPreKey: preKey})
	defer client.SetDevice(nil)
	wa, err := client.PrepareE2EEClient()
	if err != nil || wa == nil || wa.MessengerConfig == nil || wa.MessengerConfig.WebsocketURL == "" || wa.IsConnected() {
		return false
	}
	pub := ecc.NewDjbECPublicKey(*identity.Pub)
	signed := ecc.NewDjbECPublicKey(*preKey.Pub).Serialize()
	sig := *preKey.Signature
	if !ecc.VerifySignature(pub, signed, sig) {
		return false
	}
	sig[0] ^= 1
	return !ecc.VerifySignature(pub, signed, sig)
}

var diagnostic = sync.OnceValue(func() (result response) {
	defer func() {
		if recover() != nil {
			result = failure("binary")
		}
	}()
	version := messengerVersion()
	client := newClient()
	step := bloks.CredentialsStep(mobilePlatform)
	if version == "" || client.MessengerLite == nil || step.UserInputParams == nil || len(step.UserInputParams.Fields) != 2 ||
		step.UserInputParams.Fields[0].ID != "username" || step.UserInputParams.Fields[1].ID != "password" || !checkCrypto(client) {
		return failure("binary")
	}
	result = response{"ok": true, "protocol": 1, "library": "messagix", "version": version, "live": true, "e2ee": true, "call_thread": true}
	if libhermes.VoiceSupported() {
		result["voice_call"] = "pcm48"
		result["voice_group_dial"] = true
	}
	return result
})
