# Historical Windows x64 Telegram source materials

This is an incomplete reconstruction for EGK 0.6.40 build 70. Read `profile.json` for the precise revision, original NTgCalls DLL digest and outstanding work. Do not distribute this trial as complete corresponding source.

The Go helper and its build notes come from the historical checkout. The original Windows x64 DLL digest is set in `bridge/telegram/ntg_abi_windows_amd64.go`. See `bridge/BUILDING.md`, `licenses/gpl3.txt`, `licenses/lgpl-3.txt` and `licenses/windows-x64/ntgcalls-notices.txt`. Third-party code retains its own terms. This archive grants no rights to the EGK Ruby application.

For the standalone Go helper use Go 1.27.5 in a fresh PowerShell session from the extracted archive root. The bundled local proxy serves the two required Go modules. No client credentials are needed.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$env:GOPROXY = ([Uri](Resolve-Path -LiteralPath go-proxy).ProviderPath).AbsoluteUri
$env:GOTOOLCHAIN = 'local'
$env:GOWORK = 'off'
$env:GOENV = 'off'
$env:CGO_ENABLED = '0'
$env:GOOS = 'windows'
$env:GOARCH = 'amd64'
Set-Location -LiteralPath bridge/telegram
go mod download
go mod verify
go build -mod=readonly -buildvcs=false -trimpath -ldflags '-s -w' -o ../../egc-telegram.exe .
```

The included upstream NTgCalls, FFmpeg, Opus and Boost source archives are reference inputs. The historical vendor DLL used a different video configuration from the later external Cisco adapter. Substituting that adapter does not reproduce the historical build.
