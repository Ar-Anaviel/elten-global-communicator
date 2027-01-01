# frozen_string_literal: true

module Communicator
  # Optional runtime for Telegram calls. The signed client selects both the
  # archive and the only entry that may be installed from it.
  class TelegramVoiceLibrary
    include VerifiedDownload

    RELEASE = "3.0.7"
    BASE = "https://github.com/pytgcalls/ntgcalls/releases/download/v#{RELEASE}/"
    Package = Data.define(:platform, :archive_size, :archive_pin, :name, :size, :pin)
    PACKAGES = {
      "osx-arm64" => Package.new("macos-arm64", 13_338_886,
        "3977496e1e497924991fec215d32fdf3c35545959f4bb622fefb6bd6467d9b70",
        "libntgcalls.dylib", 37_269_200,
        "50e57e657fd97bf2f58fe3ef42b28db8e3192a15d82f641af7c1712f6f386391"),
      "linux-x64" => Package.new("linux-x86_64", 41_794_669,
        "817bf6e070d96117ed3d9e96f61be1f922e699104ed9ab47a59e3b22dc1d2d6a",
        "libntgcalls.so", 129_684_160,
        "8e56eb9c49af9d73202ceb954db4cf642f8a0ae5cca70f016237c2b227edcf56"),
      "linux-arm64" => Package.new("linux-arm64", 37_465_290,
        "7ef80b08045c0c2f1d114b745b8bb50306ef34f27bf7682894c4d5aad7625c81",
        "libntgcalls.so", 115_042_608,
        "418e5ae805a6a2fd8775c6b36d44f99bc8b4484af57d7b169a82218e2fabb86c")
    }.freeze

    def self.optional?(target) = PACKAGES.key?(target)
    def self.pin(target) = PACKAGES[target]&.pin

    def initialize(host, target = Communicator.binary_target)
      @host = host
      @target = target.dup.freeze
      @package = PACKAGES[target]
    end

    def megabytes = @package ? (@package.archive_size + 999_999) / 1_000_000 : 0

    # Cheap UI hint only. The launch path must always use verified_directory.
    def available?
      !!(@package && installed?(directory))
    rescue SystemCallError, IOError, IntegrityError => e
      Diagnostics.current&.log&.detail(:td_library, :unavailable, network: :telegram,
        td_step: :voice_check, phase: :before, handled: true, error: e)
      false
    end

    def verified_directory(token = nil)
      return unless @package
      folder = directory
      return unless installed?(folder)
      path = File.join(folder, @package.name)
      flags = File::RDONLY | File::BINARY
      flags |= File::NOFOLLOW | File::NONBLOCK unless File::ALT_SEPARATOR
      File.open(path, flags) do |file|
        next unless file.stat.file? && file.stat.size == @package.size && File.identical?(file, path)
        digest = Digest::SHA256.new
        bytes = 0
        while (part = file.read(256 * 1024))
          token&.raise_if_cancelled!
          bytes += part.bytesize
          return if bytes > @package.size
          digest.update(part)
        end
        folder if digest.hexdigest == @package.pin && installed?(folder) && File.identical?(file, path)
      end
    rescue SystemCallError, IOError, IntegrityError => e
      Diagnostics.current&.log&.detail(:td_library, :unavailable, network: :telegram,
        td_step: :voice_check, phase: :check, handled: true, error: e)
      nil
    end

    def install(token)
      raise Failure.new(:unsupported) unless @package
      token.raise_if_cancelled!
      folder = directory
      if File.exist?(folder) || File.symlink?(folder)
        raise IntegrityError unless BridgeRuntime.ordinary?(folder)
        return verified_directory(token) || raise(IntegrityError) unless Dir.empty?(folder)
      end
      require "zip"
      require "tempfile"
      url = URI("#{BASE}ntgcalls.#{@package.platform}-shared_libs.zip")
      Tempfile.create(anonymous: true) do |archive|
        archive.binmode
        receive(url, @package.archive_size, @package.archive_pin, token) { |bytes| LocalExport.write(archive, bytes) }
        archive.rewind
        token.raise_if_cancelled!
        stage(archive, folder, token)
      end
      folder
    end

    private

    def directory
      cache = @host.cache_path("")
      raise IntegrityError unless cache.is_a?(String) && File.absolute_path?(cache)
      root = File.expand_path(cache)
      real = File.realpath(root)
      stat = File.lstat(root)
      same = File::ALT_SEPARATOR ? real.casecmp?(root) : real == root
      raise IntegrityError unless same && stat.directory? && !File.symlink?(root)
      raise IntegrityError unless File::ALT_SEPARATOR || (stat.owned? && (stat.mode & 0o022).zero?)
      assets = @host.asset_path("") if @host.respond_to?(:asset_path)
      if assets && (real.downcase + "/").start_with?(File.realpath(assets).downcase + "/")
        raise IntegrityError
      end
      File.join(root, "egk-ntgcalls-#{RELEASE}-#{@target}")
    end

    def installed?(folder)
      return false unless BridgeRuntime.ordinary?(folder) && Dir.children(folder) == [@package.name]
      path = File.join(folder, @package.name)
      return false unless BridgeRuntime.ordinary_file?(path)
      stat = File.lstat(path)
      stat.size == @package.size && (File::ALT_SEPARATOR || (stat.mode & 0o077).zero?)
    end

    def stage(archive, folder, token)
      # Extract to a private file on the same volume. A hard link publishes
      # complete bytes atomically and refuses to replace an existing path.
      Tempfile.create("egk-ntgcalls-", File.dirname(folder)) do |library|
        library.binmode
        extract(archive, library, token)
        library.fsync
        token.raise_if_cancelled!
        raise IntegrityError unless directory == folder && File.identical?(library, library.path) &&
          BridgeRuntime.ordinary_file?(library.path) && library.stat.size == @package.size
        Dir.mkdir(folder, 0o700) unless File.exist?(folder)
        raise IntegrityError unless BridgeRuntime.ordinary?(folder) && Dir.empty?(folder)
        File.link(library.path, File.join(folder, @package.name))
      end
      raise IntegrityError unless installed?(folder)
    end

    def extract(archive, library, token)
      zip = Zip::File.open_buffer(archive)
      entry = zip.find_entry("lib/#{@package.name}")
      raise IntegrityError unless entry&.file? && !entry.encrypted? && entry.size == @package.size
      bytes = 0
      digest = Digest::SHA256.new
      # Use the verified descriptor directly. Anonymous files have no
      # reopenable path for rubyzip's Entry#get_input_stream.
      Zip::InputStream.open(archive, offset: entry.local_header_offset) do |input|
        local = input.get_next_entry
        raise IntegrityError unless local&.name == entry.name && local.file? && !local.encrypted?
        while (part = input.read(256 * 1024))
          token.raise_if_cancelled!
          bytes += part.bytesize
          raise IntegrityError if bytes > @package.size
          digest.update(part)
          LocalExport.write(library, part)
        end
      end
      raise IntegrityError unless bytes == @package.size && digest.hexdigest == @package.pin
    rescue Zip::Error, Zlib::Error => e
      Diagnostics.current&.log&.detail(:td_library, :format, network: :telegram,
        td_step: :voice_archive, reason: :integrity, handled: true, error: e)
      raise IntegrityError
    end
  end
end
