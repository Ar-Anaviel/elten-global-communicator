# frozen_string_literal: true

module Communicator
  class MediaCache
    include StorageChecks

    # Serialise publication, policy changes and eviction only. Network I/O and
    # encryption of large files never hold the directory lock.
    LOCK = Mutex.new
    WRITING = {}
    IN_FLIGHT = {}.compare_by_identity
    SERVICES = %w[whatsapp messenger telegram].freeze
    ENTRY = /\A(whatsapp|messenger|telegram)-[a-f0-9]{32}-[a-f0-9]{32}\.media\z/
    LEGACY_ENTRY = /\A(whatsapp|messenger|telegram)-[a-f0-9]{64}\.media\z/
    PARTIAL = /\A[a-f0-9]{32}\.partial\z/
    Entry = Data.define(:path, :identity, :network, :generation, :expected, :voice)
    STORE_ERRORS = [IOError, SystemCallError, ArgumentError, TypeError, OpenSSL::OpenSSLError, Failure].freeze

    def initialize(host, profile, options, log)
      @host, @options, @log = host, options, log
      @profile = profile if host.respond_to?(:cache_path) && host.respond_to?(:data_path)
      @generation = 0
    end

    def inspect = "#<MediaCache>"
    def available? = !!@profile
    def stored? = available? && File.directory?(directory)

    def configure(options)
      return if options == @options
      LOCK.synchronize do
        @generation += 1
        @options = options
      end
      true
    end

    def retire
      LOCK.synchronize do
        @generation += 1
        @retired = true
      end
    end

    def size
      return 0 unless available?
      LOCK.synchronize { @retired ? 0 : prune.sum { |_, stat| stat.size } }
    end

    def clear(network = nil)
      return true unless available?
      raise ArgumentError if network && !SERVICES.include?(network)
      LOCK.synchronize do
        return false if @retired
        @generation += 1
        removed = true
        entries.each do |path, stat|
          next if network && !File.basename(path).start_with?(network + "-")
          removed = false unless remove(path, stat)
        end
        removed
      end
    rescue *STORE_ERRORS => e
      issue(:media_evict, e)
      false
    end

    def expire
      LOCK.synchronize { prune unless @retired } if available?
      true
    rescue *STORE_ERRORS => e
      issue(:media_evict, e)
      false
    end

    def fetch(source, chat, message, token, part: nil, voice: false)
      entry = nil
      LOCK.synchronize do
        entry = identify(chat, message, part, voice)
        IN_FLIGHT[entry] = true if entry
      end
      if entry && present?(entry)
        begin
          verify(source, chat, message, token)
        rescue Failure => e
          discard(entry) if [:unavailable, :denied, :media_mismatch].include?(e.reason)
          raise
        end
        cached = read(entry, token)
        if cached
          source.cached_voice_ready(chat, message) if voice && source.respond_to?(:cached_voice_ready)
          return cached
        end
      end
      value = yield
      write(entry, value, token) if entry
      value
    rescue EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut
      value.close if value.is_a?(DownloadedFile)
      Secrets.erase(value) if value.is_a?(String)
      raise
    ensure
      LOCK.synchronize { IN_FLIGHT.delete(entry) } if entry
    end

    def verify(source, chat, message, token)
      if source.respond_to?(:verify_download)
        raise Failure.new(:unavailable) unless source.verify_download(chat, message, token)
      else
        current = source.message_info(chat, message.id, token).message
        unless Forwarding.unchanged?(message, current) && message.forwardable == current.forwardable &&
            current.actions&.edited == message.actions&.edited && !pending?(current)
          raise Failure.new(:unavailable)
        end
      end
      token.raise_if_cancelled!
      true
    end

    def forget_message(chat, message)
      forget_message_id(chat, message.id)
    end

    def forget_message_id(chat, id)
      forget_message_ids(chat, [id])
    end

    def forget_message_ids(chat, ids)
      return true unless available? && SERVICES.include?(chat.account.network)
      prefixes = ids.reject { |id| id.to_s.empty? }.to_h { |id| [message_prefix(chat, id), true] }
      return true if prefixes.empty?
      length = prefixes.first.first.length
      LOCK.synchronize do
        return false if @retired
        root = directory
        IN_FLIGHT.delete_if do |entry, _|
          File.dirname(entry.path) == root && prefixes.key?(File.basename(entry.path)[0, length])
        end
        return true unless File.directory?(root)
        removed = true
        Dir.children(root).each do |name|
          next unless prefixes.key?(name[0, length]) && ENTRY.match?(name)
          path = File.join(root, name)
          removed = false unless remove(path, regular(path))
        rescue Errno::ENOENT
          next
        rescue *STORE_ERRORS => e
          issue(:media_evict, e)
          removed = false
        end
        removed
      end
    rescue *STORE_ERRORS => e
      issue(:media_evict, e)
      false
    end

    private

    def message_prefix(chat, id)
      digest = Digest::SHA256.hexdigest(JSON.generate([@profile, chat.key, id]))
      "#{chat.account.network}-#{digest[0, 32]}-"
    end

    def pending?(message)
      %w[PENDING FAIL_RETRIABLE FAIL_PERMANENT].include?(message.status)
    end

    def identify(chat, message, part, voice)
      return unless available? && !@retired && @options["limit_bytes"].positive?
      network = chat.account.network
      return unless SERVICES.include?(network) && !chat.account.id.to_s.empty?
      return if message.actions&.edited || pending?(message)
      # WhatsApp regenerates the selection token after a restart. Its
      # forwarding policy excludes private history and restricted messages.
      return if network == "whatsapp" && message.forwardable != true
      return if network == "telegram" && !message.forward_revision
      media = part ? part.media : message.attachment
      return unless media.is_a?(DownloadableMedia) || (voice && message.voice_seconds)
      metadata = [media.kind, media.name, media.bytes, media.seconds] if media.is_a?(MediaInfo)
      revision = message.media_revision || message.forward_revision unless network == "whatsapp"
      return if network == "messenger" && !part&.token && !revision
      identity = JSON.generate([@profile, chat.key, message.id, message.time.to_i, message.mine, message.text,
        message.reply_to, message.voice_seconds, revision, part&.token, metadata, voice])
      digest = Digest::SHA256.hexdigest(identity)
      name = "#{message_prefix(chat, message.id)}#{digest[0, 32]}.media"
      path = File.join(directory, name)
      Entry.new(path, digest, network, @generation, !voice && metadata ? media.bytes : nil, voice)
    rescue *STORE_ERRORS => e
      issue(:media_lookup, e)
      nil
    end

    def directory
      checked_directory(@host.cache_path(""), "media-v1-#{@profile}")
    end

    def checked_directory(root, leaf)
      root = File.expand_path(root)
      private_path = File.join(root, leaf)
      [root, private_path].each do |path|
        mask = path == root ? 0o002 : 0o077
        check_directory(path, mask, posix: !File::ALT_SEPARATOR)
      rescue Errno::ENOENT
        raise if path == root
        return private_path
      end
      private_path
    end

    def create_directory(path)
      Dir.mkdir(path, 0o700) unless File.exist?(path)
      checked_directory(File.dirname(path), File.basename(path))
    end

    def secret(network, create:)
      dir = checked_directory(@host.data_path(""), "media-keys-#{@profile}")
      path = File.join(dir, network + ".key")
      if create && !File.exist?(path)
        create_directory(dir)
        File.open(path, "wbx", 0o600) { |out| out.write(SecureRandom.random_bytes(32)) }
      end
      stat = regular(path)
      raise IOError unless stat.size == 32
      File.open(path, "rb") do |io|
        raise IOError unless File.identical?(path, io) && same?(stat, regular(path))
        io.read(32)
      end
    end

    def regular(path)
      check_file(path, posix: !File::ALT_SEPARATOR)
    end

    def same?(a, b)
      a.dev == b.dev && a.ino == b.ino && a.size == b.size && a.mtime == b.mtime
    end

    def current?(entry)
      IN_FLIGHT.key?(entry) && !@retired && entry.generation == @generation && File.dirname(entry.path) == directory
    end

    def expired?(stat, now)
      stat.mtime > now + 60 || stat.mtime <= now - @options["days"] * 86_400
    end

    def present?(entry)
      found = LOCK.synchronize do
        next false unless current?(entry) && File.file?(entry.path)
        stat = regular(entry.path)
        if expired?(stat, Time.now) || stat.size > @options["limit_bytes"]
          remove(entry.path, stat)
          next false
        end
        true
      end
      @log.detail(:media_lookup, found ? :ok : :empty, network: entry.network, cached: found)
      found
    rescue *STORE_ERRORS => e
      issue(:media_lookup, e)
      false
    end

    def read(entry, token)
      stat = key = value = accepted = nil
      @log.observe(:media_reuse, network: entry.network, cached: true) do
        LOCK.synchronize do
          return unless current?(entry)
          stat = regular(entry.path)
          key = secret(entry.network, create: false)
        end
        reader = MediaCacheFile.new(key, entry.identity, token)
        File.open(entry.path, "rb") do |input|
          raise IOError unless File.identical?(entry.path, input) && same?(stat, regular(entry.path))
          value = reader.read(input, voice: entry.voice, expected: entry.expected)
        end
        LOCK.synchronize do
          return unless current?(entry) && same?(stat, regular(entry.path))
          now = Time.now
          File.utime(now, now, entry.path)
        end
        accepted = true
        value
      end
    rescue *STORE_ERRORS => e
      issue(:media_reuse, e)
      discard(entry, stat) if stat
      nil
    ensure
      Secrets.erase(key)
      Secrets.erase(value) if !accepted && value.is_a?(String)
      value.close if !accepted && value.is_a?(DownloadedFile)
    end

    def write(entry, value, token)
      key = partial = path = nil
      size = entry.voice ? value.bytesize : value.size
      total = size + MediaCacheFile::OVERHEAD
      return @log.detail(:media_store, :skipped, reason: :size_mismatch) if total > @options["limit_bytes"]
      @log.observe(:media_store, network: entry.network, size_bucket: Diagnostics.size_bucket(size)) do
        key = LOCK.synchronize do
          return unless current?(entry)
          create_directory(directory)
          secret(entry.network, create: true)
        end
        path = File.join(directory, SecureRandom.hex(16) + ".partial")
        LOCK.synchronize do
          return unless current?(entry)
          WRITING[path] = true
        end
        File.open(path, "wbx", 0o600) do |out|
          partial = path
          MediaCacheFile.new(key, entry.identity, token).write(out, value)
        end
        token.raise_if_cancelled!
        LOCK.synchronize do
          return unless current?(entry)
          raise IOError unless regular(path).size == total
          return if File.exist?(entry.path) || File.symlink?(entry.path)
          prune(reserve: total)
          File.rename(path, entry.path)
          partial = nil
        end
      end
    rescue *STORE_ERRORS => e
      issue(:media_store, e)
    ensure
      Secrets.erase(key)
      discard_partial(partial) if partial
      LOCK.synchronize { WRITING.delete(path) } if path
    end

    def discard_partial(path)
      LOCK.synchronize { remove(path, regular(path)) if File.dirname(path) == directory }
    rescue *STORE_ERRORS => e
      issue(:media_evict, e)
    end

    def discard(entry, stat = nil)
      LOCK.synchronize { remove(entry.path, stat || regular(entry.path)) if current?(entry) }
    rescue *STORE_ERRORS => e
      issue(:media_evict, e)
    end

    def remove(path, stat)
      return false unless same?(stat, regular(path))
      File.delete(path)
      true
    rescue *STORE_ERRORS => e
      issue(:media_evict, e)
      false
    end

    def entries
      root = directory
      return [] unless File.directory?(root)
      Dir.children(root).filter_map do |name|
        next unless ENTRY.match?(name) || LEGACY_ENTRY.match?(name) || PARTIAL.match?(name)
        path = File.join(root, name)
        next if WRITING.key?(path)
        stat = regular(path)
        if PARTIAL.match?(name)
          next if remove(path, stat)
          raise IOError
        end
        [path, stat]
      rescue Errno::ENOENT
        next
      end
    end

    def prune(reserve: 0)
      now = Time.now
      legacy, remaining = entries.partition { |path, _| LEGACY_ENTRY.match?(File.basename(path)) }
      removed = 0
      remaining = legacy + remaining.sort_by { |_, stat| stat.mtime }
      bytes = remaining.sum { |_, stat| stat.size } + reserve
      limit = @options["limit_bytes"]
      remaining.reject! do |path, stat|
        next false unless bytes > limit || expired?(stat, now) || LEGACY_ENTRY.match?(File.basename(path))
        next false unless remove(path, stat)
        bytes -= stat.size
        removed += 1
        true
      end
      @log.detail(:media_evict, :ok, count: removed) if removed.positive?
      raise IOError if reserve.positive? && bytes > limit
      remaining
    end

    def issue(point, error)
      @log.detail(point, :storage, error: error, handled: true)
    end
  end
end
