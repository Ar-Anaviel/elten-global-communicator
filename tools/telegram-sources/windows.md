# Rebuilding the EGK Telegram helper for Windows

These are optional developer materials. Elten installs ready-to-run helpers. Users do not need a compiler or any of the steps below.

`profile.json` identifies the Windows targets, build numbers, binary pins and any outstanding work. Trial archives are incomplete. EGK assembles this ZIP on request from signed package inputs and verified upstream downloads. ZIP timestamps may vary. Check the extracted files against `SHA256SUMS`. For an independent copy of the archive, authenticate it separately before opening it.

The Go helper is covered by GNU GPL v3. NTgCalls and the included NTgCalls patch use GNU LGPL v3. The installer calls the LGPL text `ntgcalls.txt`. This archive calls it `licenses/lgpl-3.txt`. The OpenH264 headers have their own notice in `licenses/openh264-headers.txt`. The Cisco binary terms in `licenses/openh264.txt` are provided for reference only. The audio bridge does not require the binary. Other components retain their own terms. See `licenses`, the upstream archives and the bridge build guides. These instructions cover the Windows audio bridge build only and take precedence over the generic examples in those guides. No licence to the EGK Ruby application is granted here.

## Development environment

Use an x64 Windows build host. For each target extract a fresh copy to a private, short directory such as `D:\egk64` or `D:\egkarm`, outside Elten. Enable long path support in your development environment if needed. Avoid spaces and shell metacharacters. The following commands assume the archive root is the current directory and use a separate directory `D:\deps` for explicitly obtained tools and SDK inputs.

Use PowerShell 7.4 or newer, Git for Windows with Git Bash, Windows bsdtar, Go 1.27.5, CMake 4.5.2, Ninja 1.13.2, LLVM 23.1.7 with clang-cl, lld-link and the LLVM library tools, the MSVC 14.53 static CRT toolchain with dumpbin, and the Windows 10.0.26100 SDK. Use a matching Visual Studio developer shell targeting `x64` or `arm64`. Put that LLVM directory first on PATH. The Git command must resolve to the standard Git for Windows `cmd\git.exe` or `bin\git.exe`.

Before assembling the SDK, obtain the following dependencies independently. Keep the upstream notices. No browser, Telegram account, Elten credentials, camera or microphone is used in the build.

