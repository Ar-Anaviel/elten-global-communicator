#Requires -Version 7.4
# Run in an isolated, newly extracted Windows source archive.
[CmdletBinding(DefaultParameterSetName = 'Prepare')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Prepare')][ValidateSet('x64','arm64')][string]$Arch,
    [Parameter(Mandatory, ParameterSetName = 'Prepare')][string]$Dependencies,
    [Parameter(Mandatory, ParameterSetName = 'Verify')][switch]$VerifyOnly
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = $PSScriptRoot

function Confirm-Input([string]$path, [string]$expected) {
    $item = Get-Item -LiteralPath $path -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $expected) {
        throw "Unexpected source input $path"
    }
}

$names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($line in [IO.File]::ReadLines("$root/SHA256SUMS")) {
    if ($line -cnotmatch '^([a-f0-9]{64})  ([a-zA-Z0-9_.@+/-]+)$') { throw 'Malformed checksum entry' }
    $name = $Matches[2]
    $hash = $Matches[1]
    if ($name.StartsWith('/') -or $name -match '(^|/)([.]?|\.\.)(/|$)' -or !$names.Add($name)) {
        throw 'Invalid or duplicate checksum path'
    }
    Confirm-Input "$root/$name" $hash
}
foreach ($name in 'prepare.ps1','README.md','profile.json','upstream/ntgcalls-3.0.7.zip',
        'media-work/opus-1.6.1.tar.gz','media-work/ffmpeg-9.0.3.tar.xz','boost-work/boost-1.92.0-b2-nodocs.tar.gz',
        'bridge/telegram/build_ntgcalls_arm64.ps1','bridge/telegram/patches/ntgcalls-3.0.7-cisco.patch') {
    if (!$names.Contains($name)) { throw "Missing $name in checksum file" }
}
$profile = Get-Content -LiteralPath "$root/profile.json" -Raw | ConvertFrom-Json
if ($profile.recipe -ne 'windows-audio') { throw 'Expected the Windows audio bridge build' }
if ($profile.trial) { Write-Warning 'Trial archive. Review outstanding items in profile.json.' }
Write-Output "Verified $($names.Count) source inputs."
if ($VerifyOnly) { return }
if (!$IsWindows -or $root -notmatch '^[A-Za-z]:\\[a-zA-Z0-9_.\\-]+$') {
    throw 'Use a short local Windows build path without spaces or shell metacharacters.'
}
$deps = (Resolve-Path -LiteralPath $Dependencies).ProviderPath
$sdk = "$root\sdk"
$media = "$root\media-work"
foreach ($path in "$sdk\libwebrtc","$sdk\boost","$sdk\libcxx\include\vector","$sdk\THIRD_PARTY_NOTICES.md",
        "$media\make-msys","$media\opus-1.6.1","$media\ffmpeg-9.0.3","$root\boost-work\source") {
    if (Test-Path -LiteralPath $path) { throw 'Start with a fresh extraction for each architecture.' }
}
$tar = (Get-Command tar.exe -CommandType Application | Select-Object -First 1).Source
$git = (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source
$rtc = "$deps\webrtc-$Arch.zip"
$rtcHash = if ($Arch -eq 'arm64') {
    'bd5309e7c475d9faccdc6e6d6c68965c7fa69ac489efbb6ffca2dc0945f51b10'
} else {
    'c28d72b3a526fe425fdac1ed6bc2e17d1851e7b2a6eec4422d56c22e53933229'
}
Confirm-Input $rtc $rtcHash
if ($Arch -eq 'x64') {
    Confirm-Input "$deps\boost-x64.zip" 'ef03a50e34925c0635e11590dc83b0ca8635f53d22b86b026ba31faf66848797'
}
$tools = @{
    'make.exe' = '91b7e155590d59db22e5eb0a3ffeec6350149f70f9ed2c242d133e584eb72fee'
    'pkg-config.exe' = '92adca6217879fabaac46c82948f82d847cd652de8f4ffe21819dd62f4ad403b'
    'msys-pkgconf-8.dll' = 'aa13a818c1e4ae3ac2d54fc8fc7434039cae250710a6830959f8bc8d0986d24b'
}
foreach ($name in $tools.Keys) { Confirm-Input "$deps\$name" $tools[$name] }
$libcxx = '97b436da4c33663581d394f4ee0a5977fc38c2f4'
$env:GIT_NO_LAZY_FETCH = '1'
& $git --no-replace-objects -C "$deps\libcxx" cat-file -e "$libcxx^{commit}"

function Expand-Tree([string]$path, [string]$destination, [string[]]$members = @()) {
    New-Item -ItemType Directory -Path $destination | Out-Null
    & $tar -xf $path -C $destination --strip-components 1 @members
}

# Read only the pinned Git object. Do not copy the checkout or Git metadata.
$headers = "$sdk\libcxx\headers.tar"
& $git --no-replace-objects -C "$deps\libcxx" archive --format=tar "--output=$headers" $libcxx -- include
& $tar -xf $headers -C "$sdk\libcxx" --exclude=include/__config_site --exclude=include/__assertion_handler
Remove-Item -LiteralPath $headers
Expand-Tree $rtc "$sdk\libwebrtc\src"
if ($Arch -eq 'x64') {
    Expand-Tree "$deps\boost-x64.zip" "$sdk\boost\src"
} else {
    $archive = "$root\boost-work\boost-1.92.0-b2-nodocs.tar.gz"
    $members = foreach ($part in 'date_time','atomic','context','filesystem','process','json') {
        "boost-1.92.0/libs/$part/src"
    }
    Expand-Tree $archive "$root\boost-work\source" $members
    Expand-Tree $archive "$sdk\boost\src\include" @('boost-1.92.0/boost')
}
Expand-Tree "$media\ffmpeg-9.0.3.tar.xz" "$media\ffmpeg-9.0.3"
Expand-Tree "$media\opus-1.6.1.tar.gz" "$media\opus-1.6.1"
$bin = New-Item -ItemType Directory -Path "$media\make-msys\usr\bin"
foreach ($name in $tools.Keys) { Copy-Item -LiteralPath "$deps\$name" -Destination $bin.FullName }
$notice = "$root\licenses\windows-$Arch\ntgcalls-notices.txt"
if ($profile.trial -and !(Test-Path -LiteralPath $notice)) { $notice = "$sdk\libwebrtc\src\NOTICE" }
Copy-Item -LiteralPath $notice -Destination "$sdk\THIRD_PARTY_NOTICES.md"
Write-Output "Prepared Windows $Arch SDK inputs. Follow README.md to build the libraries."
