module Communicator
  module TelegramActions
    FORWARD_PERMISSIONS = {
      "messageText" => "can_send_basic_messages", "messageAnimatedEmoji" => "can_send_basic_messages",
      "messagePhoto" => "can_send_photos", "messageVideo" => "can_send_videos",
      "messageAudio" => "can_send_audios", "messageDocument" => "can_send_documents",
      "messageVideoNote" => "can_send_video_notes", "messageVoiceNote" => "can_send_voice_notes",
      "messageAnimation" => "can_send_other_messages", "messageSticker" => "can_send_other_messages"
    }.freeze

    def forward_messages(source_chat, items, destination_chat, token)
      @log.track(:forward, network: :telegram) do |step|
        unless items.is_a?(Array) && items.size.between?(1, 100) && items.all? { |item| item.is_a?(Message) }
          raise Failure.new(:format)
        end
        ids = items.map { |item| number(item.id) }
        raise Failure.new(:format) unless ids.each_cons(2).all? { |first, second| first < second }
        raise Failure.new(:unavailable) unless source_chat.account == destination_chat.account
        source = verify(source_chat, token)
        permissions = check_forward_sources(source, items, ids, token)
        destination = verify(destination_chat, token, writing: true)
        unless permissions.all? { |key| destination.dig("permissions", key) == true }
          raise Failure.new(:readonly)
        end
        accepted = submit_forwards(source, ids, destination, token)
        raise Failure.new(:rejected) if accepted.empty?
        step.result = :partial if accepted.size != ids.size
        accepted
      end
    end

    def edit_message(chat, message, text, token)
      MessageLimits.validate!("telegram", text, client: self)
      @log.track(:edit, network: :telegram) do
        row, target = action_target(chat, message, token)
        unless telegram_actions(target).editable && properties(row, target, token)["can_be_edited"] == true
          raise Failure.new(:readonly)
        end
        content = { "@type" => "inputMessageText", "text" => { "@type" => "formattedText", "text" => text, "entities" => [] },
          "link_preview_options" => { "@type" => "linkPreviewOptions", "is_disabled" => true }, "clear_draft" => false }
        invalidate(row)
        result = request("editMessageText", "message", token, "chat_id" => row["id"], "message_id" => target["id"],
          "input_message_content" => content)
        unless result["chat_id"] == row["id"] && result["id"] == target["id"] && result["is_outgoing"] == true
          raise Failure.new(:uncertain)
        end
      end
    end

    def delete_message_scopes(chat, message, token)
      @log.track(:delete_message_scopes, network: :telegram) do
        deletion_targets(chat, [message], token).last
      end
    end

    def delete_message(chat, message, scope, token)
      delete_messages(chat, [message], scope, token)
    end

    def delete_messages(chat, items, scope, token)
      raise Failure.new(:format) unless MessageDeletion::SCOPES.include?(scope)
      @log.track(:delete_message, network: :telegram) do
        row, ids, scopes = deletion_targets(chat, items, token)
        raise Failure.new(:denied) unless scopes.include?(scope)
        token.raise_if_cancelled!
        invalidate(row)
        submit_deletion(row["id"], ids, scope, token)
        ids.each { |id| @own_messages.delete([row["id"], id]) }
        true
      end
    end

    def available_reactions(chat, message, token)
      row, target = action_target(chat, message, token)
      return [] unless telegram_actions(target).reactable
      data = { "chat_id" => row["id"], "message_id" => target["id"] }
      reaction_choices(data, token).map { |type| Reactions.normalise(type["emoji"]) }.uniq
    end

    def message_reactions(chat, message, token)
      row = verify(chat, token)
      item = fetch_message(row, message.id, token)
      raise Failure.new(:unavailable) unless message.mine == item["is_outgoing"] && message.time.to_i == item["date"]
      reactions = item.dig("interaction_info", "reactions")
      return [] unless reactions && !reactions["are_tags"]
      senders = added_reactions(row, item, token) if reactions["can_get_added_reactions"]
      reaction_rows(reactions, senders, token)
    end

    def react(chat, message, emoji, token)
      @log.track(:react, network: :telegram) do
        row, target = action_target(chat, message, token)
        actions = telegram_actions(target)
        raise Failure.new(:readonly) unless actions.reactable
        data = { "chat_id" => row["id"], "message_id" => target["id"] }
        if emoji.empty?
          raise Failure.new(:unavailable) unless actions.reaction
          data["reaction_type"] = { "@type" => "reactionTypeEmoji", "emoji" => actions.reaction }
          method = "removeMessageReaction"
        else
          choice = reaction_choices(data, token).find do |type|
            type["emoji"].delete("\uFE0F") == emoji.delete("\uFE0F")
          end
          raise Failure.new(:unsupported) unless choice
          data["reaction_type"] = choice
          data["is_big"] = data["update_recent_reactions"] = false
          method = "addMessageReaction"
        end
        invalidate(row)
        request(method, "ok", token, data)
      end
    end

    private

    def deletion_targets(chat, items, token)
      # TDLib splits larger requests into separate server operations.
      unless items.is_a?(Array) && items.size.between?(1, 100) && items.all? { |item| item.is_a?(Message) }
        raise Failure.new(:format)
      end
      items = items.dup
      raise Failure.new(:unsupported) unless items.all?(&:forward_revision)
      ids = items.map { |item| number(item.id) }
      raise Failure.new(:format) unless ids.uniq.size == ids.size
      row = verify(chat, token)
      revision = @api.chat_revision(row["id"])
      targets = checked_deletion_targets(row, items, ids, token)
      scopes = common_deletion_scopes(row, targets, token)
      # The per-message properties queries can also deliver unrelated chat
      # updates. In a busy chat check rights again, then refresh just the
      # selection so an edit during the second pass also invalidates it.
      if revision != @api.chat_revision(row["id"])
        row = verify(chat, token)
        scopes &= common_deletion_scopes(row, targets, token)
        checked_deletion_targets(row, items, ids, token)
      end
      raise Failure.new(:unavailable) unless current_account == chat.account
      [row, ids, scopes.freeze]
    end

    def checked_deletion_targets(row, items, ids, token)
      targets = items.one? ? [fetch_message(row, items.first.id, token)] : fetch_message_rows(row, ids, token)
      targets.each_with_index do |target, index|
        MessageDeletion.check!(items[index], message(row, target, token))
      end
    end

    def common_deletion_scopes(row, targets, token)
      targets.reduce(MessageDeletion::SCOPES) do |scopes, target|
        scopes & deletion_scopes(row, target, token)
      end
    end

    def deletion_scopes(row, target, token)
      rights = properties(row, target, token)
      scopes = []
      # TDLib always revokes messages in supergroups, channels and secret chats.
      if %w[chatTypePrivate chatTypeBasicGroup].include?(row.dig("type", "@type")) &&
          rights["can_be_deleted_only_for_self"] == true
        scopes << :me
      end
      scopes << :everyone if rights["can_be_deleted_for_all_users"] == true
      scopes
    end

    def submit_deletion(chat_id, ids, scope, token)
      request("deleteMessages", "ok", token, "chat_id" => chat_id, "message_ids" => ids,
        "revoke" => scope == :everyone)
    rescue EltenAPI::Tasks::Cancelled
      raise Failure.new(:uncertain)
    rescue Failure => e
      raise unless [:format, :offline, :timeout].include?(e.reason)
      raise Failure.new(:uncertain)
    end

    def telegram_forward_revision(item)
      content = item.fetch("content")
      kind = content["@type"]
      return if item["sending_state"] || content["has_spoiler"]
      return unless FORWARD_PERMISSIONS.key?(kind) || (kind == "messagePoll" && poll_visibility(content) == :visible)
      return if telegram_spoiler?(kind == "messageText" ? content["text"] : content["caption"])
      identity = item.values_at("chat_id", "id", "sender_id", "edit_date", "forward_info", "reply_to")
      body = forward_content(content.except("is_listened", "is_viewed"))
      Digest::SHA256.hexdigest(JSON.generate([@account.id, identity, body])).freeze
    end

    def forward_content(value)
      case value
      when Hash
        return value.slice("@type", "id", "size") if value["@type"] == "file"
        value.transform_values { |part| forward_content(part) }
      when Array then value.map { |part| forward_content(part) }
      else value
      end
    end

    def fetch_message_rows(source, ids, token)
      rows = request("getMessages", "messages", token, "chat_id" => source["id"], "message_ids" => ids)["messages"]
      raise Failure.new(:format) unless rows.is_a?(Array) && rows.size == ids.size
      rows.each_with_index do |row, index|
        raise Failure.new(:unavailable) if row.nil?
        check_message(row, source["id"])
        raise Failure.new(:unavailable) unless row["id"] == ids[index] && visible?(row)
      end
      rows
    end

    def check_forward_sources(source, items, ids, token)
      fetch_message_rows(source, ids, token).each_with_index.map do |row, index|
        current = message(source, row, token)
        raise Failure.new(:unsupported) if current.forwardable == false || items[index].forwardable == false
        raise Failure.new(:unavailable) unless Forwarding.unchanged?(items[index], current)
        rights = properties(source, row, token)
        unless rights["can_be_forwarded"] == true && !rights["has_protected_content_by_current_user"] &&
            !rights["has_protected_content_by_other_user"]
          raise Failure.new(:denied)
        end
        FORWARD_PERMISSIONS.fetch(row.dig("content", "@type"))
      end.uniq
    end

    def submit_forwards(source, ids, destination, token)
      options = { "@type" => "messageSendOptions", "disable_notification" => destination["default_disable_notification"] == true }
      invalidate(destination)
      response = request("forwardMessages", "messages", token, "chat_id" => destination["id"],
        "from_chat_id" => source["id"], "message_ids" => ids, "options" => options,
        "send_copy" => false, "remove_caption" => false)
      rows = response["messages"]
      raise Failure.new(:uncertain) unless rows.is_a?(Array) && rows.size == ids.size
      seen = {}
      rows.each_with_index.filter_map do |row, index|
        next if row.nil?
        unless row.is_a?(Hash) && row["@type"] == "message" && row["chat_id"] == destination["id"] &&
            positive_id?(row["id"]) && !seen[row["id"]] && forwarded_from_me?(row)
          raise Failure.new(:uncertain)
        end
        seen[row["id"]] = true
        state = row["sending_state"]
        next if state.is_a?(Hash) && state["@type"] == "messageSendingStateFailed"
        unless state.nil? || (state.is_a?(Hash) && state["@type"] == "messageSendingStatePending")
          raise Failure.new(:uncertain)
        end
        ids[index].to_s
      end
    rescue Failure => e
      raise unless [:format, :offline, :timeout].include?(e.reason)
      @log.detail(:forward_result, :uncertain, network: :telegram, reason: e.reason,
        phase: :response, handled: true, retry: false, error: e)
      raise Failure.new(:uncertain)
    end

    def forwarded_from_me?(row)
      row["is_outgoing"] == true || (row["chat_id"].to_s == @account.id && row["is_outgoing"] == false &&
        row["forward_info"].is_a?(Hash) && row["forward_info"]["@type"] == "messageForwardInfo")
    end

    def reaction_choices(data, token)
      available = request("getMessageAvailableReactions", "availableReactions", token, data.merge("row_size" => 6))
      return [] if available["are_tags"] || available["unavailability_reason"]
      choices = %w[top_reactions recent_reactions popular_reactions].flat_map { |key| Array(available[key]) }
      choices.filter_map do |choice|
        next unless choice.is_a?(Hash) && !choice["needs_premium"]
        type = choice["type"]
        type if type.is_a?(Hash) && type["@type"] == "reactionTypeEmoji" && Reactions.emoji?(type["emoji"])
      end
    end

    def action_target(chat, original, token)
      row = verify(chat, token, writing: true)
      target = fetch_message(row, original.id, token)
      if target["is_outgoing"] != original.mine || target["date"] != original.time.to_i ||
          body(target["content"]).first != original.text || !telegram_actions(target).same_controls?(original.actions)
        raise Failure.new(:unavailable)
      end
      [row, target]
    end

    def telegram_actions(item)
      reactions = item.dig("interaction_info", "reactions") || {}
      unless reactions["are_tags"]
        mine = Array(reactions["reactions"]).find do |entry|
          entry.is_a?(Hash) && entry["is_chosen"] && entry.dig("type", "@type") == "reactionTypeEmoji"
        end
      end
      content = item["content"]
      ready = !item["sending_state"] && !item["via_bot_user_id"].to_i.positive?
      edit = ready && item["is_outgoing"] && content["@type"] == "messageText" &&
        Array(content.dig("text", "entities")).empty? && !item["forward_info"] && !item["reply_markup"]
      react = ready && !reactions["are_tags"] && (content["@type"] == "messageText" || MediaInfo::TELEGRAM_TYPES.key?(content["@type"]))
      MessageActionsState.new(edit, item["edit_date"].to_i.positive?, react, mine&.dig("type", "emoji"),
        reaction_rows(reactions))
    end

    def reaction_emoji(type)
      return unless type.is_a?(Hash)
      case type["@type"]
      when "reactionTypeEmoji" then Reactions.normalise(type["emoji"])
      when "reactionTypeCustomEmoji" then :custom
      when "reactionTypePaid" then :paid
      end
    end

    def reaction_sender(sender, token)
      case sender["@type"]
      when "messageSenderUser"
        id = sender["user_id"]
        username(token ? user_for(id, token) : @api.cached_user(id))
      when "messageSenderChat"
        @rows[sender["chat_id"]]&.chat&.title.to_s
      else ""
      end
    end

    def added_reactions(row, item, token)
      senders = {}
      seen = {}
      offset = ""
      loop do
        seen[offset] = true
        data = request("getMessageAddedReactions", "addedReactions", token,
          "chat_id" => row["id"], "message_id" => item["id"], "offset" => offset, "limit" => 100)
        Array(data["reactions"]).each do |entry|
          next unless entry.is_a?(Hash) && entry["sender_id"].is_a?(Hash)
          by_sender = senders[entry["type"]] ||= {}
          by_sender[entry["sender_id"]] = entry["is_outgoing"] == true
        end
        offset = data["next_offset"]
        break unless offset.is_a?(String) && !offset.empty? && !seen[offset]
      end
      senders
    rescue Failure => e
      raise unless [:unavailable, :denied, :unsupported, :rejected].include?(e.reason)
      td_fallback(:reaction_senders, e)
      nil
    end

    def reaction_rows(reactions, senders = nil, token = nil)
      return [] if reactions["are_tags"]
      result = []
      Array(reactions["reactions"]).each do |entry|
        next unless entry.is_a?(Hash)
        type = entry["type"]
        emoji = reaction_emoji(type)
        next unless emoji
        own = entry["is_chosen"] == true
        left = entry["total_count"].to_i
        if own
          result << Reaction.new(emoji, "", true, 1)
          left -= 1
        end
        known = senders&.fetch(type, nil) || {}
        people = (known.keys + Array(entry["recent_sender_ids"])).uniq
        people.each do |sender|
          break unless left.positive?
          next unless sender.is_a?(Hash)
          next if known[sender] || sender == entry["used_sender_id"] || sender["user_id"].to_s == @account.id
          name = reaction_sender(sender, token)
          next if name.empty?
          result << Reaction.new(emoji, name, false, 1)
          left -= 1
        end
        result << Reaction.new(emoji, "", false, left) if left.positive?
      end
      result.freeze
    end

    def reaction_events(updates, chats, scopes, token)
      return [] if updates.empty?
      settings = @api.reaction_settings || {}
      return [] if settings["sound_id"].to_s == "0"
      source = settings.dig("message_reaction_source", "@type")
      return [] if source == "reactionNotificationSourceNone" || settings["show_preview"] == false
      by_id = chats.to_h { |chat| [chat.id.to_i, chat] }
      updates.flat_map do |(chat_id, message_id), added|
        chat = by_id[chat_id]
        next [] unless chat && !chat.muted
        row = verify(chat, token)
        next [] if channel?(row) || muted?(row, scopes, token)
        added = added.reject do |sender, _type|
          sender["user_id"].to_s == @account.id || sender == row["message_sender_id"] ||
            (source == "reactionNotificationSourceContacts" && !@api.cached_user(sender["user_id"])&.dig("is_contact"))
        end
        next [] if added.empty?
        target = fetch_message(row, message_id.to_s, token)
        next [] if target.dig("interaction_info", "reactions", "are_tags")
        text = notice_for(row, target, scopes, token).first
        added.filter_map do |sender, type|
          emoji = reaction_emoji(type)
          next unless emoji
          ReactionEvent.new(chat.key, message_id.to_s, reaction_sender(sender, token), emoji, text, target["is_outgoing"])
        end
      rescue Failure => e
        raise unless [:unavailable, :denied, :unsupported, :rejected].include?(e.reason)
        td_fallback(:reaction_event, e)
        []
      end
    end
  end
end
