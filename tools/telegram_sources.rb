# frozen_string_literal: true

# Independent source archive, never added to an installer by this script.
# See telegram-sources/README.md. No network, toolchain or client invocation.
require "digest"
require "json"
require "open3"
require "stringio"
require "tempfile"
require "zip"
require_relative "application_sources"
require_relative "telegram-sources/inputs"
require_relative "telegram-sources/recipes"

module TelegramSources
  ROOT = File.expand_path("..", __dir__)
  DOCS = File.join(__dir__, "telegram-sources")
  LEGACY = "1617337d271be56aa40d05a0a809cfb3a0af954f"
  ORIGINAL_DLL = "b5396757e047616d008ef385dcc39cd09b276f745fc2e7610e470ef9660567ea"
  PATCH = "bridge/telegram/patches/ntgcalls-3.0.7-cisco.patch"
  BUILD = "bridge/telegram/build_ntgcalls_arm64.ps1"
  BRIDGE = %r{\Abridge/(?:BUILDING\.md|telegram/(?:\w+\.(?:s|go)|go\.(?:mod|sum)|BUILDING\.md))\z}
  Entry = Data.define(:size, :hash, :path, :bytes)

  class Collection
    include Inputs
    include Recipes

    attr_reader :errors, :pending, :filename

    def initialize(base, legacy: false)
      @base = File.expand_path(base)
      @legacy = legacy
      @files, @names, @errors, @pending = {}, {}, [], []
    end

    def check(label)
      yield
    rescue StandardError => e
      @errors << "#{label}: #{e.message}"
    end

    def checked_file(root, relative, expected = nil)
      path = File.expand_path(relative, root)
      raise "Not a regular input" unless File.file?(path) && !File.symlink?(path) && File.size?(path)
      raise "Unexpected path" unless File.realpath(path) == File.realpath(root) + "/" + relative
      raise "SHA-256 mismatch" if expected && Digest::SHA256.file(path).hexdigest != expected
      path
    end

    def add(name, entry)
      components = name.split("/", -1)
      unsafe = components.any? do |part|
        !part.match?(/\A[\w.@+-]+\z/) || part.end_with?(".") || part.match?(/\A(?:aux|con|prn|nul|com\d|lpt\d)(?:\.|\z)/i)
      end
      raise "Invalid source path" if components.empty? || unsafe
      raise "Duplicate #{name}" if @names.key?(name.downcase)
      @names[name.downcase] = true
      @files[name] = entry
    end

    def file(name, root, relative, expected)
      path = checked_file(root, relative, expected)
      add(name, Entry.new(File.size(path), expected, path, nil))
      path
    end

    def text(name, bytes)
      bytes = bytes.dup.force_encoding("UTF-8")
      raise "Invalid text #{name}" unless bytes.valid_encoding? && !bytes.empty? && !bytes.include?("\0")
      if bytes.match?(%r{(?:\b[a-z]:[\\/]Users[\\/]|/(?:home|Users)/[^\s/]+/|-----BEGIN [\w ]*PRIVATE KEY-----)}i)
        raise "Review private data in #{name}"
      end
      add(name, Entry.new(bytes.bytesize, Digest::SHA256.hexdigest(bytes), nil, bytes.b.freeze))
    end

    def data(name) = @files.fetch(name).bytes

    def git(*args)
      output, status = Open3.capture2("git", *args, chdir: ROOT, binmode: true)
      raise "Git input unavailable" unless status.success?
      output
    end

    def legacy_bridge
      # Fixed commit and explicit paths, no Git history or installer binaries.
      bytes = git("archive", "--format=zip", LEGACY, "--", "bridge/telegram", "bridge/BUILDING.md",
                  "src/bin/windows-x64/telegram/licenses/ntgcalls-notices.txt")
      Zip::File.open_buffer(StringIO.new(bytes)) do |zip|
        zip.each do |entry|
          next if entry.directory?
          name = entry.name
          name = "licenses/windows-x64/ntgcalls-notices.txt" if name.end_with?("/ntgcalls-notices.txt")
          raise "Unreviewed legacy file" unless BRIDGE.match?(name) || name == "licenses/windows-x64/ntgcalls-notices.txt"
          text(name, zip.read(entry))
        end
      end
      raise "Wrong legacy library" unless data("bridge/telegram/ntg_abi_windows_amd64.go").include?(ORIGINAL_DLL)
      notices = data("licenses/windows-x64/ntgcalls-notices.txt")
      ["FFmpeg | 9.0.2", "Opus | 1.6.1", "OpenH264 | 2.7.0", "nv-codec-headers | 13.1.15.0"].each do |pin|
        raise "Changed historical notices" unless notices.include?(pin)
      end
      @pending.concat([
        "The original Windows x64 DLL has no independently reproduced build here.",
        "Missing pinned vendor toolchain and native build recipes for the legacy DLL.",
        "Missing nv-codec-headers 13.1.15.0 and legacy OpenH264 2.7.0 static build inputs.",
        "The vendor's FFmpeg 9.0.2 source tree has not been compared with this release tarball."
      ])
      @profile = {version: "0.6.40", revision: LEGACY, targets: {"windows-x64" => 70},
                  original_dll: ORIGINAL_DLL, recipe: "vendor"}
    end

    def current_bridge
      paths = %w[bridge/BUILDING.md bridge/telegram]
      tracked = git("ls-files", "-z", "--", *paths).split("\0")
      sources = Dir.glob(%w[bridge/BUILDING.md bridge/telegram/*], base: ROOT).grep(BRIDGE)
      sources += [BUILD, PATCH]
      @pending << "Stage and review all bridge inputs." unless sources.sort == tracked.sort
      @pending << "Commit the reviewed bridge sources." unless git("diff", "--name-only", "HEAD", "--", *paths).empty?
      sources.each do |name|
        check(name) { text(name, File.binread(checked_file(ROOT, name))) }
      end
      check("standalone bridge") do
        raise "Review Go module replacements" if data("bridge/telegram/go.mod").match?(/^\s*replace\b/)
      end
      check("NTgCalls recipe") do
        script = data(BUILD)
        raise "Missing Cisco patch" unless data(PATCH).include?("ntg_egk_set_openh264")
        raise "Missing patch invocation" unless script.include?(File.basename(PATCH))
        raise "Unexpected OpenH264 build" if script.match?(/^\s*openh264 = 'openh264'/i)
      end
      app = JSON.parse(File.binread(File.join(ROOT, "src/__app.rb")).match(/\A=begin Elten3AppInfo\r?\n(.*?)\r?\n=end Elten3AppInfo/m)[1])
      raise "Invalid version" unless app.fetch("version").match?(/\A\d+\.\d+\.\d+\z/)
      targets = %w[windows-x64 windows-arm64].to_h do |target|
        [target, Integer(app.fetch("build_id")) + app.fetch("platforms").index(target)]
      end
      @profile = {version: app.fetch("version"), targets: targets, recipe: "windows-audio"}
      release_inputs(targets.keys)
    end

    def release_inputs(targets)
      require_relative "../src/lib/communicator/telegram_build"
      @profile[:binaries] = {}
      targets.each do |target|
        files = Communicator::TelegramBuild::BY_TARGET.fetch(target)
        if [nil, ORIGINAL_DLL].include?(files["ntgcalls.dll"])
          @pending << "#{target} requires the new NTgCalls DLL and application pins."
          next
        end
        files.each do |name, pin|
          check("#{target}/#{name}") { checked_file(ROOT, "src/bin/#{target}/telegram/#{name}", pin) }
        end
        @profile[:binaries][target] = files
        path = "src/bin/#{target}/telegram/licenses/ntgcalls-notices.txt"
        check(path) do
          notice = File.binread(checked_file(ROOT, path))
          raise "Review #{target} notices" unless notice.include?("FFmpeg 9.0.3") && notice.include?("1.6.1") && notice.match?(/Cisco/i)
          text("licenses/#{target}/ntgcalls-notices.txt", notice)
        end
      end
    end

    def collect(trial:)
      check("bridge") { @legacy ? legacy_bridge : current_bridge }
      check("Go cache") { go_modules }
      upstream
      check("portable recipes") { recipes } unless @legacy
      %w[main.go go.mod go.sum receive_windows_arm64.s BUILDING.md].each do |name|
        check(name) { data("bridge/telegram/#{name}") }
      end
      check("licences") do
        file(ApplicationSources::GPL, ROOT, "src/#{ApplicationSources::GPL}", ApplicationSources::GPL_SHA256)
        file("licenses/lgpl-3.txt", ROOT, "src/bin/linux-x64/telegram/licenses/ntgcalls.txt", "e3a994d82e644b03a792a930f574002658412f62407f5fee083f2555c5f23118")
        unless @legacy
          file("licenses/openh264.txt", ROOT, "src/licenses/openh264.txt", "efcf0d8f2bcae17d7d2ba8c5d36798d3c55ab8e638578ede4d03bc49ef508f4f")
        end
        text("licenses/tdlib.txt", File.binread(checked_file(ROOT, "src/licenses/tdlib.txt")))
      end
      check("guide") do
        guide = @legacy ? "legacy.md" : "windows.md"
        text("README.md", File.binread(checked_file(DOCS, guide)))
        text("prepare.ps1", File.binread(checked_file(DOCS, "prepare.ps1"))) unless @legacy
      end
      return self unless @errors.empty?

      @profile[:trial] = trial
      @profile[:outstanding] = @pending
      @profile[:scope] = "Source materials only. No certification of licensing, reproducibility or runtime operation."
      text("profile.json", JSON.pretty_generate(@profile) + "\n")
      text("SHA256SUMS", @files.sort.map { |name, item| "#{item.hash}  #{name}\n" }.join)
      suffix = @legacy ? "windows-x64" : "windows"
      @filename = "egk-telegram-#{@profile[:version]}-#{@profile[:targets].values.join('-')}-#{suffix}-sources#{'-trial' if trial}.zip"
      self
    end

    def each_input(&block)
      raise "Incomplete collection" unless @errors.empty? && @pending.empty?
      @files.sort.each(&block)
    end

    def write(path)
      raise "Existing destination" if File.exist?(path) || File.symlink?(path)
      Tempfile.create([".telegram-", ".zip"], File.dirname(path)) do |tmp|
        tmp.close
        Zip::OutputStream.open(tmp.path) do |zip|
          @files.sort.each do |name, item|
            method = name.end_with?(".zip", ".xz", ".gz") ? Zip::Entry::STORED : Zip::Entry::DEFLATED
            zip.put_next_entry(name, nil, nil, method)
            if item.path
              File.open(item.path, "rb") do |io|
                while (chunk = io.read(256 * 1024))
                  zip.write(chunk)
                end
              end
            else
              zip.write(item.bytes)
            end
          end
        end
        verify(tmp.path)
        File.rename(tmp.path, path)
      end
    end

    def verify(path)
      Zip::File.open(path) do |zip|
        raise "Unexpected ZIP entries" unless zip.entries.map(&:name).sort == @files.keys.sort
        zip.each do |entry|
          item = @files.fetch(entry.name)
          raise "Wrong size or type: #{entry.name}" unless entry.file? && entry.size == item.size
          digest = Digest::SHA256.new
          entry.get_input_stream do |io|
            remaining = item.size
            while (chunk = io.read(256 * 1024))
              raise "Oversized entry" if (remaining -= chunk.bytesize).negative?
              digest << chunk
            end
            raise "Truncated entry" unless remaining.zero?
          end
          raise "ZIP content mismatch: #{entry.name}" unless digest.hexdigest == item.hash
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  legacy = ARGV.delete("--legacy")
  action, base, archive = ARGV
  unless %w[check trial create verify].include?(action) && ARGV.length == (action == "verify" ? 3 : 2)
    abort "Usage: ruby tools/telegram_sources.rb check|trial|create|verify BASE [ARCHIVE] [--legacy]"
  end
  trial = action == "trial" || (action == "verify" && archive.end_with?("-trial.zip"))
  files = TelegramSources::Collection.new(base, legacy: legacy).collect(trial: trial)
  puts JSON.pretty_generate(archive: files.filename, errors: files.errors, outstanding: files.pending)
  exit 1 unless files.errors.empty? && (trial || files.pending.empty?)
  exit if action == "check"
  if action == "verify"
    files.verify(archive)
  else
    root = trial ? File.expand_path(base) : TelegramSources::ROOT
    folder = File.join(root, trial ? "sources" : "Builds")
    Dir.mkdir(folder) unless File.exist?(folder)
    abort "Unsafe output folder" unless File.realpath(folder) == File.realpath(root) + "/" + File.basename(folder)
    archive = File.join(folder, files.filename)
    files.write(archive)
  end
  puts "#{Digest::SHA256.file(archive)}  #{File.basename(archive)}"
end
