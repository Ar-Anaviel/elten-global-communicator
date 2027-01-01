# frozen_string_literal: true

module TelegramSources
  # Apply only location changes to the recipes used for the Windows builds.
  # The input pins also prevent accidentally publishing another local script.
  module Recipes
    PINS = {
      "boost-work/build-boost.ps1" => "af40ca37811547c0d0f20374b5228b9b82f52673ce6174b631c30510bbd0ca5a",
      "media-work/Build-ExternalMedia.ps1" => "5bc64e71de8a2946515b265eada3adebf144485fa7b1d01cac021d25b005f4ba",
      "media-work/build-external-ffmpeg.sh" => "80efe0fac4f1aaaa4fa40409c99c5cb582fa2b9fd0fe79faf163cd552955d43e",
      "media-work/pytgcalls-ffmpeg-build.sh" => "f75e258ab10fa11ab8b660136d278959022e2a15b41a99bb4997742e8d34213f"
    }.freeze

    def recipes
      boost, media, shell, upstream = PINS.map do |path, hash|
        file = checked_file(@base, path, hash)
        File.binread(file).gsub("\r\n", "\n")
      end
      # Extract just the feature names. Never run or redistribute a wrapper
      # which sources network scripts. Keep the three separate stream flags.
      features = upstream.lines.filter_map { |line| line.split.first }.grep(/\A--enable-(?:decoder|encoder|demuxer|muxer|parser)=[a-z0-9_]+\z/)
      features.reject! { |flag| flag.end_with?("=h264", "=hevc") }
      raise "Review FFmpeg features" unless features.uniq.size == 76 && features.size == 76

      boost.sub!(/^\$root = .+$/, '$root = Split-Path -Parent $PSScriptRoot')
      boost.sub!("(Get-PSDrive D).Free", "([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root))).AvailableFreeSpace")
      boost.sub!("Insufficient space on D", "Insufficient space on build volume")

      media.sub!(/^if \(!\$IsWindows -or .*$/, "if (!\$IsWindows) { throw 'Windows required' }")
      media.sub!(/^\$llvm = .+$/, '$llvm = Split-Path -Parent (Get-Command clang-cl.exe -CommandType Application | Select-Object -First 1).Source')
      media.sub!(/^\$bash = .+$/, %q{$bash = Join-Path (Split-Path -Parent (Split-Path -Parent (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source)) 'usr\bin\bash.exe'})
      media.sub!("    Confirm-MediaDirectory $llvm\n", "")
      media.sub!(/^Confirm-MediaHash 'openh264-v2[.]7[.]0.zip'.*\n/, "")
      list = features.join("\n") + "\n"
      media.sub!(/^Confirm-MediaHash 'pytgcalls-ffmpeg-build[.]sh'.*$/, "Confirm-MediaHash 'features.txt' '#{Digest::SHA256.hexdigest(list)}'")
      media.sub!("    $env:BASH_ENV", "    $env:EGK_LLVM_DIR = $llvm\n    $env:BASH_ENV")
      media.sub!("'BASH_ENV','ENV'", "'EGK_LLVM_DIR','BASH_ENV','ENV'")
      shell.sub!("Build-EgkMedia.ps1", "Build-ExternalMedia.ps1")
      shell.sub!(/^root=.+$/, 'root=$(pwd -P)')
      shell.sub!(/^export PATH=.+$/, 'export PATH="$root/make-msys/usr/bin:$(/usr/bin/cygpath -u "$EGK_LLVM_DIR"):/usr/bin:/mingw64/bin:$(/usr/bin/cygpath -u "$SYSTEMROOT")/System32"')
      shell.sub!(/^# Only read.*\n# which.*\nmapfile -t features .*$/, "mapfile -t features < features.txt")

      {
        "boost-work/build-boost.ps1" => boost,
        "media-work/Build-ExternalMedia.ps1" => media,
        "media-work/build-external-ffmpeg.sh" => shell,
        "media-work/features.txt" => list
      }.each do |name, contents|
        raise "Non-portable recipe #{name}" if contents.match?(%r{\b[a-z]:[\\/]|/d/EGK-|pytgcalls-ffmpeg-build|openh264-v2[.]7[.]0.zip}i)
        text(name, contents)
      end
    end
  end
end
