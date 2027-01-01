# frozen_string_literal: true

# Preserve reference sources for the original Windows x64 build. This command
# neither rebuilds the DLL nor certifies the archive for redistribution.
require_relative "telegram_sources"
require_relative "telegram-sources/history_inputs"

module TelegramSources
  class History < Collection
    SETUP = "Builds/Elten Global Communicator 0.6.40 windows-x64.eltsetup"
    SETUP_HASH = "42b75a0f2036c2974d2c88a873b3010d9bb89176001c866260bd4c71784e1998"
    LIBRARIES = {
      "ntgcalls.dll" => ORIGINAL_DLL,
      "egc-telegram.exe" => "7439fd8a1330987027fe04464be0741f6e811d3f44e9dc54baad1875c7a594d8",
      "libtdjson.dll" => "86ca13815418a45df82ea359054041abf6563b01800534f12f159597b6ef04f3"
    }.freeze

    def initialize(base)
      super(base, legacy: true)
    end

    def collect(trial: true)
      raise "Only historical trial archives are supported" unless trial
      super
    end

    # Read the materials shipped to recipients, irrespective of the state
    # of the active checkout. Never copy native files or credentials.
    def legacy_bridge
      Zip::File.open(checked_file(ROOT, SETUP, SETUP_HASH)) do |setup|
        manifest = JSON.parse(setup.read("__manifest.json")).fetch("payload")
        raise "Wrong historical build" unless manifest.values_at("version", "build_id", "platforms") ==
          ["0.6.40", 70, ["windows-x64"]]
        base = "bin/windows-x64/telegram"
        LIBRARIES.each do |name, digest|
          actual = Digest::SHA256.new
          setup.get_input_stream("#{base}/#{name}") do |stream|
            while (chunk = stream.read(256 * 1024))
              actual << chunk
            end
          end
          raise "Different native component" unless actual.hexdigest == digest
        end
        text("licenses/windows-x64/ntgcalls-notices.txt", setup.read("#{base}/licenses/ntgcalls-notices.txt"))
        Zip::File.open_buffer(StringIO.new(setup.read("licenses/egk-bridges.zip"))) do |archive|
          files = archive.entries.select { |e| e.name.start_with?("bridge/telegram/") || e.name == "bridge/BUILDING.md" }
          raise "Unexpected historical source count" unless files.size == 35
          files.each do |entry|
            raise "Unexpected source" unless entry.file? && BRIDGE.match?(entry.name)
            text(entry.name, archive.read(entry))
          end
        end
      end
      raise "Wrong legacy library" unless data("bridge/telegram/ntg_abi_windows_amd64.go").include?(ORIGINAL_DLL)
      @profile = {version: "0.6.40", revision: LEGACY, targets: {"windows-x64" => 70},
                  original_dll: ORIGINAL_DLL, recipe: "vendor", installer_sha256: SETUP_HASH,
                  binaries: {"windows-x64" => LIBRARIES}}
      @pending.concat([
        "The original Windows x64 DLL has no independently reproduced build here.",
        "The historical CI recipe and environment need confirmation from the vendor.",
        "The build scripts have separate provenance and licensing checks. See HISTORY.md.",
        "Rebuilding third-party WebRTC and its dependencies requires additional upstream sources.",
        "The embedded media codecs require a separate distribution review."
      ])
    end

    def upstream
      super
      check("history") do
        text("HISTORY.md", File.binread(checked_file(DOCS, "history.md")))
        inputs = HistoryInputs::ARCHIVES.map do |name, (repo, revision, pin)|
          relative = "#{HistoryInputs::BASE}/#{name}"
          path = checked_file(@base, relative, pin)
          Zip::File.open(path) do |zip|
            raise "Wrong archive revision" unless zip.comment == revision
          end
          packaged = name == "nv-codec-headers-13.1.15.0.zip"
          file("upstream/#{name}", @base, relative, pin) if packaged
          {name: name, source: "https://github.com/#{repo}/tree/#{revision}", sha256: pin, included: packaged}
        end
        inputs << {name: "openh264-v2.7.0.zip", source: "https://github.com/cisco/openh264/tree/#{HistoryInputs::OPENH264}",
                   sha256: HistoryInputs::OPENH264_PIN, included: false, subset: "upstream/openh264/"}
        text("vendor-inputs.json", JSON.pretty_generate(inputs) + "\n")
        HistoryInputs.openh264(@base) { |name, content| text("upstream/openh264/#{name}", content) }
        %w[LICENSE meson.build meson_options.txt test/meson.build codec/api/wels/codec_api.h].each do |name|
          data("upstream/openh264/#{name}")
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  action, base = ARGV
  abort "Usage: ruby tools/telegram_history.rb [check|trial|verify] SDK" unless ARGV.size == 2 && %w[check trial verify].include?(action)
  files = TelegramSources::History.new(base).collect
  puts JSON.pretty_generate(archive: files.filename, errors: files.errors, outstanding: files.pending)
  exit 1 unless files.errors.empty?
  exit if action == "check"
  folder = File.join(File.realpath(base), TelegramSources::HistoryInputs::BASE)
  abort "Unsafe archive folder" unless File.realpath(folder) == folder
  path = File.join(folder, files.filename)
  files.write(path) if action == "trial"
  abort "Unexpected archive path" unless File.realpath(path) == path && !File.symlink?(path)
  files.verify(path)
  puts "#{Digest::SHA256.file(path)}  #{File.basename(path)}"
end
