require "digest/sha2"
require "securerandom"

module Communicator
  # Only encrypted files cross the boundary between the old and new stores.
  # The helpers retain the same per-account DPAPI entropy and Keychain names.
  class SessionFiles
    include StorageChecks

    FILES = { "WhatsApp" => %w[history.dpapi session.dpapi], "Messenger" => %w[session.dpapi] }.freeze

    def self.settings_path
      return "settings-offline.json" unless Session.logged? && !Session.name.to_s.empty?
      id = Digest::SHA256.hexdigest("egc/settings/profile/" + Session.name.to_s.downcase)
      "settings-#{id}.json"
    end

    def self.legacy_root
      return if Communicator.linux?
      base = Communicator.mac? ? File.join(Dir.home, "Library", "Application Support") : ENV["LOCALAPPDATA"]
      File.join(base, "EltenGlobalCommunicator") if base && !base.empty?
    end

    def self.check_key_store(files = File)
      return unless Communicator.linux?
      tool = "/usr/bin/secret-tool"
      raise Failure.new(:secret_tool) unless files.file?(tool) && files.executable?(tool)
    end

    # Elten creates each app's directories with the desktop's umask. With
    # 0002 the user's private group still has write access. Restrict only
    # EGK-owned directories, through their open descriptor, never a link.
    def self.secure_linux_directory(path)
      raise IOError unless File.realpath(path) == File.expand_path(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |directory|
        stat = directory.stat
        raise IOError unless stat.directory? && stat.owned? && (stat.mode & 0o002).zero? &&
          File.identical?(directory, path)
        directory.chmod(stat.mode & 0o700) unless (stat.mode & 0o077).zero?
        raise IOError unless (directory.stat.mode & 0o077).zero?
      end
    end

    def initialize(host, service, profile, legacy: SessionFiles.legacy_root)
      raise Failure.new(:storage) unless FILES.key?(service) && profile.match?(/\A[0-9a-f]{64}\z/)
      @root = File.expand_path(host.data_path(""))
      @parent = File.join(@root, service)
      @target = File.join(@parent, profile)
      @pending = File.join(@target, "migration.pending")
      @files = FILES.fetch(service)
      # Clearing or uninstalling app data must never import an orphaned session.
      if legacy && File.file?(File.join(@root, "settings.json"))
        @old = File.join(legacy, service, profile)
      end
    end

    def saved?
      File.file?(File.join(@target, "session.dpapi")) || !!legacy_session?
    end

    def self.upgrading?(host, settings_path)
      return false unless host.respond_to?(:data_path) && !File.exist?(host.data_path(settings_path))
      new(host, "WhatsApp", WhatsApp.profile).legacy_session? ||
        new(host, "Messenger", Messenger.profile).legacy_session?
    end

    def prepare
      SessionFiles.secure_linux_directory(@root) if Communicator.linux?
      check_directory(@root, 0o022)
      migrate if legacy_session? || (@old && File.file?(@pending))
      @root
    rescue SystemCallError, IOError
      raise Failure.new(:storage), cause: nil
    end

    def legacy_session?
      @old && !File.exist?(@target) && File.file?(File.join(@old, "session.dpapi"))
    end

    private

    def unchanged_file(path, expected)
      actual = check_file(path)
      raise IOError unless actual.dev == expected.dev && actual.ino == expected.ino &&
        actual.size == expected.size && actual.mtime == expected.mtime
    end

    def migrate
      check_directory(@old)
      Dir.mkdir(@parent, 0o700) unless File.exist?(@parent)
      check_directory(@parent)
      lock = File.join(@old, "session.lock")
      check_file(lock)
      begin
        handle = File.open(lock, "r+b")
      rescue Errno::EACCES, Errno::EAGAIN
        # A Windows helper closing asynchronously may still deny file sharing.
        raise Failure.new(:busy), cause: nil
      end
      begin
        raise Failure.new(:busy) unless handle.flock(File::LOCK_EX | File::LOCK_NB)
        raise IOError unless File.identical?(lock, handle)
        if File.file?(@pending)
          finish_locked
        elsif legacy_session?
          copy_locked
          finish_locked
        end
      ensure
        handle.close
      end
    end

    def copy_locked
      stage = File.join(@parent, ".migrate-#{SecureRandom.hex(16)}")
      Dir.mkdir(stage, 0o700)
      names = @files.select { |name| File.exist?(File.join(@old, name)) }
      begin
        raise IOError unless names.include?("session.dpapi")
        names.each do |name|
          source, copy = File.join(@old, name), File.join(stage, name)
          check_file(source)
          File.open(copy, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |out|
            IO.copy_stream(source, out)
            out.fsync
          end
          raise IOError unless Digest::SHA256.file(copy) == Digest::SHA256.file(source)
        end
        File.open(File.join(stage, "migration.pending"), "wb", 0o600) { |out| out.fsync }
        raise IOError if File.exist?(@target)
        File.rename(stage, @target)
      ensure
        if File.directory?(stage)
          (names + ["migration.pending"]).each do |name|
            file = File.join(stage, name)
            File.delete(file) if File.file?(file)
          end
          Dir.rmdir(stage)
        end
      end
    end

    def finish_locked
      check_directory(@target)
      marker = check_file(@pending)
      check_file(File.join(@target, "session.dpapi"))
      # On a retry, an earlier run may have removed some originals already.
      # Check every remaining pair before deleting even the first one.
      pairs = @files.filter_map do |name|
        source, copy = File.join(@old, name), File.join(@target, name)
        next unless File.exist?(source)
        original, migrated = check_file(source), check_file(copy)
        raise IOError unless Digest::SHA256.file(copy) == Digest::SHA256.file(source)
        [source, original, copy, migrated]
      end
      pairs.each do |source, original, copy, migrated|
        unchanged_file(copy, migrated)
        unchanged_file(source, original)
        File.delete(source)
      end
      unchanged_file(@pending, marker)
      File.delete(@pending)
    end
  end
end
