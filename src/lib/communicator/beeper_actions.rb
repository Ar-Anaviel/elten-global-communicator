module Communicator
  module BeeperActions
    def clear_contacts
      @contact_selection = nil
    end

    def contact_accounts(networks, token)
      clear_contacts
      accounts_for(BEEPER_NETWORKS & networks, token).map do |account|
        account.with(network: account.network.dup.freeze, id: account.id.dup.freeze, name: account.name.freeze)
      end
    end

    def search_contacts(query, token, account:)
      clear_contacts
      raise Failure.new(:format) unless query.is_a?(String) && query.size <= 120 && !query.match?(/[[:cntrl:]]/)
      verify_contact_account(account, token)
      query = query.strip
      path = "accounts/#{URI.encode_uri_component(account.id)}/contacts"
      path += query.empty? ? "/list?limit=30" : "?" + URI.encode_www_form("query" => query)
      page = @api.request(path, token)
      rows = items(page)
      raise Failure.new(:unavailable) unless page.fetch("accountID", account.id) == account.id
      contacts = rows.group_by { |row| row["id"] }.filter_map do |id, copies|
        person = copies.first
        next unless copies.all? { |row| row == person } && contact_allowed?(person, account)
        names = person.values_at("fullName", "username", "phoneNumber", "email").grep(String)
          .map { |value| Communicator.label(value) }.reject { |name| name.empty? || name == id }.uniq
        next if names.empty?
        Recipient.new(account.network, id.dup.freeze, names.first.freeze, names[1].to_s.freeze)
      end
      # Identical spoken choices cannot be distinguished reliably.
      choices = contacts.group_by { |entry| [entry.title.downcase, entry.detail.downcase] }
      results = choices.values.filter_map { |entries| entries.first if entries.one? }.first(30).freeze
      token.raise_if_cancelled!
      @contact_selection = [account, results]
      results
    end

    def contact_chat_id(recipient, token, account:)
      check_contact_selection(account, recipient)
      verify_contact_account(account, token)
      # /chats/start can create a room. Selection must only read existing rooms.
      query = URI.encode_www_form("accountIDs" => account.id, "limit" => Inbox::MAX_LIMIT)
      page = @api.request("chats?#{query}", token)
      incomplete = page.is_a?(Hash) && page["hasMore"] == true
      matches = items(page).select do |row|
        next unless row["accountID"] == account.id && row["type"] == "single"
        people = row["participants"]
        unless people.is_a?(Hash) && people["items"].is_a?(Array)
          incomplete = true
          next
        end
        members = items(people)
        incomplete = true if people["hasMore"] != false || people["total"] != members.size
        members.any? { |member| member["id"] == recipient.id && member["isSelf"] != true }
      end
      if matches.empty?
        raise Failure.new(:partial_contacts) if incomplete
        return
      end
      raise Failure.new(:history_unavailable) unless matches.one?
      row = matches.first
      chat = decode_chat(account, row)
      raise Failure.new(:history_unavailable) unless chat && !chat.title.empty?
      verify_contact_chat(row, account, recipient)
      current = verify(chat, token) { |fresh| verify_contact_chat(fresh, account, recipient) }
      raise Failure.new(:unavailable) unless chat.same_thread?(current)
      chat.id
    end

    def start_chat(recipient, text, token, account:)
      check_contact_selection(account, recipient)
      MessageLimits.validate!(account.network, text)
      clear_contacts
      verify_contact_account(account, token)
      # Resolve the chat without sending text or inviting anyone. Never retry with messageText.
      body = { "accountID" => account.id, "user" => { "id" => recipient.id }, "allowInvite" => false }
      row = @api.request("chats/start", token, body)
      chat = decode_chat(account, row)
      raise Failure.new(:unavailable) unless chat && !chat.title.empty?
      verify_contact_chat(row, account, recipient, text)
      current = verify(chat, token) { |fresh| verify_contact_chat(fresh, account, recipient, text) }
      raise Failure.new(:unavailable) unless chat.title == current.title
      raise Failure.new(:hidden_chat) if block_given? && yield(current.key)
      token.raise_if_cancelled!
      submit(current, { "text" => text }, token)
      current.id
    end

    def edit_message(chat, message, text, token)
      caps, path = action_target(chat, message, token)
      raise Failure.new(:readonly) unless message.actions.editable
      MessageLimits.validate!(chat.account.network, text, capabilities: caps)
      raise Failure.new(:format) if text == message.text
      submit_action(path, token, :edit, { "text" => text }) do |result|
        (result["id"] || result["messageID"]) == message.id &&
          result.fetch("success", true) == true && result.fetch("chatID", chat.id) == chat.id &&
          result.fetch("accountID", chat.account.id) == chat.account.id
      end
    end

    def delete_message_scopes(chat, item, token)
      raise Failure.new(:unsupported) unless item.deletion
      _, current = verified_message(chat, item.id, token)
      MessageDeletion.check!(item, current)
      item.deletion.scopes & current.deletion.scopes
    end

    def delete_message(chat, item, scope, token)
      MessageDeletion.permitted!(item, scope)
      raise Failure.new(:denied) unless delete_message_scopes(chat, item, token).include?(scope)
      path = "#{chat_path(chat)}/messages/#{URI.encode_uri_component(item.id)}"
      token.raise_if_cancelled!
      begin
        # The Desktop API returns no payload. Never omit the scope, even for a local deletion.
        result = @api.request("#{path}?forEveryone=#{scope == :everyone}", token, action: :delete_message)
        raise Failure.new(:uncertain) unless result == true
      rescue Failure => e
        raise if [:denied, :credentials, :expired, :busy, :unavailable].include?(e.reason)
        raise Failure.new(:uncertain)
      end
      true
    end

    def available_reactions(chat, message, token)
      caps, = action_target(chat, message, token)
      allowed_emoji(caps, chat.account.network)
    end

    def react(chat, message, emoji, token)
      caps, path = action_target(chat, message, token)
      raise Failure.new(:readonly) unless message.actions.reactable
      path += "/reactions"
      if emoji == ""
        key = message.actions.reaction
        raise Failure.new(:unavailable) unless key
        path += "/" + URI.encode_uri_component(key)
      else
        raise Failure.new(:unsupported) unless Reactions.emoji?(emoji)
        key = allowed_emoji(caps, chat.account.network).find { |item| item.delete("\uFE0F") == emoji.delete("\uFE0F") }
        raise Failure.new(:unsupported) unless key && Reactions.normalise(key) != Reactions.normalise(message.actions.reaction)
        body = { "reactionKey" => key }
      end
      submit_action(path, token, :react, body) do |result|
        result["success"] == true && result["chatID"] == chat.id &&
          result["messageID"] == message.id && result["reactionKey"] == key
      end
    end

    private

    def check_contact_selection(account, recipient)
      selected, results = @contact_selection
      unless selected == account && results&.any? { |entry| entry.equal?(recipient) }
        clear_contacts
        raise Failure.new(:unavailable)
      end
    end

    def verify_contact_account(account, token)
      unless account.is_a?(Account) && accounts_for([account.network], token).include?(account)
        raise Failure.new(:unavailable)
      end
    end

    def contact_allowed?(person, account)
      valid_id?(person["id"]) && person.fetch("accountID", account.id) == account.id &&
        %w[isSelf cannotMessage isPending isNetworkBot].all? { |key| person.fetch(key, false) == false } &&
        !restricted?(person)
    end

    def verify_contact_chat(row, account, recipient, text = nil)
      raise Failure.new(:readonly) unless row.fetch("isReadOnly", false) == false && !restricted?(row)
      participants = row["participants"]
      members = items(participants)
      unless row["type"] == "single" && participants["hasMore"] == false &&
          participants["total"] == members.size && participants["items"].size == members.size &&
          members.size.between?(1, 2) && members.all? { |person| valid_id?(person["id"]) } &&
          members.map { |person| person["id"] }.uniq.size == members.size
        raise Failure.new(:unavailable)
      end
      peers = members.reject { |person| person["isSelf"] == true }
      unless peers.one? && peers.first["id"] == recipient.id && contact_allowed?(peers.first, account)
        raise Failure.new(:unavailable)
      end
      return unless text
      MessageLimits.validate!(account.network, text, capabilities: row.fetch("capabilities", {}))
    end

    def submit_action(path, token, action, body)
      result = @api.request(path, token, body, action: action)
      raise Failure.new(:uncertain) unless result.is_a?(Hash) && yield(result)
    rescue Failure => e
      raise if [:credentials, :expired, :busy].include?(e.reason)
      raise Failure.new(:uncertain)
    end

    def action_target(chat, message, token)
      details = nil
      current = verify(chat, token) { |row| details = row }
      raise Failure.new(:readonly) if current.readonly || chat.readonly
      raise Failure.new(:unavailable) if chat.title.empty? || chat.title != current.title
      row, fresh = fetch_message(chat, message.id, token, details)
      unless row["text"] == message.text && fresh.actions.same_controls?(message.actions) &&
          fresh.with(status: message.status, unread: message.unread, actions: message.actions) == message
        raise Failure.new(:unavailable)
      end
      [details["capabilities"], "#{chat_path(chat)}/messages/#{URI.encode_uri_component(message.id)}"]
    end

    def restricted?(item)
      item.any? do |name, value|
        name.to_s.match?(/protect|paid|payment|price|cost|stars|expir|ephemeral|disappear|viewOnce|ttl|sensitive/i) &&
          value && value != 0
      end
    end

    def beeper_reactions(chat, row)
      entries = row["reactions"]
      return {} unless chat && entries.is_a?(Array) && !entries.empty?
      names, own = participant_names(chat)
      entries.each_with_object({}) do |entry, result|
        next unless entry.is_a?(Hash) && entry["emoji"] == true
        id = entry["participantID"]
        emoji = Reactions.normalise(entry["reactionKey"])
        next unless valid_id?(id) && emoji
        result[[id, emoji]] = Reaction.new(emoji, names[id], own.include?(id), 1)
      end
    end

    def track_preview_reactions(chat, row, seen, events)
      preview = row["preview"]
      return unless preview["reactions"].is_a?(Array) && valid_id?(preview["senderID"])
      return if restricted?(row) || restricted?(preview)
      entries = beeper_reactions(row, preview)
      key = [chat.key, preview["id"]]
      seen[key] = entries.keys
      previous = @preview_reactions[key]
      return unless previous
      (entries.keys - previous).each do |pair|
        entry = entries.fetch(pair)
        next if entry.mine || pair.first == preview["senderID"]
        events << ReactionEvent.new(chat.key, preview["id"], entry.name, entry.emoji, chat.preview_text, true)
      end
    end

    def beeper_deletion(chat, row, time)
      caps = chat && chat["capabilities"]
      return unless caps.is_a?(Hash) && !row["isHidden"] && !row["isDeleted"]
      return if %w[NOTICE REACTION STATE].include?(row["type"])
      return unless [true, false].include?(row["isSender"]) && valid_id?(row["senderID"])
      status = row["sendStatus"]
      return if status && !(status.is_a?(Hash) && status["status"] == "SUCCESS")
      return if row["pendingMessageID"] == row["id"] || row["isPending"] || row["id"].start_with?("pending:")
      files = row["attachments"] || []
      return unless files.is_a?(Array) && files.all? { |file| file.is_a?(Hash) && valid_id?(file["id"]) }
      scopes = []
      scopes << :me if caps["deleteForMe"] == true
      age = caps["deleteMaxAge"]
      if row["isSender"] && chat["isReadOnly"] == false && caps["delete"] == 2 &&
          (age.nil? || (age.is_a?(Numeric) && (0...age).cover?(Time.now - time)))
        people = chat["participants"]
        members = people["items"] if people.is_a?(Hash)
        owners = members.select { |p| p.is_a?(Hash) && p["isSelf"] == true } if members.is_a?(Array)
        scopes << :everyone if owners&.one? && owners.first["id"] == row["senderID"]
      end
      identity = row.values_at("accountID", "chatID", "id", "senderID", "type", "editedTimestamp")
      identity << files.map { |file| file.values_at("id", "type", "fileName", "fileSize") }
      revision = Digest::SHA256.hexdigest(JSON.generate(identity)).freeze
      MessageDeletion::Permission.new(revision, scopes.freeze)
    end

    def beeper_actions(chat, row, time, text, network)
      edited = !!timestamp(row["editedTimestamp"])
      reactions = beeper_reactions(chat, row).values
      disabled = MessageActionsState.new(false, edited, false, nil, reactions)
      return disabled unless chat && chat["isReadOnly"] == false && !restricted?(chat) && !restricted?(row)
      caps = chat["capabilities"]
      return disabled unless caps.is_a?(Hash) && row["type"] == "TEXT" && row["text"] == text && !text.strip.empty?
      return disabled unless row["isHidden"] == false && row["isDeleted"] == false && Array(row["attachments"]).empty?
      status = row["sendStatus"]
      return disabled if status && !(status.is_a?(Hash) && status["status"] == "SUCCESS")
      people = chat["participants"]
      return disabled unless people.is_a?(Hash) && people["items"].is_a?(Array)
      owners = people["items"].select { |p| p.is_a?(Hash) && p["isSelf"] == true }
      return disabled unless owners.one? && valid_id?(owners.first["id"]) && valid_id?(row["senderID"])
      owner = owners.first["id"]
      mine = owner == row["senderID"]
      return disabled unless row["isSender"] == mine
      age = caps["editMaxAge"]
      count = caps["editMaxCount"]
      edit = mine && caps["edit"] == 2 && Array(row["mentions"]).empty? &&
        (age.nil? || (age.is_a?(Integer) && (0...age).cover?(Time.now - time))) &&
        (count.nil? || (count.is_a?(Integer) && count.positive? && !row["editedTimestamp"]))
      react, key = reaction_state(caps, row["reactions"], owner, network)
      MessageActionsState.new(edit, edited, react, key, reactions)
    end

    def allowed_emoji(caps, network)
      allowed = caps.fetch("allowedReactions") { return Reactions::DEFAULTS.fetch(network) }
      allowed.is_a?(Array) ? allowed.select { |value| Reactions.emoji?(value) }.uniq : []
    end

    def reaction_state(caps, entries, owner, network)
      return false unless caps["reaction"] == 2 && entries.is_a?(Array) && allowed_emoji(caps, network).any?
      return false unless entries.all? { |r| r.is_a?(Hash) && valid_id?(r["participantID"]) }
      mine = entries.select { |r| r["participantID"] == owner }
      limit = caps["reactionCount"]
      return false unless limit.nil? || (limit.is_a?(Integer) && limit > entries.size - mine.size)
      return true if mine.empty?
      item = mine.first
      return false unless mine.one? && item["id"] == owner && item["emoji"] == true && Reactions.emoji?(item["reactionKey"])
      [true, item["reactionKey"]]
    end
  end
end
