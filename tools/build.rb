require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require_relative "binary_architecture"
require_relative "bridge_sources"
require_relative "bridge_build"
require_relative "source_delivery"
require_relative "telegram_credentials"
require_relative "../src/lib/communicator/whatsapp_build"
require_relative "../src/lib/communicator/whisper_build"
require_relative "../src/lib/communicator/messenger_build"
require_relative "../src/lib/communicator/telegram_build"

module EgkBuild
  ROOT = File.expand_path("..", __dir__)
  SOURCE = File.join(ROOT, "src")
  OUTPUT = File.join(ROOT, "Builds")
  TARGETS = %w[windows-x64 osx-arm64 windows-arm64 linux-x64 linux-arm64].freeze
  LICENSES = %w[go-mpl-2.0 go-notices go-third-party messenger-notices gpl3 openssl sqlcipher tdlib zlib openh264].freeze
  MANIFEST = /\A=begin Elten3AppInfo\r?\n(.*?)\r?\n=end Elten3AppInfo/m

  module_function

  def binaries(target)
    raise ArgumentError unless TARGETS.include?(target)
    suffix = target.start_with?("windows-") ? ".exe" : ""
    telegram = Communicator::TelegramBuild::BY_TARGET.fetch(target)
    if target.start_with?("linux-") && !telegram.empty? && telegram.keys.sort != %w[egc-telegram libtdjson.so]
      raise "Incomplete or unexpected Telegram files for #{target}"
    end
    files = telegram.transform_keys { |name| "telegram/#{name}" }
    if target == "windows-x64"
      Communicator::WhisperBuild::WINDOWS_X64.each { |name, digest| files["whisper/#{name}"] = digest }
    end
    files["egc-whatsapp#{suffix}"] = Communicator::WhatsAppBuild::DIGESTS.fetch(target)
    files["egc-messenger#{suffix}"] = Communicator::MessengerBuild::DIGESTS.fetch(target)
    files.transform_keys { |name| "bin/#{target}/#{name}" }
  end

  def assets(target)
    local = case target
    when "windows-x64", "osx-arm64", "linux-x64", "linux-arm64" then %w[ntgcalls ntgcalls-notices]
    when "windows-arm64" then %w[libcxx libunwind sqlcipher ntgcalls ntgcalls-notices]
    else []
    end
    extra = target == "windows-x64" ? ["licenses/whisper.txt"] : []
    SourceDelivery.assets(target) + extra + binaries(target).keys + (LICENSES - local).map { |name| "licenses/#{name}.txt" } +
      local.map { |name| "bin/#{target}/telegram/licenses/#{name}.txt" }
  end

  def source_asset(name) = File.join(SOURCE, name)

  def sources
    entry = File.read(File.join(SOURCE, "__app.rb"), encoding: "UTF-8")
    paths = ApplicationSources.ruby_paths(entry)
    raise "Unexpected Ruby sources" unless paths.sort == Dir.glob("**/*.rb", base: SOURCE).sort
    paths
  end

  def stage(target, directory)
    checksums = binaries(target)
    BridgeBuild.verify!(target, checksums)
    (sources + assets(target) - SourceDelivery::GENERATED).each do |name|
      source = source_asset(name)
      raise "Unexpected file: #{name}" unless File.file?(source) && !File.symlink?(source)
      destination = File.join(directory, name)
      FileUtils.mkdir_p(File.dirname(destination))
      FileUtils.copy_file(source, destination)
      next unless checksums.key?(name)
      raise "Checksum mismatch: #{name}" unless Digest::SHA256.file(destination).hexdigest == checksums.fetch(name)
      File.open(destination, "rb") { |io| EgkBinaryArchitecture.check!(io, target, name) }
    end
    ApplicationSources.verify_licence!(File.binread(File.join(directory, ApplicationSources::GPL)))
    SourceDelivery.stage!(directory, target)
    entry = File.join(directory, "__app.rb")
    code = File.read(entry, encoding: "UTF-8")
    EgkTelegramCredentials.stage!(directory)
    manifest = JSON.parse(code.match(MANIFEST)[1])
    raise "Unexpected platform list" unless manifest["platforms"] == TARGETS
    manifest["build_id"] = manifest.fetch("build_id") + TARGETS.index(target)
    manifest["platforms"] = [target]
    code.sub!(MANIFEST) { "=begin Elten3AppInfo\n#{JSON.pretty_generate(manifest)}\n=end Elten3AppInfo" }
    File.binwrite(entry, code)
    sources.each do |name|
      path = File.join(directory, name)
      text = File.binread(path).force_encoding("UTF-8")
      raise "Invalid encoding: #{name}" unless text.valid_encoding? && !text.start_with?("\uFEFF")
      RubyVM::InstructionSequence.compile(text, name)
    end
    manifest
  end

  def verify(file, directory, manifest)
    target = manifest.fetch("platforms").fetch(0)
    info = Programs.setup_package_info(file)
    entry = info.fetch(:entry)
    raise "Manifest mismatch" unless info[:payload] == manifest.merge("entry" => entry)
    Zip::File.open(file) do |zip|
      expected = assets(target) + ["__manifest.json", entry]
      raise "Unexpected setup contents" unless zip.entries.map(&:name).sort == expected.sort
      checksums = binaries(target)
      assets(target).each do |name|
        bytes = zip.read(name)
        raise "Asset mismatch: #{name}" unless bytes == File.binread(File.join(directory, name))
        next unless checksums.key?(name)
        raise "Packaged checksum mismatch: #{name}" unless Digest::SHA256.hexdigest(bytes) == checksums.fetch(name)
        EgkBinaryArchitecture.check!(StringIO.new(bytes), target, name)
      end
      payload = "#{file}.eltenapp"
      File.binwrite(payload, zip.read(entry))
      app = Programs::EltenAppPackage.new(payload)
      raise "Missing signature or wrong manifest" unless app.signature_info && app.manifest.raw == manifest
      raise "Unexpected embedded content" unless [app.native_files, app.language_files, app.sound_files].all?(&:empty?)
      raise "Source list mismatch" unless app.code_files.keys.sort == sources.sort
      SourceDelivery.verify_installer_sources!(target, app.code_files, zip.entries.map(&:name).grep(%r{\Alicenses/[^/]+\.zip\z}i)) do |name|
        zip.read(name)
      end
      app.code_files.each do |name, bytes|
        raise "Source mismatch: #{name}" unless bytes.b == File.binread(File.join(directory, name))
      end
    end
  end

  def build(elten, certificate, key, targets: TARGETS)
    raise ArgumentError, "Invalid build targets" if targets.empty? || targets.uniq != targets || !(targets - TARGETS).empty?
    if File::ALT_SEPARATOR
      target = RbConfig::CONFIG.fetch("host_cpu").match?(/aarch64|arm64/i) ? "windows-arm64" : "windows-x64"
      system(RbConfig.ruby, File.join(__dir__, "check_windows_update.rb"), elten, target, exception: true)
    end
    require "zip"
    require "zstd-ruby"
    require File.join(elten, "src/eapi/program")
    FileUtils.mkdir_p(OUTPUT)
    Dir.mktmpdir("egk-", OUTPUT) do |tmp|
      files = targets.map do |target|
        directory = File.join(tmp, target)
        manifest = stage(target, directory)
        name = "Elten Global Communicator #{manifest.fetch('version')} #{target}.eltsetup"
        raise "File already exists: #{name}" if File.exist?(File.join(OUTPUT, name))
        file = File.join(tmp, name)
        Dir.chdir(elten) do
          system(RbConfig.ruby, "tools/build-eltsetup.rb", "--cert", certificate, "--key", key, directory, file, exception: true)
          verify(file, directory, manifest)
        end
        puts "#{target}  #{File.size(file)}  #{Digest::SHA256.file(file)}"
        file
      end
      files.each { |file| File.rename(file, File.join(OUTPUT, File.basename(file))) }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  abort "Usage: ruby tools/build.rb ELTEN_SOURCE CERTIFICATE KEY [TARGET ...]" unless ARGV.length >= 3
  paths = ARGV.shift(3).map { |path| File.expand_path(path) }
  EgkBuild.build(*paths, targets: ARGV.empty? ? EgkBuild::TARGETS : ARGV)
end
