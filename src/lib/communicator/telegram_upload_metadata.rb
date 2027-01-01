# frozen_string_literal: true

require "stringio"
require "zlib"

module Communicator
  # TDLib takes the dimensions and duration from the sending client. Read
  # headers from the confirmed snapshot, never reopen the user's original.
  module TelegramUploadMetadata
    PHOTO_BYTES = 10 * 1024 * 1024

    def self.read(document, token)
      token.raise_if_cancelled!
      bytes = document.bytes
      inspect_file = lambda do |io|
        case document.media_kind
        when :image then photo(io, File.extname(document.name).downcase)
        when :video
          raise Failure.new(:td_video_format) unless VideoFile.mp4?(document.name)
          Movie.new(io).metadata
        else raise Failure.new(:format)
        end
      end
      fields = if bytes.is_a?(AttachmentTransfer)
        metadata = bytes.read(&inspect_file)
        raise Failure.new(:media_storage) unless bytes.valid?
        metadata
      elsif bytes.is_a?(String)
        StringIO.open(bytes, "rb", &inspect_file)
      else
        raise Failure.new(:format)
      end
      token.raise_if_cancelled!
      fields
    rescue SystemCallError, IOError => e
      LocalFile.issue(:read, :media_storage, :unreadable, error: e)
      raise Failure.new(:media_storage), cause: nil
    end

    def self.photo(io, extension)
      raise Failure.new(:td_photo_limits) if io.size > PHOTO_BYTES
      width, height = case extension
      when ".png"
        header = io.read(33)
        if header&.bytesize == 33 && header.start_with?("\x89PNG\r\n\x1a\n\0\0\0\rIHDR".b) &&
            Zlib.crc32(header.byteslice(12, 17)) == header.unpack1("N", offset: 29)
          header.unpack("N2", offset: 16)
        end
      when ".jpeg", ".jpg"
        jpeg_dimensions(io)
      end
      raise Failure.new(:media_mismatch) unless width&.positive? && height&.positive?
      if width + height > 10_000 || [width, height].max > 20 * [width, height].min
        raise Failure.new(:td_photo_limits)
      end
      { "width" => width, "height" => height }
    end

    def self.jpeg_dimensions(io)
      return unless io.read(2) == "\xff\xd8".b
      # Skip variable-size EXIF, colour profile and other marker segments.
      16_384.times do
        return unless io.getbyte == 0xff
        marker = io.getbyte
        if marker == 0xff
          io.pos -= 1
          next
        end
        return if !marker || marker == 0xda || marker == 0xd9
        length = io.read(2)&.unpack1("n")
        return unless length && length >= 2 && length - 2 <= io.size - io.pos
        if [0xc0, 0xc1, 0xc2].include?(marker)
          return if length < 11
          precision, height, width, channels = io.read(6).unpack("CnnC")
          return unless precision == 8 && [1, 3, 4].include?(channels) && length == 8 + 3 * channels
          return [width, height]
        end
        io.pos += length - 2
      end
      nil
    end

    # Use the same bounded ISO box reader as playback. Only an AVC entry
    # in an actual video track counts, never a marker inside arbitrary data.
    class Movie < VideoFile
      MP4_BRANDS = (%w[isom iso2 iso3 iso4 iso5 iso6 iso7 iso8 iso9 mp41 mp42 avc1 hvc1 av01 dash MSNV mp4v] +
        ["M4V "]).freeze

      def metadata
        boxes(@io.size) do |tag, limit|
          case tag
          when "ftyp"
            length = limit - @io.pos
            raise Failure.new(:td_video_format) unless length >= 8 && (length % 4).zero?
            brands = read_header([length, 128].min).scan(/.{4}/mn)
            brands.delete_at(1) # minor version
            raise Failure.new(:td_video_format) unless brands.intersect?(MP4_BRANDS)
          when "moov"
            read_movie(limit)
            @streaming = !@payload
          when "mdat" then @payload = true if limit > @io.pos
          end
          break if @payload && @dimensions
        end
        # Fragmented MP4 may have an unknown duration in both headers.
        seconds = @duration || @track_duration || 0
        raise Failure.new(:td_video_format) unless @payload && @dimensions && seconds <= Telegram::MAX_SECONDS
        { "width" => @dimensions.first, "height" => @dimensions.last,
          "duration" => seconds, "supports_streaming" => @streaming }
      rescue Failure => e
        raise unless e.reason == :media_mismatch
        raise Failure.new(:td_video_format)
      end

      private

      def read_movie(limit)
        boxes(limit) do |tag, last|
          case tag
          when "mvhd" then @duration = duration(last)
          when "trak" then read_track(last) unless @dimensions
          end
        end
      end

      def duration(limit)
        return unless limit - @io.pos >= 20
        version = read_header(1).getbyte(0)
        return unless version.zero? || (version == 1 && limit - @io.pos >= 31)
        wide = version == 1
        @io.pos += wide ? 19 : 11
        scale, ticks = wide ? read_header(12).unpack("NQ>") : read_header(8).unpack("NN")
        return if scale.zero? || ticks.zero? || ticks == (wide ? 0xffff_ffff_ffff_ffff : 0xffff_ffff)
        (ticks + scale - 1) / scale
      end

      def read_track(limit)
        rotated = false
        boxes(limit) do |tag, last|
          case tag
          when "tkhd" then rotated = rotated?(last)
          when "mdia"
            seconds = info = nil
            video = false
            boxes(last) do |child, boundary|
              case child
              when "hdlr" then video = boundary - @io.pos >= 12 && read_header(12).end_with?("vide")
              when "mdhd" then seconds = duration(boundary)
              when "minf" then info = [@io.pos, boundary]
              end
            end
            next unless video && info
            @io.pos = info.first
            @track_duration = seconds
            @dimensions = sample_dimensions(info.last)
          end
        end
        @dimensions.reverse! if rotated && @dimensions
      end

      def rotated?(limit)
        return false if @io.pos == limit
        offset = read_header(1).getbyte(0) == 1 ? 51 : 39
        return false if limit - @io.pos < offset + 20
        @io.pos += offset
        a, b, _, c, d = read_header(20).unpack("l>5")
        a.zero? && d.zero? && b.abs == 65_536 && c == -b
      end

      def sample_dimensions(limit)
        boxes(limit) do |tag, last|
          next unless tag == "stbl"
          boxes(last) do |child, finish|
            next unless child == "stsd" && finish - @io.pos >= 8
            next unless read_header(8).unpack1("x4N").positive?
            boxes(finish) do |codec, boundary|
              return unless %w[avc1 avc3].include?(codec) && boundary - @io.pos >= 78
              dimensions = read_header(28).unpack("x24n2")
              return unless dimensions.all?(&:positive?)
              @io.pos += 50
              boxes(boundary) do |extra, stop|
                return dimensions if extra == "avcC" && stop - @io.pos >= 7 && read_header(1).getbyte(0) == 1
              end
            end
          end
        end
        nil
      end
    end
  end
end
