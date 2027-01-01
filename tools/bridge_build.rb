# frozen_string_literal: true

require "digest"
require "json"
require_relative "bridge_sources"

module BridgeBuild
  ROOT = BridgeSources::ROOT
  LEDGER = File.join(__dir__, "bridge_builds.json")
  GO = "go1.27.5"
  SERVICES = %w[whatsapp messenger telegram].freeze
  TARGETS = {
    "windows-x64" => %w[windows amd64], "osx-arm64" => %w[darwin arm64],
    "windows-arm64" => %w[windows arm64], "linux-x64" => %w[linux amd64],
    "linux-arm64" => %w[linux arm64]
  }.freeze
  FLAGS = %w[-mod=readonly -buildvcs=false -trimpath -ldflags].push("-s -w").freeze
  VOICE = %w[-modfile=../../tmp/voice/voice.mod -overlay=../../tmp/voice/overlay.json -tags egk_voice].freeze
  module_function

  def path(service, target)
    extension = TARGETS.fetch(target).first == "windows" ? ".exe" : ""
    File.join("bin", target, service == "telegram" ? "telegram" : "", "egc-#{service}#{extension}")
  end

  def source_digest(service, files, root: ROOT)
    raise ArgumentError unless SERVICES.include?(service)
    prefixes = ["bridge/#{service}/"]
    prefixes << "bridge/sessionvault/" unless service == "telegram"
    prefixes.push("tools/voice/", "tools/voice_overlay.rb") if service == "whatsapp"
    selected = files.select do |file|
      file.start_with?(*prefixes) && file.end_with?(".go", ".s", ".mod", ".sum", ".rb") && !file.end_with?("_test.go")
    end
    raise "Missing bridge inputs" unless selected.include?("bridge/#{service}/go.mod")
    rows = selected.sort.map { |file| [file, Digest::SHA256.file(File.join(root, file)).hexdigest] }
    Digest::SHA256.hexdigest(JSON.generate(rows))
  end

  def recipe(service, target, digest)
    os, arch = TARGETS.fetch(target)
    { "sources" => digest, "toolchain" => GO, "os" => os, "arch" => arch, "cgo" => "0",
      "flags" => FLAGS + (service == "whatsapp" ? VOICE : []) }
  end

  def verify!(target, binaries, records: JSON.parse(File.binread(LEDGER)), files: BridgeSources.inputs, root: ROOT)
    SERVICES.each do |service|
      file = path(service, target)
      expected = recipe(service, target, source_digest(service, files, root: root))
      unless records.fetch(file) == expected.merge("sha256" => binaries.fetch(file))
        raise "Rebuild #{service} for #{target}. Bridge inputs, build settings or executable have changed."
      end
    end
    true
  end

  def compile(output)
    require "fileutils"
    require_relative "voice_overlay"
    raise "Unexpected Go version" unless IO.popen(["go", "env", "GOVERSION"], &:read).strip == GO
    raise "Use the pinned voice dependencies" if ENV.key?("EGK_VOICE_MOD")
    output = File.expand_path(output)
    raise "Use a new output directory" if File.exist?(output)
    FileUtils.mkdir_p(output)
    files = BridgeSources.inputs
    records = {}
    VoiceOverlay.generate(File.join(ROOT, "tmp/voice"))
    SERVICES.each do |service|
      folder = File.join(ROOT, "bridge", service)
      system("go", "mod", "verify", chdir: folder, exception: true)
    end
    TARGETS.each_key do |target|
      SERVICES.each do |service|
        file = path(service, target)
        destination = File.join(output, file)
        FileUtils.mkdir_p(File.dirname(destination))
        record = recipe(service, target, source_digest(service, files))
        env = { "GOOS" => record["os"], "GOARCH" => record["arch"], "CGO_ENABLED" => record["cgo"],
          "GOWORK" => "off", "GOENV" => "off", "GOTOOLCHAIN" => "local", "GOFLAGS" => "", "GOEXPERIMENT" => "" }
        system(env, "go", "build", *record["flags"], "-o", destination, ".",
          chdir: File.join(ROOT, "bridge", service), exception: true)
        raise "Source changed while compiling #{file}" unless record["sources"] == source_digest(service, BridgeSources.inputs)
        records[file] = record.merge("sha256" => Digest::SHA256.file(destination).hexdigest)
        File.binwrite(File.join(output, File.basename(LEDGER)), JSON.pretty_generate(records) + "\n")
        puts "Verified inputs for #{file}"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  abort "Usage: ruby tools/bridge_build.rb NEW_OUTPUT_DIRECTORY" unless ARGV.size == 1
  BridgeBuild.compile(ARGV.first)
end
