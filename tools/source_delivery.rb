# frozen_string_literal: true

require "digest"
require "json"
require_relative "application_sources"
require_relative "bridge_sources"
require_relative "telegram-sources/posix_inputs"
require_relative "../src/lib/communicator/source_materials"
require_relative "../src/lib/communicator/telegram_voice_library"
require_relative "../src/lib/communicator/telegram_build"

module SourceDelivery
  GENERATED = [BridgeSources::ARCHIVE, ApplicationSources::ARCHIVE].freeze
  RECIPE = "licenses/telegram-recipe.zip"
  ENTRY = ApplicationSources::CATALOGUE
  ROOT = BridgeSources::ROOT
  TG = TelegramSources::Inputs
  POSIX = TelegramSources::PosixInputs
  NTG = "https://codeload.github.com/pytgcalls/ntgcalls/zip/6cbf3c5404e00f72dcefb85c6b8fb856f7078557"
  SYS = "golang.org/x/sys"
  SYS_ZIP = "#{SYS}/@v/#{TG::MODULES.fetch(SYS).first}.zip"
  BOOST = "boost-1.92.0-b2-nodocs.tar.gz"
  OPUS = "opus-1.6.1.tar.gz"

  module_function

  def recipe(target)
    build = Communicator::TelegramBuild
    raise ArgumentError, target unless build.calls_available?(target)
    return RECIPE if target.start_with?("windows-")
    posix_recipe(target, Communicator::TelegramVoiceLibrary.pin(target))
  end

  def posix_recipe(target, pin)
    vendor = POSIX::VENDOR.fetch(target)
    raise "Review source inputs for #{target}" unless vendor == pin
    nil
  end

  def assets(target) = (GENERATED + [recipe(target)]).compact.sort

  def downloads(target)
    catalogue(target, recipe(target))
  end

  def catalogue(target, profile)
    files = {
      "upstream/ntgcalls-3.0.7.zip" => [NTG, 10_952_465, TG::UPSTREAM.fetch("fetch/ntgcalls.zip").last],
      "media-work/#{OPUS}" => ["https://downloads.xiph.org/releases/opus/#{OPUS}", 10_472_813, TG::UPSTREAM.fetch("media-work/#{OPUS}").last],
      "boost-work/#{BOOST}" => ["https://github.com/boostorg/boost/releases/download/boost-1.92.0/#{BOOST}", 73_484_649, TG::UPSTREAM.fetch("boost-work/#{BOOST}").last]
    }
    version, size, pins = profile ? ["9.0.3", 12_088_292, TG::WINDOWS] : ["9.0.2", 12_040_788, TG::LEGACY_FFMPEG]
    ffmpeg = "ffmpeg-#{version}.tar.xz"
    files["media-work/#{ffmpeg}"] = ["https://ffmpeg.org/releases/#{ffmpeg}", size, pins.fetch("media-work/#{ffmpeg}").last]
    if profile == RECIPE
      files["go-proxy/#{SYS_ZIP}"] = ["https://proxy.golang.org/#{SYS_ZIP}", 2_122_536, TG::MODULES.fetch(SYS)[1]]
    else
      files.merge!(POSIX.references(target))
    end
    files
  end

  # Generate only the small, reviewed, local part. The other entries are
  # reconstructed from egk-bridges.zip and the release-pinned downloads.
  def prepare(base)
    require_relative "telegram_sources"
    collection = TelegramSources::Collection.new(base).collect(trial: false)
    issues = collection.errors + collection.pending
    raise issues.join("\n") unless issues.empty?
    remote = downloads("windows-x64")
    local = BridgeSources.inputs
    buffer = Zip::OutputStream.write_buffer do |zip|
      collection.each_input do |name, item|
        if remote.key?(name)
          raise name unless remote.fetch(name).last(2) == [item.size, item.hash]
          next
        end
        next if local.include?(name)
        raise name if name.start_with?("bridge/") || item.size > 400_000
        zip.put_next_entry(name)
        zip.write(item.path ? File.binread(item.path) : item.bytes)
      end
    end
    raise "Unexpected recipe size" if buffer.size > 800_000
    verify_recipe(buffer.string)
    path = File.join(ROOT, "src", RECIPE)
    raise "Unsafe destination" if File.symlink?(path) || (File.exist?(path) && File.stat(path).nlink != 1)
    File.binwrite(path, buffer.string)
    puts "Checked #{buffer.size} recipe bytes for #{collection.filename}"
  end

  def verify_recipe(bytes)
    require "zip"
    app = JSON.parse(File.binread(File.join(ROOT, "src/__app.rb"))[/\A=begin Elten3AppInfo\r?\n(.*?)\r?\n=end Elten3AppInfo/m, 1])
    targets = app.fetch("platforms").grep(/\Awindows-/).to_h { |t| [t, app.fetch("build_id") + app.fetch("platforms").index(t)] }
    bridges = BridgeSources.inputs
    Zip::File.open_buffer(StringIO.new(bytes)) do |zip|
      profile = JSON.parse(zip.read("profile.json"))
      raise "Refresh the Windows source recipe" unless profile.fetch("version") == app.fetch("version") &&
        profile.fetch("targets") == targets && !profile.fetch("trial") && profile.fetch("outstanding").empty? &&
        profile.fetch("binaries") == Communicator::TelegramBuild::BY_TARGET.slice(*targets.keys)
      {"README.md" => "windows.md", "prepare.ps1" => "prepare.ps1"}.each do |name, source|
        raise name unless zip.read(name).b == File.binread(File.join(__dir__, "telegram-sources", source))
      end
      pins = {}
      zip.read("SHA256SUMS").each_line(chomp: true) do |line|
        hash, name = line.split("  ", 2)
        raise "Unexpected recipe entry" if pins.key?(name) || !hash.match?(/\A[0-9a-f]{64}\z/) ||
          !name || !name.split("/", -1).all? { |part| part.match?(/\A[\w@][\w.@+-]*\z/) }
        pins[name] = hash
      end
      remote = downloads("windows-x64")
      local = pins.keys & bridges
      raise "Incorrect recipe" unless (remote.keys - pins.keys).empty? &&
        (zip.entries.map(&:name) + local + remote.keys).sort == (pins.keys + ["SHA256SUMS"]).sort
      pins.each do |name, pin|
        actual = if remote.key?(name)
          remote.fetch(name).last
        elsif local.include?(name)
          Digest::SHA256.file(File.join(ROOT, name)).hexdigest
        else
          Digest::SHA256.hexdigest(zip.read(name))
        end
        raise "Source mismatch: #{name}" unless pin == actual
      end
      return local
    end
  end

  def verify_installer_sources!(target, code_files, names)
    archives = assets(target)
    raise "Unexpected source archives" unless names.sort == archives
    catalogue = code_files.fetch(ENTRY)
    ApplicationSources.verify_licence!(yield ApplicationSources::GPL)
    archives.each do |name|
      bytes = yield name
      digest = Digest::SHA256.hexdigest(bytes)
      unless catalogue.match?(/#{Regexp.escape(name.inspect)}\s*=>\s*#{digest.inspect}/)
        raise "Source archive not pinned by this client"
      end
      ApplicationSources.verify!(bytes, code_files: code_files) if name == ApplicationSources::ARCHIVE
    end
    true
  end

  def stage!(directory, target)
    BridgeSources.create(File.join(directory, BridgeSources::ARCHIVE))
    ApplicationSources.create(File.join(directory, ApplicationSources::ARCHIVE))
    profile = recipe(target)
    remote = catalogue(target, profile)
    local = case profile
    when RECIPE then verify_recipe(File.binread(File.join(directory, RECIPE)))
    else []
    end
    pins = assets(target).to_h { |name| [name, Digest::SHA256.file(File.join(directory, name)).hexdigest] }
    config = [pins, local, remote]
    path = File.join(directory, ENTRY)
    code = File.binread(path)
    raise "Missing source catalogue marker" unless code.sub!("CATALOGUE = nil") { "CATALOGUE = #{config.inspect}.freeze" }
    File.binwrite(path, code)
  end
end

SourceDelivery.prepare(ARGV.fetch(0)) if $PROGRAM_NAME == __FILE__
