# frozen_string_literal: true

# Explicit network integration check. Do not run during app startup or the
# offline test suite. Reconstruct the ZIP exactly as in the signed client.
require "net/http"
require "tmpdir"
require "fileutils"
require_relative "telegram_sources"
require_relative "source_delivery"
require_relative "../src/lib/communicator/inbox"
require_relative "../src/lib/communicator/document"

module Programs
  def self.platform_target = "windows-x64"
end

class DownloadCheck
  def initialize(root)
    @root = root
  end

  def build_id = "check"
  def asset_path(name) = File.join(@root, name)
  def raise_if_cancelled! = nil
end

base = ARGV.fetch(0)
$stdout.sync = true
abort "Expected --fetch" unless ARGV[1] == "--fetch"
targets = ARGV.drop(2)
targets = Communicator::TelegramBuild::BY_TARGET.keys.uniq { |target| SourceDelivery.downloads(target) } if targets.empty?
abort "Unexpected platform" unless (targets - Communicator::TelegramBuild::BY_TARGET.keys).empty?
targets.uniq.each do |target|
  Dir.mktmpdir("egk-source-check-") do |dir|
    host = DownloadCheck.new(dir)
    inputs = [SourceDelivery::ENTRY]
    inputs << SourceDelivery::RECIPE if SourceDelivery.recipe(target) == SourceDelivery::RECIPE
    inputs.each do |name|
      FileUtils.mkdir_p(File.dirname(host.asset_path(name)))
      FileUtils.copy_file(File.join(BridgeSources::ROOT, "src", name), host.asset_path(name))
    end
    FileUtils.mkdir_p(File.dirname(host.asset_path(BridgeSources::ARCHIVE)))
    SourceDelivery.stage!(dir, target)
    scope = Module.new
    scope.const_set(:Communicator, Module.new)
    %i[LocalFile LocalExport Document DownloadedFile VERSION].each do |name|
      scope::Communicator.const_set(name, Communicator.const_get(name))
    end
    scope::Communicator.define_singleton_method(:binary_target) { target }
    scope.module_eval(File.read(host.asset_path(SourceDelivery::ENTRY), encoding: "UTF-8"), SourceDelivery::ENTRY)
    service = scope::Communicator::SourceMaterials.new(host)
    def service.request(uri, &block)
      super(uri) do |reply|
        puts "#{uri.host} #{uri.path.split('/').last} #{reply.code}"
        block.call(reply)
      end
    end
    sources = service.save_bridges(dir)
    raise "Bridge archive mismatch" unless FileUtils.compare_file(sources, host.asset_path(BridgeSources::ARCHIVE))
    archive = service.download(dir, host)
    if service.windows_recipe?
      kit = TelegramSources::Collection.new(base).collect(trial: false)
      raise (kit.errors + kit.pending).join if kit.errors.any? || kit.pending.any?
      kit.verify(archive)
    else
      Zip::File.open(archive) do |zip|
        files = SourceDelivery.downloads(target)
        expected = files.transform_values(&:last)
        expected["README.txt"] = Digest::SHA256.hexdigest(zip.read("README.txt"))
        files.each { |name, (url, _, _)| raise name unless zip.read("README.txt").include?("#{name}  #{url}\n") }
        raise "Unexpected files" unless zip.entries.map(&:name).sort == (expected.keys + ["SHA256SUMS"]).sort
        hashes = expected.except("README.txt")
        raise "Unexpected source manifest" unless zip.read("SHA256SUMS").lines.sort == hashes.map { |name, pin| "#{pin}  #{name}\n" }.sort
        expected.each do |name, hash|
          digest = Digest::SHA256.new
          zip.get_input_stream(name) do |io|
            while (chunk = io.read(65536))
              digest.update(chunk)
            end
          end
          raise name unless digest.hexdigest == hash && (!files.key?(name) || zip.get_entry(name).size == files.fetch(name)[1])
        end
      end
    end
    puts "Checked #{target} #{File.size(archive)} bytes"
  end
end
