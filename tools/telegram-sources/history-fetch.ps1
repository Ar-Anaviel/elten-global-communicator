#Requires -Version 7.4
# Public CI products for local provenance checks only. They are never packaged.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Destination, [switch]$VerifyOnly)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
[Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal'
$root = [IO.Path]::GetFullPath($Destination)
if (!$IsWindows -or [IO.Path]::GetFileName($root) -ne 'ffmpeg-20261111') {
    throw 'Choose a local Windows directory named ffmpeg-20261111'
}
for ($dir = [IO.DirectoryInfo]::new($root); $null -ne $dir; $dir = $dir.Parent) {
    if ($dir.Exists -and ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Use an ordinary directory'
    }
}
if (!$VerifyOnly) { $null = [IO.Directory]::CreateDirectory($root) }
$artifacts = @(
    @(13876705474, 'macos-arm64.tar.gz', 12592634, '39145c68bf6a8bc8e502ad13955828e1915a30859b57d7e8074d997a6a417483',
        12676818, 'b15e163da749cedf87b13d10a78531a1f0715eb974864af6e5f7b9bbf11cd0be'),
    @(13875502680, 'windows-x86_64.zip', 21919947, '43347e4c351a604b33a8f200fd7b3d6a04bc8564677fd500661d35919ef55653',
        22181737, '4a2482c8141c3a6cf6957d3e26957cb72089546406d77995f918e37699d5f872'),
    @(13876131498, 'linux-x86_64.tar.gz', 29348004, 'fc4e3be9f12e8483298927d87c754ee3bb67bb26da356fbba4985a486fe9d959',
        30019904, '9b3899e5fb5eaf0e62b2e462f8360c200b0219aca7bcd03f2dded2d64b54d4ca'),
    @(13875257458, 'linux-arm64.tar.gz', 27523551, '66e2d9bbb469023f9860f09bc7c48a45aa5f5f20e4bd285c2d8963a989a4ad04',
        28106032, '58290a145dd469664617fd5bb5ce3f03f5196cbe2d13af2799c1708fed5685f9')
)

function Save-EgkArtifact([long]$Id, [string]$Path, [long]$Length, [string]$Digest) {
    if (![IO.File]::Exists($Path)) {
        if ($VerifyOnly) { throw "Missing artifact $Id" }
        $temp = Join-Path $root ([IO.Path]::GetRandomFileName())
        $options = [Diagnostics.ProcessStartInfo]::new((Get-Command gh.exe -CommandType Application | Select-Object -First 1).Source)
        $options.UseShellExecute = $false
        $options.CreateNoWindow = $true
        $options.RedirectStandardOutput = $true
        $options.ArgumentList.Add('api')
        $options.ArgumentList.Add("repos/pytgcalls/ffmpeg/actions/artifacts/$Id/zip")
        $stream = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
        try {
            $child = [Diagnostics.Process]::Start($options)
            try {
                $child.StandardOutput.BaseStream.CopyTo($stream)
                $child.WaitForExit()
                if ($child.ExitCode -ne 0) { throw "GitHub download failed for $Id" }
            } finally {
                $child.Dispose()
                $stream.Dispose()
            }
            if ((Get-Item -LiteralPath $temp).Length -ne $Length -or (Get-FileHash -LiteralPath $temp).Hash -ne $Digest) {
                throw "Unexpected download from $Id"
            }
            [IO.File]::Move($temp, $Path)
        } finally {
            $stream.Dispose()
            if ([IO.File]::Exists($temp)) { Remove-Item -LiteralPath $temp }
        }
    }
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -ne $Length -or
        (Get-FileHash -LiteralPath $Path).Hash -ne $Digest) { throw "Unexpected archive for $Id" }
}

foreach ($artifact in $artifacts) {
    $id, $suffix, $size, $pin, $insideSize, $insidePin = $artifact
    $name = "ffmpeg.$suffix"
    $path = Join-Path $root "$name.actions.zip"
    Save-EgkArtifact $id $path $size $pin
    $archive = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        if ($archive.Entries.Count -ne 1 -or $archive.Entries[0].FullName -cne $name -or
            $archive.Entries[0].Length -ne $insideSize) { throw "Unexpected Actions wrapper $id" }
        $entry = $archive.Entries[0]
        $inputStream = $entry.Open()
        try {
            $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($inputStream)).ToLowerInvariant()
            if ($hash -cne $insidePin) { throw "Unexpected nested archive for $id" }
            "$id $name $($entry.Length) $hash"
        } finally { $inputStream.Dispose() }
    } finally { $archive.Dispose() }
}
