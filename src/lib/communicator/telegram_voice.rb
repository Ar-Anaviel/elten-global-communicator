module Communicator
  module TelegramVoice
    AUDIO_NAMES = { "audio/ogg" => "Telegram.ogg", "audio/opus" => "Telegram.opus",
      "audio/mpeg" => "Telegram.mp3", "audio/mp4" => "Telegram.m4a",
      "audio/flac" => "Telegram.flac", "audio/wav" => "Telegram.wav" }.freeze

    class TelegramAttachment < DownloadableMedia
      attr_reader :file_id

      def initialize(file_id:, **fields)
        @file_id = file_id
        super(**fields)
      end

      def ==(other)
        super && file_id == other.file_id
      end
    end

    # A cached copy must still match the message and its current permissions.
    # The revision excludes transient TDLib file paths and download progress.
    def verify_download(chat, message, token)
      item, = checked_attachment(chat, message, token)
      if message.forward_revision && telegram_forward_revision(item) != message.forward_revision
        raise Failure.new(:unavailable)
      end
      token.raise_if_cancelled!
      true
    end

    def download(chat, message, token)
      _, file = checked_attachment(chat, message, token)
      target = message.attachment
      read_telegram_file(file, token, :download) do |data, size|
        result = if data.is_a?(AttachmentTransfer)
          data.downloaded(target.name, size)
        else
          DownloadedFile.decode(target.name, data, size)
        end
        checked_attachment(chat, message, token)
        token.raise_if_cancelled!
        result
      end
    end

    def voice(chat, message, token)
      @voice_target = nil
      raise Failure.new(:unavailable) unless message.voice_seconds
      _, file = checked_attachment(chat, message, token)
      read_telegram_file(file, token, :voice) do |data, size|
        bytes = decode_voice(data, size)
        checked_attachment(chat, message, token)
        token.raise_if_cancelled!
        cached_voice_ready(chat, message)
        bytes
      end
    end

    def cached_voice_ready(chat, message)
      @voice_target = [chat.key, message.id, message.attachment.file_id]
    end

    def voice_played(chat, message, token)
      target = @voice_target
      raise Failure.new(:unavailable) unless target && target.first(2) == [chat.key, message.id]
      @voice_target = nil
      item, file = checked_attachment(chat, message, token)
      raise Failure.new(:unavailable) unless target.last == file["id"]
      return if message.mine || item.dig("content", "is_listened")
      request("openMessageContent", "ok", token, "chat_id" => item["chat_id"], "message_id" => item["id"])
    end

    private

    def telegram_attachment(item, media)
      return unless media.is_a?(MediaInfo) && !item["sending_state"] && visible?(item)
      content = item["content"]
      field = MediaInfo::TELEGRAM_TYPES.fetch(content["@type"]).last
      part = content[field]
      return unless part.is_a?(Hash) && !content["has_spoiler"] && !content["is_secret"]
      name = part["file_name"]
      video = false
      case media.kind
      when "video", "video_note", "animation"
        video = true
        name = VideoFile.received_name(name, part["mime_type"], fallback: "Telegram", note: media.kind == "video_note")
        file = MediaInfo.telegram_file(part, media.kind)
      when "document", "audio"
        # A track may lack an original file name. Keep document rules intact
        # and never replace an unsafe name or infer the type from a title.
        if media.kind == "audio" && (name.nil? || name == "")
          name = AUDIO_NAMES[part["mime_type"]]
        end
        file = MediaInfo.telegram_file(part, media.kind)
      when "voice"
        return unless telegram_voice_duration(item)
        file = MediaInfo.telegram_file(part, media.kind)
        name = "Telegram.ogg"
      when "photo"
        sizes = part["sizes"]
        return unless sizes.is_a?(Array)
        variants = sizes.filter_map { |entry| entry["photo"] if entry.is_a?(Hash) }
        file = variants.select { |entry| downloadable_file?(entry) }.max_by { |entry| entry["size"] }
        name = "Telegram.jpg"
      else
        return
      end
      return unless downloadable_file?(file) && DownloadedFile.valid_name?(name, video: video)
      info = TelegramAttachment.new(kind: media.kind, name: name.dup.freeze, bytes: file["size"],
        seconds: media.seconds, count: 1, file_id: file["id"])
      [info, file]
    end

    def downloadable_file?(file)
      file.is_a?(Hash) && file["@type"] == "file" && file["id"].is_a?(Integer) &&
        file["id"].between?(1, 2_147_483_647) && file["size"].is_a?(Integer) &&
        file["size"].between?(1, (1 << 53) - 1)
    end

    def checked_attachment(chat, message, token)
      raise Failure.new(:unavailable) unless message.attachment.is_a?(TelegramAttachment)
      row = verify(chat, token)
      item = fetch_message(row, message.id, token)
      text, media = body(item.fetch("content"))
      info, file = telegram_attachment(item, media)
      unless info && info == message.attachment && text == message.text && telegram_voice_duration(item) == message.voice_seconds &&
          item["date"] == message.time.to_i && item["is_outgoing"] == message.mine
        raise Failure.new(:unavailable)
      end
      rights = properties(row, item, token)
      if rights["can_be_saved"] != true || rights["has_protected_content_by_current_user"] || rights["has_protected_content_by_other_user"]
        raise Failure.new(:unavailable)
      end
      [item, file]
    end

    def read_telegram_file(file, token, stage)
      id, size = file.values_at("id", "size")
      local = file["local"]
      raise Failure.new(:unavailable) unless local.is_a?(Hash) && !local["is_downloading_active"]
      unless local["is_downloading_completed"]
        unless local["can_be_downloaded"] == true && local["path"] == "" && local["downloaded_size"] == 0
          raise Failure.new(:unavailable)
        end
        owned = true
        file = request("downloadFile", "file", token, "file_id" => id, "priority" => 16,
          "offset" => 0, "limit" => size, "synchronous" => true)
      end
      unless file["id"] == id && file["size"] == size && file["local"].is_a?(Hash) &&
          file.dig("local", "is_downloading_completed") == true && cached_media?(file)
        raise Failure.new(:unavailable)
      end
      if size > Document::MAX_BYTES
        transfer = AttachmentTransfer.new
        transfer.write { |out| copy_telegram_file(id, size, token, out) }
        result = yield transfer, size
      else
        part = request("readFilePart", "data", token, "file_id" => id, "offset" => 0, "count" => size)
        yield part["data"], size
      end
    ensure
      begin
        Secrets.erase_media(part)
        cleanup_media(id, stage) if owned
        cleaned = true
      ensure
        transfer&.close unless result && cleaned
      end
    end

    def copy_telegram_file(id, size, token, out)
      offset = 0
      while offset < size
        token.raise_if_cancelled!
        count = [size - offset, AttachmentTransfer::CHUNK].min
        begin
          part = request("readFilePart", "data", token, "file_id" => id, "offset" => offset, "count" => count)
          data = DownloadedFile.decode_sized_bytes(part["data"], count)
          LocalExport.write(out, data)
          offset += count
        ensure
          Secrets.erase_media(part)
          Secrets.erase(data)
        end
      end
    end

    def telegram_voice_duration(item)
      return unless item.dig("content", "@type") == "messageVoiceNote" && visible?(item) && !item["sending_state"]
      note = item.dig("content", "voice_note")
      return unless note.is_a?(Hash) && note["voice"].is_a?(Hash)
      id, size = note["voice"].values_at("id", "size")
      return unless id.is_a?(Integer) && id.between?(1, 2_147_483_647)
      return unless size.is_a?(Integer) && size.between?(47, (1 << 53) - 1)
      return if item.dig("content", "has_spoiler") || item.dig("content", "is_secret")
      MediaInfo.voice_duration(note["duration"])
    end

    def cached_media?(file)
      return false unless file["local"].is_a?(Hash)
      path = file.dig("local", "path")
      root = @api.dir
      return false unless path.is_a?(String) && root.is_a?(String)
      if Communicator.posix?
        return false unless root.start_with?("/") && !root.start_with?("//") && !path.include?("\\")
      else
        return false unless root.match?(%r{\A[A-Za-z]:[\\/]})
        root = root.tr("\\", "/")
        path = path.tr("\\", "/")
      end
      prefix = root.delete_suffix("/") + "/"
      return false if prefix.match?(%r{\A(?:[A-Za-z]:)?/\z|(?:\A|/)\.{1,2}/|//|[[:cntrl:]]})
      return false unless path.start_with?(prefix) && path != prefix
      path.delete_prefix(prefix).split("/", -1).all? do |name|
        !name.empty? && !name.end_with?(".", " ") && !name.match?(/[:[:cntrl:]]/)
      end
    end

    def decode_voice(data, size)
      if data.is_a?(AttachmentTransfer)
        prefix = data.finish(size).read { |input| input.read(512) }
        raise Failure.new(:format) unless prefix && DownloadedFile.ogg_opus?(prefix)
        return data
      end
      bytes = DownloadedFile.decode_sized_bytes(data, size)
      raise Failure.new(:format) unless DownloadedFile.ogg_opus?(bytes)
      bytes
    end

    def cleanup_media(id, stage)
      token = EltenAPI::Tasks::CancellationToken.new
      target = { "file_id" => id }
      file = request("getFile", "file", token, target)
      return unless file["id"] == id && file["local"].is_a?(Hash)
      if file.dig("local", "is_downloading_active")
        request("cancelDownloadFile", "ok", token, target.merge("only_if_pending" => false))
        file = request("getFile", "file", token, target)
      end
      if file["id"] == id && cached_media?(file) && file.dig("local", "can_be_deleted")
        request("deleteFile", "ok", token, target)
      end
    rescue Failure => e
      td_fallback(:cleanup, e)
      @log.record(stage, e.reason, network: :telegram, error: e)
    end
  end
end