1. Download the matching WebRTC SDK from [https://github.com/pytgcalls/webrtc-build/releases/tag/m157.8103.4.1](https://github.com/pytgcalls/webrtc-build/releases/tag/m157.8103.4.1). Save `webrtc.windows_x86_64.zip` as `webrtc-x64.zip` or `webrtc.windows_arm64.zip` as `webrtc-arm64.zip` under `D:\deps`. The internal builder version can read 157.8103.4.0. The source revision is [https://webrtc.googlesource.com/src/+/95554e4a0c5c343fdc989387d9d0ce18e2a2294b/](https://webrtc.googlesource.com/src/+/95554e4a0c5c343fdc989387d9d0ce18e2a2294b/). Build scripts are at [https://github.com/pytgcalls/webrtc-build/tree/68ad3945e8fb9c66c0ab28d353243b8e19a8a629](https://github.com/pytgcalls/webrtc-build/tree/68ad3945e8fb9c66c0ab28d353243b8e19a8a629).
2. Obtain the Chromium libc++ Git repository at [https://chromium.googlesource.com/external/github.com/llvm/llvm-project/libcxx.git](https://chromium.googlesource.com/external/github.com/llvm/llvm-project/libcxx.git) in `D:\deps\libcxx`, including commit `97b436da4c33663581d394f4ee0a5977fc38c2f4`. Its two Chromium configuration headers are already supplied from [https://chromium.googlesource.com/chromium/src/buildtools.git/+/61df5d8b18e317ea9fbf5e55d86e865388200fca/third_party/libc++/](https://chromium.googlesource.com/chromium/src/buildtools.git/+/61df5d8b18e317ea9fbf5e55d86e865388200fca/third_party/libc++/).
3. For x64 only, get `boost.windows-x86_64.zip` from [https://github.com/pytgcalls/boost/releases/tag/v1.92.1](https://github.com/pytgcalls/boost/releases/tag/v1.92.1) and save it as `D:\deps\boost-x64.zip`. For ARM64 the included Boost 1.92.0 sources are compiled locally.
4. Extract `make.exe` from the MSYS2 x86_64 make package 4.4.1-3 and `pkg-config.exe` and `msys-pkgconf-8.dll` from pkgconf 3.0.11-1 to `D:\deps`. If packaged under `pkgconf.exe`, copy that executable to `pkg-config.exe`. Use the MSYS packages from [https://repo.msys2.org/msys/x86_64/](https://repo.msys2.org/msys/x86_64/). The prepared tools must match the digests in `prepare.ps1`.

## Native libraries

After obtaining the listed dependencies, work offline in an isolated shell. Set `$arch` to the target, matching `VSCMD_ARG_TGT_ARCH`. Run each preparation once in a clean tree. These scripts stop if pinned files differ.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$arch = 'x64' # or 'arm64'
pwsh -NoProfile -File ./prepare.ps1 -VerifyOnly
pwsh -NoProfile -File ./prepare.ps1 -Arch $arch -Dependencies D:\deps
if ($arch -eq 'arm64') {
    pwsh -NoProfile -File ./boost-work/build-boost.ps1
}
pwsh -NoProfile -File ./media-work/Build-ExternalMedia.ps1 -Arch $arch -Part All -Jobs 1
pwsh -NoProfile -File ./bridge/telegram/build_ntgcalls_arm64.ps1 -Arch $arch -Archive ./upstream/ntgcalls-3.0.7.zip -Workspace ./native -Sdk ./sdk -MediaSdk "./sdk-$arch" -Jobs 1
$dll = (Resolve-Path -LiteralPath './native/ntgcalls-6cbf3c5404e00f72dcefb85c6b8fb856f7078557/shared-output/lib/ntgcalls.dll').ProviderPath
$pin = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToLowerInvariant()
```

The included FFmpeg 9.0.3 and Opus 1.6.1 source distributions build static libraries. FFmpeg has an H.264 stream parser, demuxer and bitstream filter. The recipe disables internal AVC and HEVC decoders. NTgCalls 3.0.7 receives the included adapter patch. The included OpenH264 headers are from [https://github.com/cisco/openh264/tree/1bca62311e447fd9c39fc93de2c4b96cd5ce971c](https://github.com/cisco/openh264/tree/1bca62311e447fd9c39fc93de2c4b96cd5ce971c). No Cisco runtime is included or required for compilation. The audio-only helper never registers a codec with the DLL. The E2E schema is from [https://github.com/tdlib/td/tree/6a46f51bdf5e5052ddae26b61cdf9d4864238442](https://github.com/tdlib/td/tree/6a46f51bdf5e5052ddae26b61cdf9d4864238442).

To relink with a change, edit the extracted dependency sources after preparation, before compiling. To modify NTgCalls itself, adapt the included patch or the prepared tree and rebuild the CMake target. Keep the compatible C ABI. Compute the hash again after rebuilding. Native output may differ with compiler and environment.

## Go helper and checks

Build the Go helper independently from `bridge/telegram`. The proxy included in this archive holds the Go module sources, version metadata and module files. The Go checksums are pinned in `go.sum`.

For an architecture with a literal `const ntgDLLHash` in its `ntg_windows_amd64.go` or `ntg_windows_arm64.go`, replace the literal in your private working copy with your reviewed DLL digest before building. For a string variable the linker flag below sets the pin. Keep all integrity checks enabled.

```powershell
$env:GOPROXY = ([Uri](Resolve-Path -LiteralPath go-proxy).ProviderPath).AbsoluteUri
$env:GOTOOLCHAIN = 'local'
$env:GOWORK = 'off'
$env:GOENV = 'off'
$env:CGO_ENABLED = '0'
$env:GOOS = 'windows'
$env:GOARCH = if ($arch -eq 'x64') { 'amd64' } else { 'arm64' }
$output = (New-Item -ItemType Directory -Path "./out-$arch").FullName
Copy-Item -LiteralPath $dll -Destination $output
Set-Location -LiteralPath bridge/telegram
go mod download
go mod verify
go build -mod=readonly -buildvcs=false -trimpath -ldflags "-s -w -X main.ntgDLLHash=$pin" -o "$output/egc-telegram.exe" .
go test -mod=readonly -c -ldflags "-X egc.local/telegram.ntgDLLHash=$pin" -o "$output/telegram.test.exe" .
```

On the matching target, place a trusted native TDLib build and its dependencies alongside the resulting executable as described in `bridge/telegram/BUILDING.md`. The hashes in `profile.json` identify EGK's packaged versions. TDLib is loaded separately. This source kit covers the Go bridge and the Windows NTgCalls adaptations. It does not contain a TDLib build or a complete WebRTC checkout.

Keep your modified binaries in their own directory outside Elten and outside all real accounts and databases. On a machine with the matching architecture, open a fresh PowerShell in the output directory (`out-x64` or `out-arm64`). Check the libraries against the intended build before running these offline tests.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$output = (Get-Location).ProviderPath
$env:EGC_TEST_TDJSON_DIR = $output
$env:EGC_TEST_NTG_PROTOCOL_DIR = $output
& "$output/telegram.test.exe" '-test.v' '-test.run' '^(TestTDJSONVersionOffline|TestNTGPlatformABI|TestNTGProtocolOffline)$'
'{"op":"hello"}' | & "$output/egc-telegram.exe"
```

Check that all three tests pass without skips. The `hello` response identifies protocol 1 and the loaded TDLib version. For this release expect 1.8.73 on Windows x64 and 1.8.72 on Windows ARM64. These checks do not validate live calls.
