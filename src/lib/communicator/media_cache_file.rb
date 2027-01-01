# frozen_string_literal: true

require "openssl"
require "securerandom"

module Communicator
  # The player and export code keep owning their ordinary temporary files.
  # Only an authenticated, encrypted copy survives their cleanup.
  class MediaCacheFile
    HEADER = 182
    NONCE = 12
    TAG = 16
    OVERHEAD = HEADER + NONCE + TAG
    CHUNK = AttachmentTransfer::CHUNK

    def initialize(key, identity, token)
      @key, @identity, @token = key, identity, token
    end

    def inspect = "#<MediaCacheFile>"

    def write(out, value)
      file = value.is_a?(DownloadedFile)
      bytes = file ? value.bytes : value
      name = file ? value.name.b : "".b
      raise IOError if name.bytesize > 180 || (file && !value.valid?)
      disk = bytes.is_a?(AttachmentTransfer)
      nonce = SecureRandom.random_bytes(NONCE)
      cipher = OpenSSL::Cipher.new("aes-256-gcm")
      cipher.encrypt
      cipher.key = @key
      cipher.iv = nonce
      cipher.auth_data = @identity
      out.write(nonce, cipher.update([disk ? 1 : 0, name.bytesize, name].pack("CCa180")))
      if disk
        bytes.read do |input|
          while (chunk = input.read(CHUNK))
            @token.raise_if_cancelled!
            out.write(cipher.update(chunk))
          end
        end
        raise IOError unless bytes.valid?
      else
        @token.raise_if_cancelled!
        out.write(cipher.update(bytes))
      end
      out.write(cipher.final, cipher.auth_tag(TAG))
      raise IOError unless out.pos == bytes.bytesize + OVERHEAD
    end

    def read(input, voice:, expected:)
      size = input.stat.size - OVERHEAD
      raise IOError if size <= 0 || (expected && expected != size)
      cipher = OpenSSL::Cipher.new("aes-256-gcm")
      cipher.decrypt
      cipher.key = @key
      cipher.iv = input.read(NONCE)
      input.seek(-TAG, IO::SEEK_END)
      cipher.auth_tag = input.read(TAG)
      cipher.auth_data = @identity
      input.seek(NONCE)
      disk, length, raw = cipher.update(input.read(HEADER)).unpack("CCa180")
      raise IOError unless length <= 180 && voice == length.zero? && [0, 1].include?(disk)
      name = raw.byteslice(0, length).force_encoding(Encoding::UTF_8)
      if disk == 1
        temporary = AttachmentTransfer.new
        temporary.write { |out| decrypt(input, cipher, size) { |bytes| out.write(bytes) } }
        result = voice ? temporary.finish(size) : temporary.downloaded(name, size)
      else
        raise IOError if size > Document::MAX_BYTES
        data = String.new(encoding: Encoding::BINARY, capacity: size)
        decrypt(input, cipher, size) { |bytes| data << bytes }
        return data if voice
        raise IOError unless DownloadedFile.valid_name?(name)
        DownloadedFile.new(name.freeze, data.freeze)
      end
    ensure
      temporary&.close unless result
    end

    private

    def decrypt(input, cipher, size)
      remaining = size
      while remaining.positive?
        @token.raise_if_cancelled!
        chunk = input.read([CHUNK, remaining].min)
        raise IOError unless chunk
        remaining -= chunk.bytesize
        yield cipher.update(chunk)
      end
      yield cipher.final
      @token.raise_if_cancelled!
    end
  end
end
