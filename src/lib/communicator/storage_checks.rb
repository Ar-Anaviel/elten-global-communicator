module Communicator
  module StorageChecks
    private

    def check_directory(path, mask = 0o077, posix: Communicator.posix?)
      real = File.realpath(path).tr("\\", "/")
      expected = File.expand_path(path).tr("\\", "/")
      same = File::ALT_SEPARATOR ? real.casecmp?(expected) : real == expected
      stat = File.lstat(path)
      raise IOError unless same && stat.directory?
      raise IOError if posix && (!stat.owned? || (stat.mode & mask) != 0)
    end

    def check_file(path, posix: Communicator.posix?)
      stat = File.lstat(path)
      raise IOError unless stat.file? && stat.nlink == 1
      raise IOError if posix && (!stat.owned? || (stat.mode & 0o077) != 0)
      stat
    end
  end
end
