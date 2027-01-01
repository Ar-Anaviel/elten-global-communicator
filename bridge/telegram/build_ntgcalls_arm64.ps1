#Requires -Version 7.4
# Prepare the pinned upstream tree in a fresh directory, outside Elten.
# No downloads, installs, changes to Git configuration or automatic pinning.
[CmdletBinding(DefaultParameterSetName = 'Build')]
param(
    [Parameter(Mandatory)][string]$Archive,
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory, ParameterSetName = 'Build')][string]$Sdk,
    [Parameter(ParameterSetName = 'Build')][string]$MediaSdk,
    [ValidateSet('x64','arm64')][string]$Arch = 'arm64',
    [Parameter(Mandatory, ParameterSetName = 'Prepare')][switch]$PrepareOnly,
    [ValidateRange(1, 16)][int]$Jobs = 1
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-StrictMode -Version Latest
$revision = '6cbf3c5404e00f72dcefb85c6b8fb856f7078557'
$archiveHash = '324717a937669b242e399151629473062c9749173b037e0e1c7243f12890e90a'
$schemaHash = 'f4d154dc8cf2b45886b21536d3f00ea19122376eb1bbdfdbccd6866d4e1d72ee'

$arm = $Arch -eq 'arm64'
$processor = if ($arm) { 'arm64' } else { 'x86_64' }
$target = if ($arm) { 'aarch64-pc-windows-msvc' } else { 'x86_64-pc-windows-msvc' }
$machine = if ($arm) { 0xaa64 } else { 0x8664 }
$patch = Join-Path $PSScriptRoot 'patches/ntgcalls-3.0.7-cisco.patch'
Get-Command git -CommandType Application | Out-Null
if (!$PrepareOnly) {
    if (!$IsWindows -or $env:VSCMD_ARG_TGT_ARCH -ne $Arch) {
        throw "Use a $Arch target Visual Studio developer shell with a Windows SDK."
    }
    foreach ($tool in 'cmake.exe', 'ninja.exe', 'clang-cl.exe', 'lld-link.exe', 'llvm-lib.exe', 'dumpbin.exe') {
        Get-Command -Name $tool -CommandType Application | Out-Null
    }
    $Sdk = (Resolve-Path -LiteralPath $Sdk).ProviderPath
    $MediaSdk = if ($MediaSdk) { (Resolve-Path -LiteralPath $MediaSdk).ProviderPath } else { $Sdk }
    $libs = @{
        libwebrtc = 'webrtc'
        boost = 'boost_atomic', 'boost_context', 'boost_date_time', 'boost_filesystem', 'boost_json', 'boost_process'
        ffmpeg = 'avcodec', 'avformat', 'avutil', 'swresample', 'opus'
    }
    foreach ($item in $libs.GetEnumerator()) {
        $root = if ($item.Key -eq 'ffmpeg') { $MediaSdk } else { $Sdk }
        $base = Join-Path $root "$($item.Key)/src"
        if (![IO.Directory]::Exists("$base/include")) { throw "Missing $base/include" }
        foreach ($lib in $item.Value) {
            if (![IO.File]::Exists("$base/lib/$lib.lib")) { throw "Missing $base/lib/$lib.lib" }
        }
    }
    foreach ($name in 'libwebrtc/src/VERSIONS', 'libwebrtc/src/include/api/video/video_rotation.h',
            'openh264/src/include/wels/codec_api.h',
            'libcxx/include/__config_site', 'libcxx/include/__assertion_handler',
            'libcxx/include/vector', 'THIRD_PARTY_NOTICES.md') {
        if ((Get-Item -LiteralPath (Join-Path $Sdk $name)).Length -eq 0) { throw "Empty $name" }
    }
    if (!(Test-Path -LiteralPath "$MediaSdk/ffmpeg/src/include/libavcodec/avcodec.h" -PathType Leaf)) {
        throw 'Missing FFmpeg headers'
    }
    $ffVersion = [IO.File]::ReadAllText("$MediaSdk/ffmpeg/src/include/libavutil/ffversion.h")
    if ($ffVersion -cnotmatch '(?m)^#define FFMPEG_VERSION "9[.]0[.]3"\r?$') {
        throw 'Expected the reviewed FFmpeg 9.0.3 SDK'
    }
    $members = & llvm-lib.exe /list "$MediaSdk/ffmpeg/src/lib/avcodec.lib"
    if (!$members -or ($members -match '(?i)(^|[/\\])(h264dec|hevcdec|libopenh264(?:dec|enc)?)[.]')) {
        throw 'Use FFmpeg without built-in AVC or HEVC codecs.'
    }
    if ((Get-FileHash -LiteralPath "$Sdk/e2e_api.tl" -Algorithm SHA256).Hash -ne $schemaHash) {
        throw 'Expected e2e_api.tl from TDLib commit 6a46f51bdf5e5052ddae26b61cdf9d4864238442.'
    }
}

