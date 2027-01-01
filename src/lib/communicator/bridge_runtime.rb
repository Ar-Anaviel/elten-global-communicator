require "digest/sha2"
require "securerandom"

module Communicator
  # On Windows the installer moves the old app before asking it to stop.
  # Keep both the loaded images and the child's working directory out of it.
  class BridgeRuntime
    LOCK = ".egk.lock".freeze
    DIRECTORY = /\Aegk-run-[0-9a-f]{32}\z/
    CREATE = File::WRONLY | File::CREAT | File::EXCL | File::BINARY
    PRIVATE_FILES = %w[speech.wav speech.txt].freeze
    SPEECH_MARK = " speech".freeze
    LOCK_FLAGS = File::RDWR | File::BINARY | (File::ALT_SEPARATOR ? 0 : File::NOFOLLOW | File::NONBLOCK)

    def initialize(cache, assets)
      root = File.realpath(cache).tr("\\", "/")
      source = File.realpath(assets).tr("\\", "/")
      raise IOError if File.symlink?(cache) || (root.downcase + "/").start_with?(source.downcase + "/")
      Dir.each_child(root) do |name|
        next unless DIRECTORY.match?(name)
        directory = File.join(root, name)
        # Another process may still be creating its lock file.
        self.class.cleanup(directory) if File.lstat(directory).mtime < Time.now - 60
      rescue SystemCallError
        next
      end
      path = File.join(root, "egk-run-#{SecureRandom.hex(16)}")
      Dir.mkdir(path, 0o700)
      @directory = path
      raise IOError unless self.class.ordinary?(path)
      @lock = File.open(File.join(path, LOCK), LOCK_FLAGS | File::CREAT | File::EXCL, 0o600)
      raise IOError unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
      @lock.write(File.basename(path))
      @lock.flush
    rescue StandardError
      release
      raise Failure.new(:storage), cause: nil
    end

    def prepare(executable, manifest)
      raise Failure.new(:binary) unless manifest.key?(File.basename(executable)) &&
        manifest.keys.all? { |name| name.match?(/\A[\w+.-]+\.(?:dll|exe)\z/) }
      raise IOError unless owns_directory?
      manifest.each_key do |name|
        destination = File.join(@directory, name)
        File.open(destination, CREATE, 0o600) do |out|
          IO.copy_stream(File.join(File.dirname(executable), name), out)
        end
      end
      # Only launch the fresh copy after checking the bytes that Windows will load.
      manifest.each do |name, digest|
        path = File.join(@directory, name)
        raise Failure.new(:binary) unless self.class.ordinary_file?(path) && Digest::SHA256.file(path).hexdigest.casecmp?(digest)
      end
      raise Failure.new(:binary) unless owns_directory? &&
        Dir.children(@directory).sort == (manifest.keys + [LOCK]).sort
      File.join(@directory, File.basename(executable))
    rescue SystemCallError, IOError
      raise Failure.new(:storage), cause: nil
    end

    def recording_path
      raise Failure.new(:storage) unless owns_directory?
      unless @speech
        raise Failure.new(:storage) unless (Dir.children(@directory) & PRIVATE_FILES).empty?
        @lock.write(SPEECH_MARK)
        @lock.flush
        @speech = true
      end
      File.join(@directory, "speech.wav")
    end

    def owns_directory?
      @directory && @lock && !@lock.closed? && self.class.ordinary?(@directory) &&
        self.class.matching_lock?(@lock, File.join(@directory, LOCK))
    end

    def release
      self.class.cleanup(@directory, @lock) if @directory
    ensure
      @directory = @lock = nil
    end

    def self.ordinary?(path)
      stat = File.lstat(path)
      return false unless stat.directory? && !File.symlink?(path)
      real = File.realpath(path).tr("\\", "/")
      expected = File.expand_path(path).tr("\\", "/")
      File::ALT_SEPARATOR ? real.casecmp?(expected) : real == expected && stat.owned? && (stat.mode & 0o077).zero?
    rescue SystemCallError, IOError
      false
    end

    def self.ordinary_file?(path)
      stat = File.lstat(path)
      stat.file? && stat.nlink == 1 && !File.symlink?(path) && (!File::ALT_SEPARATOR.nil? || stat.owned?)
    rescue SystemCallError, IOError
      false
    end

    def self.matching_lock?(lock, marker)
      ordinary_file?(marker) && File.identical?(lock, marker) && lock.stat.ino == File.lstat(marker).ino
    rescue SystemCallError, IOError
      false
    end

    def self.remove_image(file, active)
      # Windows may release the mapped file shortly after reporting process exit.
      delay = 0.02
      begin
        File.delete(file)
      rescue Errno::EACCES, Errno::EBUSY, Errno::EPERM
        raise unless active && delay < 1
        sleep(delay)
        delay *= 2
        retry
      end
    end

    # A busy executable or an unrelated file must not keep private speech
    # data on disk. Keep the marker for a retry if any file is still in use.
    def self.cleanup(directory, lock = nil)
      active = !lock.nil?
      name = File.basename(directory)
      return unless DIRECTORY.match?(name) && ordinary?(directory)
      marker = File.join(directory, LOCK)
      unless lock
        return Dir.rmdir(directory) if Dir.empty?(directory)
        return unless ordinary_file?(marker)
        lock = File.open(marker, LOCK_FLAGS)
        return unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      end
      return unless matching_lock?(lock, marker)
      lock.rewind
      owner = lock.read(name.bytesize + SPEECH_MARK.bytesize + 1)
      known = %w[egc-whatsapp.exe egc-messenger.exe] + TelegramBuild::FILES.keys + TelegramBuild::WINDOWS_ARM64_FILES.keys
      known += WhisperBuild::WINDOWS_X64.keys
      known << "SDL3.dll" # Inactive helper directories from builds through 106.
      names = Dir.children(directory) - [LOCK]
      # Previous versions used empty lock files. Reclaim those only when the
      # entire directory matches the legacy layout.
      legacy = !active && owner.nil? && (names - known - PRIVATE_FILES).empty?
      if owner == name + SPEECH_MARK || legacy
        (names & PRIVATE_FILES).each do |leaf|
          file = File.join(directory, leaf)
          remove_image(file, active) if ordinary_file?(file)
        rescue SystemCallError, IOError
          next
        end
        names = Dir.children(directory) - [LOCK]
      elsif owner != name
        return
      end
      return unless (names - known).empty?
      # A surviving process may still lock its images.
      names.sort_by { |name| name.end_with?(".exe") ? 0 : 1 }.each do |name|
        file = File.join(directory, name)
        return unless ordinary_file?(file)
        remove_image(file, active)
      end
      return unless matching_lock?(lock, marker)
      lock.close
      File.delete(marker)
      Dir.rmdir(directory)
    rescue SystemCallError, IOError
      # A concurrent start or a transient file lock can leave this for the next run.
      nil
    ensure
      lock&.close unless lock&.closed?
    end
  end
end
