require "tmpdir"
require "securerandom"

module Communicator
  # Only the random identifier crosses the control pipe. Both ends derive
  # the same private directory and never use a remote filename as a path.
  class AttachmentTransfer
    PIPE_TIMEOUT = 3610
    TASK_TIMEOUT = PIPE_TIMEOUT + 120
    CHUNK = 512 * 1024
    attr_reader :id, :bytesize

    def initialize
      @id = SecureRandom.hex(16).freeze
      base = File::ALT_SEPARATOR ? [ENV["TMP"], ENV["TEMP"]].find { |v| v && !v.empty? } : ENV["TMPDIR"]
      base = File::ALT_SEPARATOR ? Dir.tmpdir : "/tmp" if !base || base.empty?
      raise IOError unless LocalExport.local_folder?(base)
      @directory = File.join(base, "egk-transfer-#{id}")
      Dir.mkdir(@directory, 0o700)
      @identity = File.lstat(@directory)
      @path = File.join(@directory, "payload")
    rescue SystemCallError, IOError, ArgumentError => e
      LocalFile.issue(:prepare, :media_storage, :exception, error: e)
      raise Failure.new(:media_storage), cause: nil
    end

    def inspect = "#<AttachmentTransfer>"
    alias to_s inspect

    def self.receive(name, expected, token, video: false)
      transfer = new
      result = yield transfer
      token.raise_if_cancelled!
      unless result["transfer"] == transfer.id && !result["data"]
        LocalFile.issue(:receive, :media_mismatch, :integrity)
        raise Failure.new(:media_mismatch)
      end
      if expected && result["size"] != expected
        LocalFile.issue(:receive, :media_mismatch, :size_mismatch)
        raise Failure.new(:media_mismatch)
      end
      name = result["name"] unless DownloadedFile.valid_name?(name, video: video)
      unless DownloadedFile.valid_name?(name, video: video)
        LocalFile.issue(:receive, :invalid_name, :format)
        raise Failure.new(:format)
      end
      file = transfer.downloaded(name, result["size"])
    ensure
      transfer&.close unless file
    end

    def write
      File.open(@path, "wbx", 0o600) { |out| yield out }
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
      @bytesize = size
      @stat = stat
      self
    rescue SystemCallError => e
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

    def playback_path(extension)
      raise Failure.new(:media_storage) unless valid?
      unless VideoFile::EXTENSIONS.include?(extension) || DownloadedFile::AUDIO_EXTENSIONS.include?(extension)
        LocalFile.issue(:playback, :format, :unsupported)
        raise Failure.new(:format)
      end
      return @path if @path.end_with?(extension)
      stem = DownloadedFile::AUDIO_EXTENSIONS.include?(extension) ? "track" : "movie"
      video = File.join(@directory, stem + extension)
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
      File.delete(@path) if File.file?(@path) && !File.symlink?(@path)
      Dir.rmdir(@directory)
      @identity = nil
      true
    rescue Errno::EACCES, Errno::ENOTEMPTY, Errno::EBUSY => e
      LocalFile.issue(:cleanup, :cleanup_failed, e.is_a?(Errno::EACCES) ? :denied : :busy, error: e)
      mark_cancelled if owned?(:cancel)
      false
    rescue SystemCallError => e
      LocalFile.issue(:cleanup, :cleanup_failed, :exception, error: e)
      false
    end

    private

    def mark_cancelled
      File.open(File.join(@directory, "cancel"), "wbx", 0o600) {}
    rescue Errno::EEXIST
      nil
    rescue SystemCallError => e
      LocalFile.issue(:cancel, :cleanup_failed, :exception, error: e)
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
