require "tmpdir"
require "securerandom"

module Communicator
  # Keep the recovery record in EGK's cache, outside the transfer directory
  # shared with the bridge. It contains identities only, never a path to delete.
  class TransferCleanup
    MARKER = /\Aegk-transfer-([a-f0-9]{32})\.lock\z/
    RECORD = /\A[a-f0-9]{32}(?: \d+){4}(?: \d+ \d+\/\d+)?(?:\ncancel \d+ \d+)?\z/

    def initialize(cache)
      raise IOError if File.symlink?(cache)
      @cache = File.realpath(cache)
      @owner = File.lstat(@cache)
      @pending = true
    end

    def schedule?
      return false unless @pending
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if @next_attempt && now < @next_attempt
      @next_attempt = now + 5
      true
    end

    def register(id, directory, file)
      return unless current?
      path = File.join(@cache, "egk-transfer-#{id}.lock")
      lock = File.open(path, BridgeRuntime::LOCK_FLAGS | File::CREAT | File::EXCL, 0o600)
      raise IOError unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      lock.write(identity(id, directory, file))
      lock.flush
      lock
    rescue StandardError
      lock&.close
      raise
    end

    def sealed(lock, file)
      lock.write(" #{file.size} #{file.mtime.to_r}")
      lock.flush
    end

    def release(lock, complete, cancel = nil)
      if !complete && cancel
        lock.write("\ncancel #{cancel.dev} #{cancel.ino}")
        lock.flush
      end
      path = lock.path
      return unless BridgeRuntime.matching_lock?(lock, path)
      original = File.lstat(path)
      lock.close
      if complete
        File.delete(path) if current? && same_file?(path, original)
      else
        @pending = true
      end
    rescue SystemCallError, IOError
      @pending = true
    ensure
      lock.close unless lock.closed?
    end

    def sweep
      @pending = false
      return unless current?
      Dir.each_child(@cache) do |name|
        id = MARKER.match(name)&.[](1)
        next unless id
        marker = File.join(@cache, name)
        next unless BridgeRuntime.ordinary_file?(marker)
        File.open(marker, BridgeRuntime::LOCK_FLAGS) do |lock|
          next unless lock.flock(File::LOCK_EX | File::LOCK_NB) && BridgeRuntime.matching_lock?(lock, marker)
          next if lock.stat.size > 512
          release(lock, true) if recover(id, lock.read(513).to_s)
        end
      rescue SystemCallError, IOError
        @pending = true
      end
    rescue SystemCallError, IOError
      @pending = true
    end

    private

    def current?
      stat = File.lstat(@cache)
      stat.directory? && stat.dev == @owner.dev && stat.ino == @owner.ino && !File.symlink?(@cache)
    rescue Errno::ENOENT
      false
    end

    def identity(id, directory, file)
      "#{id} #{directory.dev} #{directory.ino} #{file.dev} #{file.ino}"
    end

    def same_file?(path, original)
      return false unless BridgeRuntime.ordinary_file?(path)
      stat = File.lstat(path)
      stat.dev == original.dev && stat.ino == original.ino
    end

    def recover(id, record)
      return false unless RECORD.match?(record) && record.start_with?("#{id} ")
      directory = File.join(AttachmentTransfer.base, "egk-transfer-#{id}")
      begin
        owner = File.lstat(directory)
      rescue Errno::ENOENT
        return true
      end
      return false unless BridgeRuntime.ordinary?(directory)
      return false unless record.start_with?("#{id} #{owner.dev} #{owner.ino} ")
      saved, cancelled = record.split("\n", 2)
      entries = Dir.children(directory)
      names = entries - ["cancel"]
      if names.one?
        name = names.first
        return false unless name == "payload" || name == AttachmentTransfer.playback_name(File.extname(name))
        path = File.join(directory, name)
        return false unless BridgeRuntime.ordinary_file?(path)
        stat = File.lstat(path)
        stamp = identity(id, owner, stat)
        return false unless (name == "payload" && saved == stamp) || saved == "#{stamp} #{stat.size} #{stat.mtime.to_r}"
        File.delete(path)
      elsif !names.empty?
        return false
      end
      if entries.include?("cancel")
        marker = File.join(directory, "cancel")
        return false unless BridgeRuntime.ordinary_file?(marker)
        stat = File.lstat(marker)
        return false unless stat.size.zero? && cancelled == "cancel #{stat.dev} #{stat.ino}"
        File.delete(marker)
      end
      Dir.rmdir(directory)
      true
    end
  end

  # Only the random identifier crosses the control pipe. Both ends derive
  # the same private directory and never use a remote filename as a path.
  class AttachmentTransfer
    PIPE_TIMEOUT = 3610
    TASK_TIMEOUT = PIPE_TIMEOUT + 120
    CHUNK = 512 * 1024
    attr_reader :id, :bytesize

    def self.base
      base = File::ALT_SEPARATOR ? [ENV["TMP"], ENV["TEMP"]].find { |v| v && !v.empty? } : ENV["TMPDIR"]
      base = File::ALT_SEPARATOR ? Dir.tmpdir : "/tmp" if !base || base.empty?
      raise IOError unless LocalExport.local_folder?(base)
      File.realpath(base)
    end

    def self.setup_cleanup(host)
      @cleanup = host.respond_to?(:cache_path) ? TransferCleanup.new(host.cache_path("")) : nil
    rescue SystemCallError, IOError, ArgumentError
      @cleanup = nil
    end

    def self.cleanup = @cleanup

    def self.playback_name(extension)
      return "track#{extension}" if extension == ".aac" || DownloadedFile::AUDIO_EXTENSIONS.include?(extension)
      "movie#{extension}" if VideoFile::EXTENSIONS.include?(extension)
    end

    def initialize(cleanup: AttachmentTransfer.cleanup)
      @cleanup = cleanup
      @id = SecureRandom.hex(16).freeze
      @directory = File.join(self.class.base, "egk-transfer-#{id}")
      Dir.mkdir(@directory, 0o700)
      @identity = File.lstat(@directory)
      @path = File.join(@directory, "payload")
    rescue SystemCallError, IOError, ArgumentError => e
      LocalFile.issue(:prepare, :media_storage, :exception, error: e)
      raise Failure.new(:media_storage), cause: nil
    end

    def inspect = "#<AttachmentTransfer>"
    alias to_s inspect

    def self.voice_file?(message)
      media = message.attachment
      media.is_a?(MediaInfo) && (!media.bytes || media.bytes > Document::MAX_BYTES)
    end

    def self.release(value)
      return value.close if value.is_a?(AttachmentTransfer) || value.is_a?(DownloadedFile)
      Secrets.erase(value)
    end

    def self.receive(name, expected, token, video: false, voice: false)
      transfer = new
      result = yield transfer
      token.raise_if_cancelled!
      unless result["transfer"] == transfer.id && !result["data"] && !result["audio"]
        LocalFile.issue(:receive, :media_mismatch, :integrity)
        raise Failure.new(:media_mismatch)
      end
      if expected && result["size"] != expected
        LocalFile.issue(:receive, :media_mismatch, :size_mismatch)
        raise Failure.new(:media_mismatch)
      end
      if voice
        transfer.finish(result["size"])
        if transfer.bytesize > Document::MAX_BYTES
          file = transfer
          return file
        end
        data = transfer.read { |input| input.read(transfer.bytesize + 1) }
        raise Failure.new(:media_mismatch) unless data&.bytesize == transfer.bytesize && transfer.valid?
        return data
      end
      name = result["name"] unless DownloadedFile.valid_name?(name, video: video)
      unless DownloadedFile.valid_name?(name, video: video)
        LocalFile.issue(:receive, :invalid_name, :format)
        raise Failure.new(:format)
      end
      file = transfer.downloaded(name, result["size"])
    rescue SystemCallError, IOError => e
      LocalFile.issue(:receive, :media_storage, :unreadable, error: e)
      raise Failure.new(:media_storage), cause: nil
    ensure
      transfer&.close unless file
    end

    def write
      File.open(@path, "wbx", 0o600) do |out|
        raise IOError unless File.identical?(out, @path)
        @created = File.lstat(@path)
        @lock = @cleanup&.register(id, @identity, @created)
        yield out
      end
    rescue SystemCallError, IOError => e
      LocalFile.issue(:write, :media_storage, :exception, error: e)
      raise Failure.new(:media_storage), cause: nil
    end

    def finish(size)
      stat = File.lstat(@path)
      raise Failure.new(:media_mismatch) unless owned?(:finish)
      unless stat.file? && stat.nlink == 1
        LocalFile.issue(:finish, :media_mismatch, :integrity)
        raise Failure.new(:media_mismatch)
      end
      unless size.is_a?(Integer) && size.positive? && stat.size == size
        LocalFile.issue(:finish, :media_mismatch, :size_mismatch)
        raise Failure.new(:media_mismatch)
      end
      raise Failure.new(:media_mismatch) if @created && (@created.dev != stat.dev || @created.ino != stat.ino)
      @bytesize = size
      @lock ||= @cleanup&.register(id, @identity, stat)
      @cleanup.sealed(@lock, stat) if @lock && !@stat
      @stat = stat
      self
    rescue SystemCallError, IOError => e
      LocalFile.issue(:finish, :media_storage, :unreadable, error: e)
      raise Failure.new(:media_storage), cause: nil
    end

    def downloaded(name, size)
      unless DownloadedFile.valid_name?(name)
        LocalFile.issue(:receive, :invalid_name, :format)
        raise Failure.new(:format)
      end
      DownloadedFile.new(name.dup.freeze, finish(size))
    end

    def valid?
      return false unless @stat && owned?
      stat = File.lstat(@path)
      valid = stat.file? && stat.nlink == 1 && stat.dev == @stat.dev && stat.ino == @stat.ino &&
        stat.size == bytesize && stat.mtime == @stat.mtime
      LocalFile.issue(:verify, :changed, :source_changed) unless valid
      valid
    rescue SystemCallError => e
      LocalFile.issue(:verify, :media_storage, :unreadable, error: e)
      false
    end

    def read
      raise Failure.new(:media_storage) unless valid?
      File.open(@path, "rb") do |io|
        unless File.identical?(io, @path)
          LocalFile.issue(:read, :changed, :source_changed)
          raise Failure.new(:media_storage)
        end
        yield io
      end
    end

    def playback_path(extension = nil)
      raise Failure.new(:media_storage) unless valid?
      extension ||= File.extname(@path)
      name = self.class.playback_name(extension)
      unless name
        LocalFile.issue(:playback, :format, :unsupported)
        raise Failure.new(:format)
      end
      return @path if @path.end_with?(extension)
      video = File.join(@directory, name)
      if File.exist?(video) || File.symlink?(video)
        LocalFile.issue(:playback, :media_storage, :duplicate)
        raise Failure.new(:media_storage)
      end
      File.rename(@path, video)
      @path = video
    rescue SystemCallError => e
      LocalFile.issue(:playback, :media_storage, :exception, error: e)
      raise Failure.new(:media_storage), cause: nil
    end

    def close
      return true unless @identity
      return false unless owned?(:cleanup)
      return false unless remove_payload
      Dir.rmdir(@directory)
      @identity = nil
      true
    rescue Errno::EACCES, Errno::ENOTEMPTY, Errno::EBUSY, Errno::EPERM => e
      LocalFile.issue(:cleanup, :cleanup_failed, e.is_a?(Errno::EACCES) ? :denied : :busy, error: e)
      cancel = mark_cancelled if owned?(:cancel)
      false
    rescue SystemCallError => e
      LocalFile.issue(:cleanup, :cleanup_failed, :exception, error: e)
      false
    ensure
      @cleanup.release(@lock, @identity.nil?, cancel) if @lock
      @lock = nil
    end

    private

    def remove_payload
      if BridgeRuntime.ordinary_file?(@path)
        stat = File.lstat(@path)
        source = @stat || @created
        return false if source && (stat.dev != source.dev || stat.ino != source.ino)
        File.delete(@path)
      end
      true
    end

    def mark_cancelled
      File.open(File.join(@directory, "cancel"), "wbx", 0o600) { |io| File.lstat(io.path) }
    rescue Errno::EEXIST
      nil
    rescue SystemCallError => e
      LocalFile.issue(:cancel, :cleanup_failed, :exception, error: e)
      nil
    end

    def owned?(step = :verify)
      return false unless @identity
      current = File.lstat(@directory)
      owned = current.directory? && current.dev == @identity.dev && current.ino == @identity.ino
      LocalFile.issue(step, :changed, :source_changed) unless owned
      owned
    rescue SystemCallError => e
      LocalFile.issue(step, :media_storage, :unreadable, error: e)
      false
    end
  end

  # Bind the confirmation to the selected file. Copy only after consent,
  # on the task thread, before making the first request to the service.
  class SelectedFile
    def initialize(path, stat)
      @path = path.dup.freeze
      @stat = stat
      freeze
    end

    def inspect = "#<SelectedFile>"
    alias to_s inspect
    def bytesize = @stat.size

    def valid?
      stat = File.lstat(@path)
      valid = stat.file? && stat.size == bytesize && stat.mtime == @stat.mtime &&
        stat.dev == @stat.dev && stat.ino == @stat.ino && stat.ctime == @stat.ctime
      LocalFile.issue(:snapshot, :changed, :source_changed) unless valid
      valid
    rescue SystemCallError => e
      LocalFile.issue(:snapshot, :storage, :unreadable, error: e)
      false
    end

    def snapshot(token)
      raise Failure.new(:unavailable) unless valid?
      transfer = AttachmentTransfer.new
      flags = File::RDONLY | File::BINARY
      flags |= File::NOFOLLOW | File::NONBLOCK unless File::ALT_SEPARATOR
      File.open(@path, flags) do |source|
        MediaTrace.phase(:file_io, file_step: :verify, phase: :before) { verify_source(source) }
        transfer.write { |out| copy_source(source, out, token) }
        unless source.eof?
          LocalFile.issue(:snapshot, :changed, :size_mismatch)
          raise Failure.new(:unavailable)
        end
        MediaTrace.phase(:file_io, file_step: :verify, phase: :after) { verify_source(source) }
      end
      token.raise_if_cancelled!
      result = MediaTrace.phase(:file_io, file_step: :finish) { transfer.finish(bytesize) }
    rescue SystemCallError, IOError => e
      LocalFile.issue(:snapshot, :media_storage, :unreadable, error: e)
      raise Failure.new(:media_storage), cause: nil
    ensure
      transfer&.close unless result
    end

    private

    # Accumulate monotonic times, not one log entry per block. Even on
    # cancellation, distinguish slow reads from writes and time between them.
    def copy_source(source, out, token)
      remaining = bytesize
      log = Diagnostics.current&.log
      read_time = write_time = longest_read = longest_write = 0.0
      started = last_report = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      report = proc do |result, time, error|
        log&.detail(:media_copy, result, file_step: :snapshot, progress: (bytesize - remaining) * 100 / bytesize,
          elapsed_ms: ((time - started) * 1000).round, read_ms: (read_time * 1000).round,
          write_ms: (write_time * 1000).round, max_read_ms: (longest_read * 1000).round,
          max_write_ms: (longest_write * 1000).round, error: error)
        last_report = time
      end
      report.call(:start, started, nil)
      while remaining.positive?
        token.raise_if_cancelled!
        before = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          chunk = read_source(source, remaining)
        ensure
          read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          read_time += read - before
          longest_read = [longest_read, read - before].max
        end
        begin
          LocalExport.write(out, chunk)
        ensure
          written = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          write_time += written - read
          longest_write = [longest_write, written - read].max
        end
        remaining -= chunk.bytesize
        report.call(:pending, written, nil) if remaining.positive? && written - last_report >= 10
      end
      report.call(:ok, written, nil)
    rescue StandardError => e
      report.call(log.trace_error(e), Process.clock_gettime(Process::CLOCK_MONOTONIC), e) if log && report
      raise
    end

    def verify_source(source)
      raise Failure.new(:unavailable) unless valid?
      return if File.identical?(source, @path)
      LocalFile.issue(:snapshot, :changed, :source_changed)
      raise Failure.new(:unavailable)
    end

    # A read failure inside AttachmentTransfer#write is an input failure.
    def read_source(source, remaining)
      chunk = source.read([remaining, AttachmentTransfer::CHUNK].min)
      return chunk if chunk && !chunk.empty?
      LocalFile.issue(:snapshot, :changed, :size_mismatch)
      raise Failure.new(:unavailable)
    rescue SystemCallError, IOError => e
      LocalFile.issue(:snapshot, :media_storage, :unreadable, error: e)
      raise Failure.new(:media_storage), cause: nil
    end
  end
end
