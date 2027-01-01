//go:build !egk_voice

package main

import "go.mau.fi/whatsmeow"

const voiceCodec = ""

func newVoiceEngine(_ *whatsmeow.Client) voiceBackend { return nil }
