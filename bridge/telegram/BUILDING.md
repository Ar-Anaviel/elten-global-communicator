# Building the standalone Telegram bridge

Extract `licenses/egk-bridges.zip` to a new private working directory outside Elten. Keep the directory layout. Read `bridge/BUILDING.md` for the terms of the bridge sources. The GNU GPL v3 text is in `licenses/gpl3.txt` alongside the archive. This guide grants no licence for the EGK Ruby application. Third-party components retain their own licences.

The Telegram executable communicates over standard input and output. It can be built, run and combined with a different NTgCalls build independently of the signed EGK installation. You do not need Elten, signing keys, Telegram credentials or the WhatsApp voice overlay to build it.

The following instructions are for developers who want to inspect or rebuild the components. EGK users install the package in Elten. No compiler is needed.

## Build the executable

Use the complete `bridge/telegram` directory, including `go.mod`, `go.sum`, the platform-specific Go files and `receive_windows_arm64.s`. This release uses Go 1.27.5. The module pins `golang.org/x/sys` v0.51.0 and `github.com/ebitengine/purego` v0.11.3. See [https://go.dev/dl/](https://go.dev/dl/) and [https://go.dev/ref/mod](https://go.dev/ref/mod). The first download needs access to the selected Go module source or a populated module cache.

Run the following commands in PowerShell 7.4 or later from the extracted archive root. The target variables are local to this PowerShell process. Use a fresh shell for native tests.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location -LiteralPath 'bridge/telegram'
$env:GOTOOLCHAIN = 'local'
$env:GOWORK = 'off'
$env:CGO_ENABLED = '0'
go mod download
go mod verify

function New-TelegramBridge($target, $system, $arch) {
    $env:GOOS = $system
    $env:GOARCH = $arch
    $name = if ($system -eq 'windows') { 'egc-telegram.exe' } else { 'egc-telegram' }
    $dir = New-Item -ItemType Directory -Force -Path "../../out/$target/telegram"
    $file = Join-Path $dir.FullName $name
    go build -mod=readonly -buildvcs=false -trimpath -ldflags '-s -w' -o $file .
}

New-TelegramBridge windows-x64 windows amd64
New-TelegramBridge windows-arm64 windows arm64
New-TelegramBridge osx-arm64 darwin arm64
New-TelegramBridge linux-x64 linux amd64
New-TelegramBridge linux-arm64 linux arm64
```

You can run just the line for your target. On a POSIX host you can also build natively with a shell. Start in `bridge/telegram` and use the matching target name.

```sh
set -e
export GOTOOLCHAIN=local GOWORK=off CGO_ENABLED=0
go mod download
go mod verify
target=linux-x64
mkdir -p "../../out/$target/telegram"
go build -mod=readonly -buildvcs=false -trimpath -ldflags '-s -w' -o "../../out/$target/telegram/egc-telegram" .
```

The POSIX example uses the host OS and architecture. The directory name alone does not select a cross-compiler target.

## Supply TDLib at run time

Place verified native files for the same processor beside the new executable, in `out/<target>/telegram`. You can copy them from the corresponding EGK package under `bin/<target>/telegram` or build the matching TDLib JSON interface. Keep the packaged installation unchanged.

- Windows x64 requires `libtdjson.dll`. Voice calls also require NTgCalls.
- Windows ARM64 requires `libtdjson.dll`, `libc++.dll`, `libcrypto-4-arm64.dll`, `libssl-4-arm64.dll` and `libz-1.dll`.
- macOS ARM64 requires macOS 26 or later and `libtdjson.dylib`.
- Linux x64 and Linux ARM64 are experimental. Both require `libtdjson.so`. The release builds target glibc 2.34 or later and require `libstdc++.so.6` providing `GLIBCXX_3.4.29` and `libgcc_s.so.1`.

Use a normal local directory without symbolic links, junctions or other reparse points. On Linux and macOS use the physical path, keep the directory and library owned by your account and deny group and public writes. Copy the library as a regular file with one hard link. The executable needs execute permission. Observe the platform's signing and execution policies.

The bridge expects TDLib 1.8.73 on Windows x64, macOS ARM64 and Linux, and 1.8.72 on Windows ARM64. It requires the exports `td_create_client_id`, `td_send`, `td_receive` and `td_execute`. The native files are separate from the Go module. Match the shipped source revision and build configuration when rebuilding a dependency.

- Windows x64, macOS ARM64 and Linux use [https://github.com/tdlib/td/tree/61f2c63ee8aa0020f00d1d937b3eefb47a466767](https://github.com/tdlib/td/tree/61f2c63ee8aa0020f00d1d937b3eefb47a466767). The release binaries originate from [https://github.com/AlexXanderGrib/prebuilt-tdlib/releases/tag/0.1.8.73-61f2c63](https://github.com/AlexXanderGrib/prebuilt-tdlib/releases/tag/0.1.8.73-61f2c63).
- Windows ARM64 uses MSYS2 CLANGARM64 TDLib 1.8.72-2 from [https://repo.msys2.org/mingw/clangarm64/](https://repo.msys2.org/mingw/clangarm64/). Its TDLib source is [https://github.com/tdlib/td/tree/13dc0eb1222c037858df722cb0141ec436bb23b2](https://github.com/tdlib/td/tree/13dc0eb1222c037858df722cb0141ec436bb23b2).

## Rebuild and relink with your own NTgCalls shared library

All five platforms use NTgCalls for voice calls. The bridge requires mono 48 kHz PCM from Elten on every platform. Elten alone handles audio devices, playback volume and local playback mute. Incoming invitations may include a video flag. The bridge configures only audio sources and never accesses a camera or a display.

The default unpinned ARM64 build provides messaging only. For a media build follow the Windows SDK instructions below to pin the matching NTgCalls DLL. The EGK Windows ARM64 installer ships the pinned native helper. Keep all executables and libraries on a single architecture. Never open the same TDLib database twice.

1. Work in a separate NTgCalls checkout. Start with [https://github.com/pytgcalls/ntgcalls/releases/tag/v3.0.7](https://github.com/pytgcalls/ntgcalls/releases/tag/v3.0.7), commit `6cbf3c5404e00f72dcefb85c6b8fb856f7078557`. The upstream sources are external to `egk-bridges.zip`. Apply your changes to the checkout. For an existing compatible shared library, proceed to step 3.
2. Use CMake 3.27 or later, Python, setuptools and Ninja with a native compiler and SDK. Use MSVC x64 on Windows. From the NTgCalls root run `python setup.py build_lib --target=c`. The upstream script can download dependencies. Use the shared output. Consult the tagged [https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/README.md](https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/README.md) and [https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/targets/c/build.cfg](https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/targets/c/build.cfg).
3. Compare the generated `include/ntgcalls.h` with `ntg_types.go`, `ntg_driver.go`, `ntg_pcm.go`, `ntg_events.go` and the target-specific ABI bindings. Check the exports, structure layouts, callback signatures and calling conventions. Adapt the bindings and tests if the ABI differs. The Windows loader restricts dependency searches to the Windows system directory. The supplied Go bridge needs neither the static library nor an import library.
4. Put your verified `ntgcalls.dll` in the independent `out/windows-x64/telegram` directory. From `bridge/telegram` obtain its SHA-256 with the following PowerShell command.

```powershell
$dll = '../../out/windows-x64/telegram/ntgcalls.dll'
(Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToLowerInvariant()
```

5. In your working copy of `ntg_windows_amd64.go`, set the string constant `ntgDLLHash` to that 64-character lowercase digest. Keep the path, digest and export checks in place. The digest identifies the library you selected. Verify its origin separately.
6. Re-run `New-TelegramBridge windows-x64 windows amd64` from the build session. The rebuilt bridge loads the selected DLL dynamically on demand. Restart the independent process after each library change. The signed EGK application verifies its own manifest and will reject replacement files. Leave its files and checks intact.

On POSIX targets, use the matching `libntgcalls.so` or `libntgcalls.dylib` in a private directory. Launch with `--stdio --voice-dir /absolute/path/to/directory` to enable voice calls or `--stdio` for messaging only. The EGK installer omits this optional library. After consent, EGK fetches the shared library archive directly from the NTgCalls 3.0.7 release. It verifies both the archive and library and passes the verified directory on the next launch of the Telegram module. Obtain its SHA-256 with `sha256sum` on Linux or `shasum -a 256` on macOS, set the corresponding target digest in your working copy of `ntg_posix.go` and rebuild your executable as above. Keep the path and export checks in place.

## Native Windows ARM64 media build

Use `build_ntgcalls_arm64.ps1` with `-Arch arm64` or `-Arch x64`. It prepares a separate source tree, applies `patches/ntgcalls-3.0.7-cisco.patch` and builds the C DLL against a preassembled local SDK. It does not fetch or build the prerequisite libraries. The source preparation can be tested independently with `-PrepareOnly` in place of `-Sdk`. The patch modifies NTgCalls under LGPLv3. It is needed to reproduce the pinned DLL build without bundling OpenH264. The voice-only helper never invokes the optional registration hook. The independent NTgCalls source archive includes the media build recipe and the corresponding FFmpeg sources.

Use the ZIP from [https://codeload.github.com/pytgcalls/ntgcalls/zip/6cbf3c5404e00f72dcefb85c6b8fb856f7078557](https://codeload.github.com/pytgcalls/ntgcalls/zip/6cbf3c5404e00f72dcefb85c6b8fb856f7078557). The script checks its SHA-256. Use a fresh private workspace. In a Visual Studio developer shell targeting ARM64, provide the Windows SDK, ARM64 MSVC tools, clang-cl 23, CMake 3.27 or newer and Ninja.

Prepare a trusted SDK directory with the following inputs. The versions refer to the packaging repositories listed under source references. Use static ARM64 release libraries with matching Chromium libc++ headers and the static MSVC runtime. Retain the source revisions, build flags, notices and hashes for every input.

- `libwebrtc/src` contains the extracted `webrtc.windows_arm64.zip` from [https://github.com/pytgcalls/webrtc-build/releases/tag/m157.8103.4.1](https://github.com/pytgcalls/webrtc-build/releases/tag/m157.8103.4.1). The published archive SHA-256 is `bd5309e7c475d9faccdc6e6d6c68965c7fa69ac489efbb6ffca2dc0945f51b10`. Keep `VERSIONS`, `include`, `lib/webrtc.lib` and the notices.
- `libcxx/include` uses the libc++ revision from `VERSIONS`. Include `__config_site` and `__assertion_handler` from its Chromium buildtools revision, as in [https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/cmake/FindLibCXX.cmake](https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/cmake/FindLibCXX.cmake).
- Supply `boost/src` (wrapper v1.92.1, Boost 1.92.0) and `ffmpeg/src` (v9.0.3) with matching headers under `include` and target archives under `lib`. Place only the OpenH264 2.7.0 headers in `openh264/src/include/wels`. The DLL must have no link dependency on OpenH264. Build FFmpeg with the external Opus encoder and place the corresponding static Opus 1.6.1 archive in `ffmpeg/src/lib/opus.lib`. Omit the H.264 and HEVC decoders. Use `-MediaSdk` to point to a separate SDK containing the reduced FFmpeg build. Include LLVM's `lld-link` and `llvm-lib` on PATH. The script checks library names and uses one compilation job by default.
- Put the combined `THIRD_PARTY_NOTICES.md` and the original [https://raw.githubusercontent.com/tdlib/td/6a46f51bdf5e5052ddae26b61cdf9d4864238442/td/generate/scheme/e2e_api.tl](https://raw.githubusercontent.com/tdlib/td/6a46f51bdf5e5052ddae26b61cdf9d4864238442/td/generate/scheme/e2e_api.tl) at the SDK root.

From `bridge/telegram`, use local paths for your inputs.

The local cross-build used Clang 23.1.7, the 14.53 MSVC runtime, Windows SDK 10.0.26100, CMake 4.5.2 and Ninja 1.13.2 on Windows x64. Target `aarch64-pc-windows-msvc` with the static release CRT throughout. Use Chromium's matching libc++ for WebRTC and Boost. Use the Windows SDK's ARM64 `synchronization.lib` for Boost.Atomic.

For Opus 1.6.1 on Windows ARM64, set `OPUS_MAY_HAVE_NEON=OFF` and `OPUS_PRESUME_NEON=ON` in CMake. Define both `OPUS_ARM_MAY_HAVE_NEON` and `OPUS_ARM_MAY_HAVE_NEON_INTR` for the C compiler. This enables the NEON declarations without compiling the 32-bit Windows runtime detection code. Use the single static Opus build in the pkg-config search path. The local FFmpeg build disables network access, GPL and nonfree components, hardware acceleration and assembly. With assembly disabled, FFmpeg reports its internal architecture as `c`. Check the actual COFF machine of each archive member with `llvm-readobj --file-headers`.

```powershell
./build_ntgcalls_arm64.ps1 -Archive C:/dev/ntgcalls.zip -Sdk C:/dev/arm64-sdk -Workspace C:/dev/new-build
```

Inspect `shared-output` in the extracted tree. Check the generated header, imports, provenance and notices before using the DLL. The script checks key C layouts, the PE machine and the exports required by the Go bridge. Verify the calling conventions against [https://learn.microsoft.com/en-us/cpp/build/arm64-windows-abi-conventions?view=msvc-170](https://learn.microsoft.com/en-us/cpp/build/arm64-windows-abi-conventions?view=msvc-170). In particular, audio frame metadata uses two registers on ARM64.

After review, copy the DLL next to the standalone native ARM64 TDLib files. Build the host with its independently verified digest. Use a fresh PowerShell session on Windows ARM64 with the ARM64 Go toolchain to run the tests below.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$env:GOTOOLCHAIN = 'local'
$env:GOWORK = 'off'
$env:CGO_ENABLED = '0'
$env:GOOS = 'windows'
$env:GOARCH = 'arm64'
$dir = (Resolve-Path -LiteralPath '../../out/windows-arm64/telegram').Path
$dll = Join-Path $dir 'ntgcalls.dll'
$pin = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToLowerInvariant()
$flags = "-s -w -X main.ntgDLLHash=$pin"
go build -mod=readonly -buildvcs=false -trimpath -ldflags $flags -o (Join-Path $dir 'egc-telegram.exe') .
$env:EGC_TEST_TDJSON_DIR = $dir
$env:EGC_TEST_NTG_PROTOCOL_DIR = $dir
# In the test executable Go generates a separate main package.
$testFlags = "-s -w -X egc.local/telegram.ntgDLLHash=$pin"
go test -mod=readonly -count=1 -ldflags $testFlags -run '^Test(TDJSONVersionOffline|NTG.*|VoiceChatStreamNativeCallback)$' .
```

## Verify the result offline

Use the target OS and processor. Cross-compiling alone cannot confirm native compatibility. Start a fresh PowerShell session in `bridge/telegram` on Windows x64 with both verified libraries in place.

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$env:GOTOOLCHAIN = 'local'
$env:GOWORK = 'off'
$env:CGO_ENABLED = '0'
$dir = (Resolve-Path -LiteralPath '../../out/windows-x64/telegram').Path
$env:EGC_TEST_TDJSON_DIR = $dir
$env:EGC_TEST_NTG_PROTOCOL_DIR = $dir
go test -mod=readonly -count=1 -v -run '^(TestTDJSONVersionOffline|TestNTGPlatformABI|TestNTGProtocolOffline)$' .
'{"op":"hello"}' | & (Join-Path $dir 'egc-telegram.exe')
```

On Linux and macOS set both variables to the absolute native library directory and run the same Go tests. On a messaging-only Windows ARM64 build set only `EGC_TEST_TDJSON_DIR` to the absolute native library directory and run `go test -mod=readonly -count=1 -v -run '^TestTDJSONVersionOffline$' .`. Missing test variables cause skips. These checks load native code. Use only libraries you trust. The protocol check reads NTgCalls capabilities without starting a call. The `hello` response reports protocol 1 and TDLib 1.8.73 (1.8.72 on Windows ARM64). A `live_pcm` value of `pcm48` advertises audio support. This response does not imply that NTgCalls loaded or a call was established.

## Source and licence references

Keep the applicable notices when redistributing. In the package, consult `licenses/go-notices.txt`, `licenses/go-third-party.txt`, `licenses/tdlib.txt`, `licenses/openssl.txt`, `licenses/zlib.txt` and the applicable `sqlcipher.txt`. Windows ARM64 places SQLCipher, libc++ and libunwind notices in `bin/windows-arm64/telegram/licenses`.

Every target with NTgCalls includes `bin/<target>/telegram/licenses/ntgcalls.txt` (LGPL v3) and `ntgcalls-notices.txt`. The latter lists static dependencies, including FFmpeg, their licences and the build repositories. Review its H.264 and HEVC patent notice before redistribution. The upstream version pins for the library are in [https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/version.properties](https://github.com/pytgcalls/ntgcalls/blob/v3.0.7/version.properties). Use the matching recipes, configurations and patches from [https://github.com/pytgcalls/ffmpeg](https://github.com/pytgcalls/ffmpeg), [https://github.com/pytgcalls/webrtc-build](https://github.com/pytgcalls/webrtc-build), [https://github.com/pytgcalls/boost](https://github.com/pytgcalls/boost) and [https://github.com/pytgcalls/openh264](https://github.com/pytgcalls/openh264).

For redistribution, check that recipients have access to the corresponding sources and build materials for the actual versions you ship. The external links and the offline checks alone cannot establish compliance. See [https://spdx.org/licenses/LGPL-3.0-only.html](https://spdx.org/licenses/LGPL-3.0-only.html) section 4 and [https://spdx.org/licenses/GPL-3.0-only.html](https://spdx.org/licenses/GPL-3.0-only.html) section 6.