$stream = [IO.File]::OpenRead((Resolve-Path -LiteralPath $Archive).ProviderPath)
try {
    if ((Get-FileHash -InputStream $stream -Algorithm SHA256).Hash -ne $archiveHash) {
        throw "Expected the reviewed ntgcalls Codeload ZIP at $revision."
    }
    $stream.Position = 0
    $work = (New-Item -ItemType Directory -Path $Workspace).FullName
    [IO.Compression.ZipFile]::ExtractToDirectory($stream, $work)
} finally {
    $stream.Dispose()
}

# Replace exactly one occurrence per edit. Fail on any unreviewed change.
$src = Join-Path $work "ntgcalls-$revision"
# Do not let an enclosing repository silently skip paths in the extracted tree.
$previousCeiling = $env:GIT_CEILING_DIRECTORIES
try {
    $env:GIT_CEILING_DIRECTORIES = $work
    git -C $src apply --check --whitespace=error $patch
    git -C $src apply --whitespace=error $patch
    git -C $src apply --reverse --check $patch
} finally {
    $env:GIT_CEILING_DIRECTORIES = $previousCeiling
}
if (!(Test-Path -LiteralPath "$src/cmake/FindOpenH264.cmake") -or
    !([IO.File]::ReadAllText("$src/cmake/FindOpenH264.cmake").Contains('OPENH264_HEADERS'))) {
    throw 'The optional video codec patch was not applied.'
}
function Update-NtgCMake([string]$file, [string]$pattern, [string]$text) {
    $path = Join-Path $src $file
    $old = [IO.File]::ReadAllText($path)
    $found = [regex]::Matches($old, $pattern)
    if ($found.Count -ne 1) { throw "Unexpected source in $file for $pattern" }
    $new = $old.Remove($found[0].Index, $found[0].Length).Insert($found[0].Index, $text)
    [IO.File]::WriteAllText($path, $new, [Text.UTF8Encoding]::new($false))
}

