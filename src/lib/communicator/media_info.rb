module Communicator
  # Apply decimal units only when presenting a size. Transfers, limits and
  # totals always use the original byte count.
  module MediaSize
    def self.text(bytes)
      scale, label = case bytes
      when 1_000_000_000.. then [1_000_000_000, Language.text("%{size} GB")]
      when 1_000_000.. then [1_000_000, Language.text("%{size} MB")]
      when 1...1000 then return Language.text("less than 1 kB")
      else [1000, Language.text("%{size} kB")]
      end
      number = bytes.fdiv(scale).round(2).to_s.delete_suffix(".0")
      number.tr!(".", ",") if Language.polish?
      label % { size: number }
    end
  end

  class MediaInfo < Data.define(:kind, :name, :bytes, :seconds, :count)
    MAX_SECONDS = (1 << 31) - 1
    TYPES = %w[document photo video audio voice video_note animation sticker file].freeze
    TELEGRAM_TYPES = {
      "messageDocument" => %w[document document],
      "messagePhoto" => %w[photo photo],
      "messageVideo" => %w[video video],
      "messageAudio" => %w[audio audio],
      "messageAnimation" => %w[animation animation],
      "messageVoiceNote" => %w[voice voice_note],
      "messageVideoNote" => %w[video_note video_note],
      "messageSticker" => %w[sticker sticker]
    }.freeze

    def self.build(kind, name, bytes, seconds)
      return true unless TYPES.include?(kind)
      name = nil unless name.is_a?(String) && name.size.between?(1, 200) &&
        name.valid_encoding? && !name.match?(%r{[[:cntrl:]\\/:*?"<>|\p{Cf}]}) && !%w[. ..].include?(name.strip)
      bytes = nil unless bytes.is_a?(Integer) && bytes.between?(1, (1 << 53) - 1)
      seconds = nil unless seconds.is_a?(Numeric) && seconds.between?(1, MAX_SECONDS)
      new(kind, name&.strip, bytes, seconds&.to_i, 1)
    end

    def self.voice_duration(seconds)
      seconds if seconds.is_a?(Integer) && seconds.between?(0, MAX_SECONDS)
    end

    def self.whatsapp(row)
      return false unless row["attachment"] == true
      media = row["media"]
      return true unless media.is_a?(Hash)
      type = row["downloadable"] == true ? DownloadableMedia : MediaInfo
      type.build(media["kind"], media["name"], media["bytes"], media["seconds"])
    end

    def self.telegram(content)
      kind, field = TELEGRAM_TYPES[content["@type"]]
      return false unless kind
      return true if content["has_spoiler"]
      part = content[field]
      return build(kind, nil, nil, nil) unless part.is_a?(Hash)
      # A photo has multiple resolutions, so no single file size describes it.
      file = telegram_file(part, kind) unless kind == "photo"
      bytes = file["size"] if file.is_a?(Hash)
      build(kind, part["file_name"], bytes, part["duration"])
    end

    def self.telegram_file(part, kind)
      part[kind == "video_note" ? "video" : kind]
    end

    def self.beeper(entries)
      return false if !entries || entries == []
      return true unless entries.is_a?(Array)
      return new("file", nil, nil, nil, entries.size) if entries.size > 1
      item = entries.first
      return true unless item.is_a?(Hash)
      kind = if item["isSticker"] == true
        "sticker"
      elsif item["isGif"] == true
        "animation"
      elsif item["isVoiceNote"] == true
        "voice"
      else
        { "img" => "photo", "video" => "video", "audio" => "audio" }.fetch(item["type"], "file")
      end
      build(kind, item["fileName"], item["fileSize"], item["duration"])
    end
  end

  class DownloadableMedia < MediaInfo
  end

  class MediaGroup < Data.define(:parts, :total)
    Part = Data.define(:media, :token)

    def overlaps?(other)
      other.is_a?(MediaGroup) && parts.map(&:token).intersect?(other.parts.map(&:token))
    end

    def self.from_bridge(row)
      entries = row["attachments"]
      return true unless entries.is_a?(Array) && !entries.empty?
      total = row["album"] == true ? row.fetch("album_size", entries.size) : entries.size
      return true unless total.is_a?(Integer) && total.between?([entries.size, 2].max, 0xffff_ffff)
      parts = entries.map do |entry|
        return true unless entry.is_a?(Hash) && entry["token"].is_a?(String) &&
          entry["token"].match?(/\A[0-9a-f]{32}\z/)
        type = entry["downloadable"] == true ? DownloadableMedia : MediaInfo
        media = type.build(entry["kind"], entry["name"], entry["bytes"], entry["seconds"])
        return true unless media.is_a?(MediaInfo)
        Part.new(media, entry["token"].dup.freeze)
      end
      return true unless parts.map(&:token).uniq.size == parts.size
      new(parts.freeze, total)
    end
  end

  module MediaLabels
    extend self

    def preview_text(text, kind = nil)
      return Language.text("Message deleted.") if kind == "deleted"
      return media_types[kind] unless text.is_a?(String)
      excerpt = Communicator.label(text, text.size).gsub(/[[:space:]]+/, " ")
      return media_types[kind] if excerpt.empty?
      excerpt.size <= 240 ? excerpt : excerpt[0, 239].rstrip + "…"
    end

    def photo_count(count)
      short = (2..4).cover?(count % 10) && !(12..14).cover?(count % 100)
      (short ? Language.text("%{count} photos") : Language.text("%{count} photos", :many)) % { count: count }
    end

    def group_label(group)
      count = group.parts.size
      if count < group.total
        return Language.text("Album. Loaded %{count} of %{total}.") % { count: count, total: group.total }
      end
      return photo_count(count) if group.parts.all? { |part| part.media.kind == "photo" }
      Language.text("Attachments. Number of files. %{count}") % { count: count }
    end

    def voice_message?(item)
      item.voice_seconds || (item.attachment.is_a?(MediaInfo) && item.attachment.kind == "voice")
    end

    private

    def attachment_parts(item)
      case item.attachment
      when MediaGroup then item.attachment.parts
      when MediaInfo then [MediaGroup::Part.new(item.attachment, nil)]
      else []
      end
    end

    def media_types
      { "photo" => Language.text("Photo"), "video" => Language.text("Video"), "audio" => Language.text("Audio file"),
        "voice" => Language.text("Voice message"), "video_note" => Language.text("Video message"),
        "document" => Language.text("Document"), "file" => Language.text("File"), "animation" => Language.text("Animation"),
        "sticker" => Language.text("Sticker") }
    end

    def attachment_label(message, details: false, media: message.attachment)
      return group_label(media) if media.is_a?(MediaGroup)
      known = media.is_a?(MediaInfo)
      return Language.text("Attachments. Number of files. %{count}") % { count: media.count } if known && media.count > 1
      duration = message.voice_seconds || (media.seconds if known)
      type = if message.voice_seconds
        Language.text("Voice message")
      elsif known
        media_types.fetch(media.kind)
      else
        Language.text("Attachment")
      end
      parts = [type]
      parts << media.name if known && !media.name.to_s.empty?
      if duration && duration.positive?
        parts << Language.text("%{minutes} min %{seconds} s") % { minutes: duration / 60, seconds: duration % 60 }
      end
      if details && known && media.bytes
        parts << Language.text("Size %{size}") % { size: MediaSize.text(media.bytes) }
      end
      parts.join(". ")
    end
  end
end
