module Communicator
  module BridgeMessages
    def drain_calls = @pipe.drain_calls

    def close
      @voice_codec = @voice_chats = nil
      return @pipe.close unless @pipe.respond_to?(:shutdown)
      @pipe.shutdown { |reason| @log.record(self.class::CLOSING_STAGE, reason) }
    end

    def history(chat, cursor, token)
      page = query(:history, "history", chat, token, "cursor" => cursor)
      history_page(page, cursor)
    end

    def history_page(page, cursor)
      items = Communicator.chronological(Page.merge_rows(rows(page).map { |row| message(row) }))
      older = page["cursor"]
      older = nil if older == "" || older == cursor
      Page.new(items, older && identifier(older))
    end

    def verify_schedule_target(chat, token)
      data = query(:schedule_target, "schedule_target", chat, token, "account" => identifier(@account.id))
      unless data["ok"] == true && data["account"] == @account.id && data["chat"] == chat.id &&
          contact(data["title"]) == chat.title && data["group"] == chat.group
        raise Failure.new(:unavailable)
      end
      data
    end

    def send_text(chat, text, token, reply_to: nil)
      raise Failure.new(:readonly) if chat.readonly
      MessageLimits.validate!(chat.account.network, text)
      stage = chat.account.network == "messenger" ? :ms_text : :reply
      query(stage, "send", chat, token, "text" => text, "reply_to" => reply_to).fetch("id")
    end

    private def caption_fields(chat, kind, caption)
      return {} if caption.nil? || caption == ""
      MessageLimits.validate_caption!(chat.account.network, caption)
      if kind == :document && chat.account.network == "messenger" && end_to_end(chat)
        raise Failure.new(:caption_unsupported)
      end
      { "text" => caption }
    end

    def send_album(chat, files, token, caption: nil)
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      kind = MediaAlbum.validate(chat, files)
      fields = caption_fields(chat, kind, caption)
      result = query(:album, "album", chat, token, fields.merge("items" => MediaAlbum.items(files)))
      raise Failure.new(:uncertain) unless result.is_a?(Hash) && result["ok"] == true
      if chat.account.network == "messenger"
        id = identifier(result["id"], :uncertain)
        return caption_warning(result, caption) || id
      end
      ids = result["ids"]
      unless ids.is_a?(Array) && ids.size == files.size && ids.uniq.size == files.size && ids.all? { |id| valid_identifier?(id) }
        raise Failure.new(:uncertain)
      end
      ids
    end

    def edit_message(chat, message, text, token)
      MessageLimits.validate!(chat.account.network, text)
      change(:edit, chat, message, token, "text" => text)
    end

    def delete_message_scopes(chat, item, token)
      stored_deletion_scopes(chat, item, token)
    end

    private def stored_deletion_scopes(chat, item, token)
      raise Failure.new(:unsupported) unless item.deletion
      current = message_info(chat, item.id, token).message
      MessageDeletion.check!(item, current)
      item.deletion.scopes & current.deletion.scopes
    end

    def delete_message(chat, item, scope, token)
      raise Failure.new(:format) unless MessageDeletion::SCOPES.include?(scope)
      scopes = stored_deletion_scopes(chat, item, token)
      # For an incoming WhatsApp group message the bridge verifies the
      # administrator role on the server inside the delete command itself.
      moderation = scope == :everyone && chat.account.network == "whatsapp" && chat.group && !item.mine &&
        !item.deleted && scopes.include?(:me)
      raise Failure.new(:denied) unless moderation || scopes.include?(scope)
      token.raise_if_cancelled!
      account = identifier(chat.account.id)
      fields = { "account" => account, "id" => identifier(item.id), "scope" => scope.to_s,
        "delete_revision" => item.deletion.revision }
      result = query(:delete_message, "delete", chat, token, fields)
      unless result.is_a?(Hash) && result["ok"] == true && result["account"] == account &&
          result["chat"] == chat.id && result["id"] == item.id && result["scope"] == scope.to_s
        raise Failure.new(:uncertain)
      end
      if scope == :me && chat.account.network == "whatsapp"
        @log.detail(:delete_result, :ok, network: :whatsapp, delete_scope: scope,
          accepted: true, echo_observed: result["echo_observed"] == true, unconfirmed: true)
      end
      return true unless scope == :everyone
      # Use only a matching marker, never the old text or attachment.
      row = result["message"]
      permission = if row.is_a?(Hash) && row["deleted"] == true && row["id"] == item.id &&
          row["mine"] == item.mine && row["time"] == item.time.to_i
        deletion_permission(row)
      end
      Message.removed(item.id, item.sender, item.time, item.mine, permission)
    end

    def react(chat, message, emoji, token)
      change(:react, chat, message, token, "emoji" => emoji)
    end

    def set_muted(chat, value, token, seconds: nil)
      NetworkMute.validate!(chat.account.network, value, seconds)
      fields = { "value" => value }
      fields["seconds"] = seconds if seconds
      query(:mute, "mute", chat, token, fields)
      chat.with(muted: value)
    end

    def message_info(chat, id, token)
      result = query(:message_info, "info", chat, token, "id" => identifier(id))
      item = message(result["message"])
      raise Failure.new(:unavailable) unless id == item.id
      names = result["delivered"]
      names = [] unless names.is_a?(Array)
      times = result["delivered_at"]
      times = [] unless times.is_a?(Array) && times.size == names.size
      delivered = names.each_with_index.map { |name, index| receipt(name, times[index]) }
      readers = Array(result["readers"]).filter_map do |row|
        next unless row.is_a?(Hash)
        receipt(row["name"], row["time"])
      end
      status = item.status || state(result["status"])
      status = "DELIVERED" if !delivered.empty? && status != "READ"
      status = "READ" unless readers.empty?
      MessageInfo.new(item, status, delivered, readers)
    end

    def forward_message(chat, item, target, token)
      unless chat.account == target.account && chat.key != target.key && item.forwardable == true && !target.readonly
        raise Failure.new(:denied)
      end
      MessageLimits.validate!(target.account.network, item.text, attachment: item.attachment || item.voice_seconds)
      fields = { "id" => identifier(item.id), "target" => identifier(target.id), "text" => item.text }
      fields["forward_token"] = item.forward_revision if item.forward_revision
      if chat.account.network == "messenger"
        encrypted = end_to_end(chat)
        raise Failure.new(:denied) if encrypted.nil? || encrypted != end_to_end(target)
        fields["e2ee"] = encrypted
      end
      token.raise_if_cancelled!
      if fields["forward_token"] && item.attachment.is_a?(MediaInfo) &&
          (!item.attachment.bytes || item.attachment.bytes > Document::MAX_BYTES)
        handle = AttachmentTransfer.new
        fields["transfer"] = handle.id
      end
      query(:forward, "forward", chat, token, fields)
      item.id
    ensure
      handle&.close
    end

    private

    # Own only the encoded transfer copy. The document or recording may
    # still be needed by the editor if the user retries a failed upload.
    def with_upload_data(bytes)
      encoded = [bytes].pack("m0")
      yield encoded
    ensure
      Secrets.erase(encoded)
    end

    def with_upload_fields(bytes)
      if bytes.is_a?(AttachmentTransfer)
        raise Failure.new(:media_storage) unless bytes.valid?
        yield({ "transfer" => bytes.id })
      else
        raise Failure.new(:format) unless bytes.is_a?(String) && bytes.bytesize.between?(1, Document::MAX_BYTES)
        with_upload_data(bytes) { |encoded| yield({ "data" => encoded }) }
      end
    end

    def download_body(media, token, preserve_name: false, stream: false)
      video = VideoFile.native?(media)
      if preserve_name && DownloadedFile.valid_name?(media.name, video: video) &&
          !(video && File.extname(media.name).casecmp?(".video"))
        original = media.name
      end
      if !stream && media.bytes && media.bytes.between?(1, Document::MAX_BYTES)
        decode = lambda do |result|
          name = original || result["name"]
          raise Failure.new(:format) unless DownloadedFile.valid_name?(name, video: video)
          size = result.fetch("size", media.bytes)
          raise Failure.new(:media_mismatch) if size != media.bytes
          DownloadedFile.decode(name, result["data"], size)
        end
        yield nil, decode
      else
        AttachmentTransfer.receive(original, media.bytes, token, video: video) do |transfer|
          yield transfer.id, ->(result) { result }
        end
      end
    end

    def download_voice(item, token, field)
      if AttachmentTransfer.voice_file?(item)
        AttachmentTransfer.receive(nil, item.attachment.bytes, token, voice: true) do |transfer|
          yield transfer.id, ->(result) { result }
        end
      else
        size = item.attachment.bytes if item.attachment.is_a?(MediaInfo)
        yield nil, lambda { |result|
          size ? DownloadedFile.decode_sized_bytes(result[field], size) : DownloadedFile.decode_bytes(result[field])
        }
      end
    end

    def with_media_response(result, id, token, part: nil)
      raise Failure.new(:unavailable) unless result["id"] == id && result["attachment_token"] == part&.token
      token.raise_if_cancelled!
      yield result
    ensure
      Secrets.erase_media(result)
    end

    def query(stage, operation, chat, token, fields = {})
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      @log.track(stage, network: chat.account.network) do |step|
        payload = fields.merge("op" => operation, "chat" => identifier(chat.id))
        data = chat_request(payload, token, step)
        identifier(data["id"], :uncertain) if operation == "send" || operation == "forward"
        data
      end
    end

    def deletion_permission(row)
      revision = row["delete_revision"]
      return unless revision.is_a?(String) && revision.match?(/\A[0-9a-f]{32}\z/) && [true, false].include?(row["mine"])
      scopes = []
      scopes << :me if row["can_delete_me"] == true
      scopes << :everyone if !row["deleted"] && row["can_delete_everyone"] == true && row["mine"] == true
      MessageDeletion::Permission.new(revision.dup.freeze, scopes.freeze)
    end

    def receipt(value, seconds)
      name = contact(value)
      time = timestamp(seconds) if seconds.is_a?(Integer) && seconds.between?(1, 32_503_680_000)
      Receipt.new(name.empty? ? nil : name, time)
    end

    def change(stage, chat, original, token, fields)
      current = message_info(chat, original.id, token).message
      raise Failure.new(:unavailable) unless !current.deleted && current.mine == original.mine && current.text == original.text &&
        current.time == original.time && current.actions.same_controls?(original.actions)
      result = query(stage, stage.to_s, chat, token, fields.merge("id" => identifier(current.id)))
      raise Failure.new(:uncertain) unless result["id"] == current.id
    end

    def rows(data)
      items = data["items"]
      raise Failure.new(:format) unless items.is_a?(Array) && items.all? { |row| row.is_a?(Hash) }
      items
    end

    def timestamp(time)
      raise Failure.new(:format) unless time.is_a?(Integer) && time.between?(0, 32_503_680_000)
      Time.at(time).getlocal
    end

    def valid_identifier?(id)
      id.is_a?(String) && id.bytesize.between?(1, 4096) && id.valid_encoding? && !id.match?(/[[:cntrl:]]/)
    end

    def identifier(id, reason = :format)
      raise Failure.new(reason) unless valid_identifier?(id)
      id
    end

    def contact(value)
      name = Communicator.label(value)
      return "" if name.match?(/@(?:lid|s\.whatsapp\.net|g\.us|hosted\.lid|hosted)\z/i)
      return "" if name.match?(/\A[0-9]{6,}(?:-[0-9]+)?\z/)
      name
    end

    def state(value)
      value if %w[SUCCESS DELIVERED READ PENDING FAIL_RETRIABLE FAIL_PERMANENT].include?(value)
    end

    def message_states(rows)
      raise Failure.new(:format) unless rows.is_a?(Array) && rows.size <= 400
      rows.to_h do |row|
        raise Failure.new(:format) unless row.is_a?(Hash)
        mine = row["mine"] == true
        unread = row["unread"] if !mine && [true, false].include?(row["unread"])
        details = [mine, contact(row["sender"]), mine ? state(row["status"]) : nil, unread]
        details.push(:deleted, deletion_permission(row)) if row["deleted"] == true
        [identifier(row["id"]), details]
      end
    end

    def reaction_rows(rows)
      return [] unless rows.is_a?(Array)
      rows.filter_map do |row|
        next unless row.is_a?(Hash) && (emoji = Reactions.normalise(row["emoji"]))
        Reaction.new(emoji, contact(row["name"]), row["mine"] == true, 1)
      end
    end

    def reaction_events(page, chats)
      rows = page["reaction_events"]
      return [] unless rows.is_a?(Array)
      known = chats.to_h { |chat| [chat.id, chat] }
      rows.filter_map do |row|
        next unless row.is_a?(Hash) && (chat = known[row["chat"]])
        next unless (emoji = Reactions.normalise(row["emoji"]))
        id = row["id"]
        next unless valid_identifier?(id)
        ReactionEvent.new(chat.key, id, contact(row["name"]), emoji, nil, row["mine"] == true)
      end
    end

    def message(row)
      raise Failure.new(:format) unless row.is_a?(Hash)
      if row["deleted"] == true
        return Message.removed(identifier(row["id"]), contact(row["sender"]), timestamp(row["time"]),
          row["mine"] == true, deletion_permission(row))
      end
      text = Communicator.message_text(row["text"])
      link = row["reply_to"]
      link = nil if link == "" || link == row["id"]
      grouped = row.key?("attachments")
      media = grouped ? MediaGroup.from_bridge(row) : MediaInfo.whatsapp(row)
      token = row["media_token"]
      if !grouped && media.is_a?(DownloadableMedia) && token.is_a?(String) && token.match?(/\A[0-9a-f]{32}\z/)
        media_revision = token.dup.freeze
      end
      forwardable = row["forwardable"] == true && (!grouped || media.is_a?(MediaGroup)) && row["album"] != true
      Message.new(identifier(row["id"]), contact(row["sender"]), text,
        timestamp(row["time"]), row["mine"] == true, media, link && identifier(link),
        row["unread"] == true && row["mine"] == false, row["mine"] == true ? state(row["status"]) : nil,
        MessageActionsState.new(row["can_edit"] == true, row["edited"] == true, row["can_react"] == true,
          Reactions.normalise(row["reaction"]), reaction_rows(row["reactions"])),
        !grouped && row["voice"] == true ? MediaInfo.voice_duration(row["duration"]) : nil,
        forwardable, row["forward_token"], media_revision, deletion_permission(row))
    end
  end
end