Update-NtgCMake 'version.properties' 'version[.]ffmpeg=9[.]0[.]2' 'version.ffmpeg=9.0.3'
# The upstream bootstrap chooses libraries by host CPU and changes global
# Git safe.directory. Use the existing compiler and the target architecture.
Update-NtgCMake 'CMakeLists.txt' 'include\(cmake/VersionUtil\.cmake\)' @'
include(CheckCXXSourceCompiles)
check_cxx_source_compiles("
#if !defined(${EGK_TARGET_MACRO}) || defined(_M_ARM64EC)
#error Wrong Windows target
#endif
int main() { return 0; }" EGK_NATIVE_COMPILER)
if(NOT WIN32 OR NOT EGK_NATIVE_COMPILER)
    message(FATAL_ERROR "Unexpected compiler target")
endif()
include(cmake/PlatformUtils.cmake)
set(VERSION_NAME "${PROJECT_VERSION}")
add_compile_definitions(NTG_VERSION="${PROJECT_VERSION}" _LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE)
'@
Update-NtgCMake 'cmake/PlatformUtils.cmake' 'set\(OS_ARCH \$\{CMAKE_HOST_SYSTEM_PROCESSOR\}\)' "set(OS_ARCH $processor)"
Update-NtgCMake 'cmake/FindFFmpeg.cmake' 'set\(FFMPEG_DIR \$\{DEPS_DIR\}/ffmpeg\)' 'set(FFMPEG_DIR ${EGK_MEDIA_SDK}/ffmpeg)'
Update-NtgCMake 'CMakeLists.txt' 'get_filename_component\(DEPS_DIR\s+"deps" REALPATH\)' 'set(DEPS_DIR "${EGK_SDK}")'
Update-NtgCMake 'CMakeLists.txt' 'include\(cmake/FindLibCXX\.cmake\)' 'add_compile_options("$<$<COMPILE_LANGUAGE:CXX>:-I${DEPS_DIR}/libcxx/include>")'
Update-NtgCMake 'CMakeLists.txt' 'include\(cmake/ThirdPartyNotices\.cmake\)' @'
configure_file("${DEPS_DIR}/THIRD_PARTY_NOTICES.md" "${ROOT_DIR}/THIRD_PARTY_NOTICES.md" COPYONLY)
# The code generator also reads this header via a path in targets/sources.ntlgen.
set(ROTATION_HEADER "libwebrtc/src/include/api/video/video_rotation.h")
configure_file("${DEPS_DIR}/${ROTATION_HEADER}" "${ROOT_DIR}/deps/${ROTATION_HEADER}" COPYONLY)
'@
Update-NtgCMake 'cmake/GenerateE2ETL.cmake' 'GitFile\([^)]*\)' 'file(READ "${DEPS_DIR}/e2e_api.tl" schema_file)'
foreach ($name in 'Boost', 'FFmpeg', 'WebRTC') {
    $file = "cmake/Find$name.cmake"
    Update-NtgCMake $file 'DownloadProject\([^)]*\)' '# Use the reviewed local SDK.'
    if ($arm -and $name -ne 'WebRTC') {
        Update-NtgCMake $file 'elseif \(WINDOWS_x86_64\)\s+set\(PLATFORM windows\)\s+set\(ARCHIVE_FORMAT \.zip\)\s+set\(ARCH x86_64\)' @'
elseif (WINDOWS_ARM64)
    set(PLATFORM windows)
    set(ARCHIVE_FORMAT .zip)
    set(ARCH arm64)
'@
    }
}
# The imported static archives lack their upstream transitive dependencies.
# Boost.Atomic calls WaitOnAddress on Windows.
Update-NtgCMake 'CMakeLists.txt' 'include\(cmake/FindBoost\.cmake\)' @'
include(cmake/FindBoost.cmake)
target_link_libraries(Boost::atomic INTERFACE synchronization.lib)
'@
# The upstream wrapper enables the external Opus encoder. Carry the
# dependency on the static codec target, including for a shared C binding.
Update-NtgCMake 'cmake/FindFFmpeg.cmake' 'if\(NOT TARGET ffmpeg::avformat\)' @'
target_link_libraries(ffmpeg::avcodec INTERFACE "${FFMPEG_LIB_DIR}/opus.lib")
if(NOT TARGET ffmpeg::avformat)
'@
if ($PrepareOnly) {
    Write-Output "Prepared source only: $src"
    return
}

$build = Join-Path $work 'build'
$macro = if ($arm) { '_M_ARM64' } else { '_M_X64' }
cmake.exe -S $src -B $build -G Ninja "-DEGK_SDK:PATH=$Sdk" -DBINDING=c -DSTATIC_BUILD=OFF -DCMAKE_BUILD_TYPE=Release `
    "-DEGK_MEDIA_SDK:PATH=$MediaSdk" "-DEGK_TARGET_MACRO=$macro" `
    -DCMAKE_SYSTEM_NAME=Windows "-DCMAKE_SYSTEM_PROCESSOR=$processor" `
    "-DCMAKE_AR:FILEPATH=$((Get-Command llvm-lib.exe -CommandType Application).Source)" `
    "-DCMAKE_LINKER:FILEPATH=$((Get-Command lld-link.exe -CommandType Application).Source)" `
    '-DCMAKE_C_COMPILER=clang-cl.exe' '-DCMAKE_CXX_COMPILER=clang-cl.exe' -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded `
    "-DCMAKE_C_COMPILER_TARGET=$target" "-DCMAKE_CXX_COMPILER_TARGET=$target" `
    "-DCMAKE_SHARED_LINKER_FLAGS=/MACHINE:$Arch /WX /threads:$Jobs"
$abi = Join-Path $build 'check_ntg_abi.cpp'
[IO.File]::WriteAllText($abi, @'
#include <stddef.h>
#include "ntgcalls.h"
// Match the bridge's 64-bit C layouts. The ARM64 and x64 calling
// conventions differ specifically for these 12- and 16-byte values.
static_assert(sizeof(ntg_remote_source) == 12);
static_assert(offsetof(ntg_remote_source, device) == 8);
static_assert(sizeof(ntg_frame_data) == 16);
static_assert(offsetof(ntg_frame_data, rotation) == 8);
static_assert(offsetof(ntg_frame_data, width) == 12);
static_assert(sizeof(ntg_connection_info) == 8);
static_assert(sizeof(ntg_audio_description) == 32);
static_assert(offsetof(ntg_audio_description, input) == 16);
static_assert(sizeof(ntg_video_description) == 32);
static_assert(offsetof(ntg_video_description, input) == 16);
static_assert(sizeof(ntg_media_description) == 32);
static_assert(sizeof(ntg_segment_part_request) == 40);
static_assert(sizeof(ntg_frame) == 40);
static_assert(offsetof(ntg_frame, frame_data) == 24);
static_assert(sizeof(ntg_protocol) == 32);
static_assert(offsetof(ntg_protocol, library_versions) == 16);
static_assert(sizeof(ntg_media_devices) == 64);
static_assert(offsetof(ntg_media_devices, camera) == 32);
static_assert(sizeof(ntg_rtc_server) == 72);
static_assert(offsetof(ntg_rtc_server, port) == 24);
static_assert(offsetof(ntg_rtc_server, username) == 32);
static_assert(offsetof(ntg_rtc_server, turn) == 48);
static_assert(offsetof(ntg_rtc_server, peer_tag) == 56);
'@, [Text.UTF8Encoding]::new($false))
clang-cl.exe "--target=$target" /nologo /std:c++20 /Zs "/I$src/shared-output/include" $abi
cmake.exe --build $build --target ntgcalls --parallel $Jobs
$dll = Join-Path $src 'shared-output/lib/ntgcalls.dll'
$reader = [IO.BinaryReader]::new([IO.File]::OpenRead($dll))
try {
    $reader.BaseStream.Position = 60
    $reader.BaseStream.Position = $reader.ReadUInt32()
    if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $machine) { throw 'Wrong output architecture' }
} finally {
    $reader.Dispose()
}
$exports = (dumpbin.exe /nologo /exports $dll) -join "`n"
if ($exports -cnotmatch '\bntg_egk_set_openh264\b') { throw 'Missing external Cisco adapter' }
$types = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ntg_types.go'))
$symbols = [regex]::Match($types, 'var ntgSymbols = \[\]string\{([^}]+)\}').Groups[1].Value
if (!$symbols) { throw 'Missing bridge export list' }
foreach ($match in [regex]::Matches($symbols, '"([a-z0-9_]+)"')) {
    $symbol = 'ntg_' + $match.Groups[1].Value
    if ($exports -cnotmatch "\b$symbol\b") { throw "Missing $symbol" }
}
dumpbin.exe /nologo /dependents $dll
Get-FileHash -Algorithm SHA256 -LiteralPath $dll
