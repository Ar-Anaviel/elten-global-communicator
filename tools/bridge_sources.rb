# frozen_string_literal: true

require "open3"

module BridgeSources
  ARCHIVE = "licenses/egk-bridges.zip"
  ROOT = File.expand_path("..", __dir__)
  # Include only reviewed, versioned bridge inputs. Never walk a user's
  # workspace, module cache, or local application state for packaging.
  INPUT = %r{\A(?:bridge/(?:whatsapp|messenger|sessionvault|telegram)/(?:[\w-]+/)*(?:[\w-]+\.(?:go|s)|go\.(?:mod|sum)|LICENSE|README\.md|BUILDING\.md)|bridge/BUILDING\.md|bridge/telegram/build_ntgcalls_arm64\.ps1|bridge/telegram/patches/ntgcalls-3\.0\.7-cisco\.patch|tools/voice/[\w-]+\.go|tools/voice_overlay\.rb)\z}
  REQUIRED = %w[bridge/BUILDING.md bridge/telegram/BUILDING.md bridge/messenger/libhermes/LICENSE
    tools/voice_overlay.rb tools/voice/egk_voice.go
    tools/voice/egk_ack.go bridge/telegram/build_ntgcalls_arm64.ps1
    bridge/telegram/patches/ntgcalls-3.0.7-cisco.patch].freeze
  module_function

  def inputs
    files, status = Open3.capture2("git", "ls-files", "-z", "--", "bridge", "tools/voice", "tools/voice_overlay.rb", chdir: ROOT)
    raise "Cannot read the tracked bridge inputs" unless status.success?
    names = files.split("\0").select { |name| INPUT.match?(name) }.sort
    actual = (Dir.glob(["bridge/**/*", "tools/voice/*", "tools/voice_overlay.rb"], base: ROOT).grep(INPUT)).sort
    raise "Review and stage all bridge inputs before packaging" unless names == actual && (REQUIRED - names).empty?
    names.each do |name|
      path = File.join(ROOT, name)
      raise "Not a regular bridge source: #{name}" unless File.file?(path) && File.realpath(path) == File.realpath(ROOT) + "/" + name
    end
    names
  end

  def create(destination)
    require "zip"
    names = inputs
    Zip::OutputStream.open(destination) do |zip|
      names.each do |name|
        zip.put_next_entry(name)
        zip.write(File.binread(File.join(ROOT, name)))
      end
    end
    Zip::File.open(destination) do |zip|
      raise "Unexpected bridge sources" unless zip.entries.map(&:name).sort == names
      names.each do |name|
        raise "Bridge source mismatch: #{name}" unless zip.read(name).b == File.binread(File.join(ROOT, name))
      end
    end
  end
end
