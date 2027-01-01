# EGK bridge sources

This archive contains the editable Go sources, tests, module pins and the voice build script for the helpers shipped with Elten Global Communicator. Extract it into an empty directory. Keep the directory layout. The working directory for the commands below is the root containing both `bridge` and `tools`.

## Voice calls

The helpers support audio-only calls. They do not download external video codecs, access a camera or open a video display. Video attachments in messages are independent of calls. Telegram still uses the platform-specific NTgCalls 3.0.7 library for voice. The Windows DLLs retain an unused interface to OpenH264. The vendor libraries for Linux and macOS contain video components. Keep the notices for the actual native libraries in `bin/<target>/telegram/licenses/`.

## Licence scope

Copyright 2026 Ar-Anaviel and the respective upstream contributors. The EGK changes in this distribution are dated 31 December 2026. You can redistribute and modify the EGK code in this archive under these terms.

- The WhatsApp and Telegram helper code, the shared session vault module and the build adaptations in `tools` are distributed under GNU GPL version 3. The copy of the GPL is in `licenses/gpl3.txt` alongside the archive. The Whatsmeow additions marked MPL-2.0 remain under that licence. See `licenses/go-mpl-2.0.txt`.
- The Messenger helper and adapted LibHermes are distributed under GNU AGPL version 3. The licence text is in `bridge/messenger/libhermes/LICENSE`. GPLv3 section 13 permits combining the shared GPL code with this module.
- Third-party files retain their own notices and terms. See the accompanying `licenses/go-notices.txt`, `licenses/go-third-party.txt`, `licenses/messenger-notices.txt` and the platform notices in the installer. No warranty is offered, to the extent permitted by law. These grants cover the bridge sources in this archive only.

LibHermes incorporates the Hermes 2.0.2 changes from https://github.com/gklka/Hermes/tree/7b6ed3c227adf3c387a9bd73c2dafb3cb5e7aeb6/LibHermes with EGK adaptations for storage, messaging, privacy and calls. The voice script makes local, checksum-verified copies of the pinned Whatsmeow and Meowcaller releases and applies the EGK changes to those copies. All other Go library sources are available at the exact versions in each module's go.mod and go.sum through https://proxy.golang.org/ or their upstream repositories. The commands below fetch and verify them, including the module replacements. Use the same versions when rebuilding.

## Building from the archive

Install Go 1.27.5 from https://go.dev/dl/ and Ruby 4.0 with JSON. These commands use PowerShell 7. Start in the extracted directory. Use one of windows/amd64, windows/arm64, darwin/arm64, linux/amd64 or linux/arm64. The result is a separate set of executables for the chosen target. Do not copy modified binaries over a signed installation.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$env:GOOS = 'linux'
$env:GOARCH = 'amd64'
$env:CGO_ENABLED = '0'
$env:GOWORK = 'off'
$env:GOTOOLCHAIN = 'local'
$env:GOMODCACHE = go env GOMODCACHE
$ext = if ($env:GOOS -eq 'windows') { '.exe' } else { '' }
$root = (Get-Location).Path
$out = Join-Path $root 'tmp/voice'
foreach ($module in 'sessionvault','whatsapp','messenger','telegram') {
  go -C "bridge/$module" mod download
  go -C "bridge/$module" mod verify
}
ruby tools/voice_overlay.rb $out
$voice = @("-modfile=$out/voice.mod", "-overlay=$out/overlay.json", '-tags', 'egk_voice')
foreach ($module in 'whatsapp','messenger','telegram') {
  $extra = if ($module -eq 'whatsapp') { $voice } else { @() }
  go -C "bridge/$module" build @extra -mod=readonly -buildvcs=false -trimpath -ldflags '-s -w' -o "$root/egc-$module$ext" .
}
```

For Telegram, read `bridge/telegram/BUILDING.md` for the native libraries, their exact sources and relinking instructions. The helpers communicate with the client through standard input and output. A standalone diagnostic needs only one JSON line, `{"op":"hello"}`, followed by end of input. It requires no user credentials or call. Use native test binaries only on a matching system.

While a WhatsApp or Messenger call is active, a successful dial or accept can advertise `voice_lane`. Only then may the caller prefix an audio, poll or end request with `~<sequence>:` on the same input pipe. The second inherited output pipe is reserved for these JSON replies with matching sequence numbers. Account and call ticket must match the binding. Keep both pipes private and do not redirect them to logs.

The licence texts can also be consulted at https://spdx.org/licenses/GPL-3.0-only.html and https://spdx.org/licenses/AGPL-3.0-only.html.
