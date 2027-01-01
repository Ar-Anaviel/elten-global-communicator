# Inspect native headers without running the binaries, even for the build host.
module EgkBinaryArchitecture
  PE_MACHINES = { "windows-x64" => 0x8664, "windows-arm64" => 0xaa64 }.freeze
  ELF_MACHINES = { "linux-x64" => 62, "linux-arm64" => 183 }.freeze

  module_function

  # Older ARM64 installers included an extra x64 Telegram runtime.
  # Inspect it only when reading a previous package during an upgrade.
  def check_previous_telegram!(directory, target, entries)
    return unless target == "windows-arm64"
    entries.grep(%r{\A(?:bin/windows-arm64/)?telegram/x64/(?:egc-telegram\.exe|libtdjson\.dll|ntgcalls\.dll)\z}).each do |name|
      File.open(File.join(directory, name), "rb") { |io| check!(io, "windows-x64", name) }
    end
  end

  def check!(io, target, name)
    header = io.read(64)
    valid = header&.bytesize == 64 && case target
    when "osx-arm64"
      header.unpack("V2") == [0xfeedfacf, 0x0100000c]
    when *PE_MACHINES.keys
      offset = header.unpack1("@60V")
      header.start_with?("MZ") && offset.between?(64, io.size - 6) &&
        io.seek(offset) == 0 && io.read(6) == "PE\0\0".b + [PE_MACHINES.fetch(target)].pack("v")
    when *ELF_MACHINES.keys
      elf64?(header, io.size, ELF_MACHINES.fetch(target), name.end_with?(".so"))
    end
    raise "Wrong architecture or invalid header for #{target}: #{name}" unless valid
  end

  def elf64?(header, size, machine, library)
    return false unless header.start_with?("\x7fELF\x02\x01\x01".b) # ELF64, little endian, current version
    type, arch, version, entry, offset, header_size, stride, count = header.unpack("@16vvVQ<Q<@52vvv")
    return false unless arch == machine && version == 1 && header_size == 64
    return false unless offset >= header_size && stride == 56 && count.positive? && offset + count * stride <= size
    # Position-independent executables and shared objects can both use ET_DYN.
    library ? type == 3 : [2, 3].include?(type) && entry.positive?
  end
end
