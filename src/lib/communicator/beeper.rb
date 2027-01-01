require "net/http"
require "json"
require "time"
require "uri"

module Communicator
  class LocalTransport
    def initialize(diagnostics)
      @diagnostics = diagnostics
    end

    private

    def exchange(path, token, step, body: nil, form: false, secret: nil, patch: false, action: nil)
      token.raise_if_cancelled!
      http = local_http
      http.open_timeout = 2
      http.read_timeout = 4
      http.write_timeout = 4
      http.max_retries = 0
      method = body ? Net::HTTP::Post : Net::HTTP::Get
      method = Net::HTTP::Patch if patch
      method = Net::HTTP::Put if action == :edit
      method = Net::HTTP::Delete if action == :delete_message || (action == :react && !body)
      request = method.new(path)
      if secret
        bearer = "Bearer " + secret
        request["Authorization"] = bearer
      end
      request["Accept"] = "application/json"
      request["Accept-Encoding"] = "identity"
      if form
        request.set_form_data(body)
      elsif body
        request["Content-Type"] = "application/json"
        request.body = JSON.generate(body)
      end
      bytes = +"".b
      limit = secret ? 12 * 1024 * 1024 : 64 * 1024
      token.raise_if_cancelled!
      http.request(request) do |response|
        step.http = response.code.to_i
        case step.http
        when 200..299
          response.read_body do |chunk|
            token.raise_if_cancelled!
            raise Failure.new(:format) if bytes.bytesize + chunk.bytesize > limit
            bytes << chunk
          ensure
            Secrets.erase(chunk)
          end
        when 403 then raise Failure.new(action == :delete_message ? :denied : :credentials)
        when 401 then raise Failure.new(:credentials)
        when 404 then raise Failure.new(secret ? :unavailable : :service)
        when 429 then raise Failure.new(:busy)
        else raise Failure.new(:service)
        end
      end
      bytes.force_encoding("UTF-8")
      raise Failure.new(:format) unless bytes.valid_encoding?
      return true if action == :delete_message && [200, 204].include?(step.http) && bytes.empty?
      JSON.parse(bytes)
    rescue JSON::JSONError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError => e
      # Parser exceptions can contain fragments of a private response.
      @diagnostics.detail(:beeper_exchange, :format, network: "beeper", phase: :response, error: e)
      raise Failure.new(:format), cause: nil
    rescue Timeout::Error => e
      @diagnostics.detail(:beeper_exchange, :timeout, network: "beeper", phase: step.http ? :response : :execute, error: e)
      raise Failure.new(:timeout), cause: nil
    rescue IOError, SystemCallError, Net::ProtocolError => e
      @diagnostics.detail(:beeper_exchange, :offline, network: "beeper", phase: step.http ? :response : :execute, error: e)
      raise Failure.new(:offline), cause: nil
    ensure
      if bearer
        Array(request.delete("Authorization")).each { |value| Secrets.erase(value) }
        Secrets.erase(bearer)
      end
      # The transport owns its encoded JSON and form buffers. Parsed values
      # and the caller's draft are separate objects.
      Secrets.erase(request&.body) if body
      Secrets.erase(bytes)
    end

    def local_http
      Net::HTTP.new("127.0.0.1", 23373, nil)
    end
  end

  class LocalAPI < LocalTransport
    def initialize(secret, diagnostics = Diagnostics.new, expires_in: nil)
      super(diagnostics)
      unless secret.is_a?(String) && secret.match?(/\A[!-~]{1,4096}\z/)
        @diagnostics.detail(:auth_validation, :credentials, network: "beeper", auth_field: :token,
          auth_issue: secret.is_a?(String) && secret.empty? ? :empty : :invalid_format, phase: :before)
        raise Failure.new(:credentials)
      end
      unless expires_in.nil?
        unless expires_in.is_a?(Integer) && expires_in.positive?
          @diagnostics.detail(:auth_validation, :expired, network: "beeper", auth_field: :token, auth_issue: :expired)
          raise Failure.new(:expired)
        end
        @expires_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + expires_in
      end
      @secret = secret.dup
    end

    def close
      Secrets.erase(@secret)
    end

    def inspect
      "#<#{self.class}>"
    end

    def request(path, token, body = nil, patch: false, action: nil)
      @diagnostics.track(action || (patch ? :mute : stage(path, body)), network: :beeper) do |step|
        token.raise_if_cancelled!
        raise Failure.new(:credentials) if @secret.empty?
        raise Failure.new(:expired) if @expires_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @expires_at
        exchange("/v1/" + path, token, step, body: body, secret: @secret, patch: patch, action: action)
      end
    end

    private

    def stage(path, body)
      return :accounts if path == "accounts"
      return :contacts if path.start_with?("accounts/")
      return :first_message if path == "chats/start"
      return :chats if path.start_with?("chats?")
      return :receipt if path.end_with?("/read", "/unread") && body
      return :message_info if path.match?(%r{\Achats/[^/]+/messages/})
      return :chat unless path.match?(%r{\Achats/[^/]+/messages(?:\?|\z)})
      body ? :reply : :history
    end
  end

  class Beeper
    include BeeperActions
    attr_reader :more, :snapshot_accounts

    LocalRead = Data.define(:chat, :preview_id, :ids, :inferred)

    TYPES = {
      "whatsapp" => "whatsapp",
      "telegram" => "telegram",
      "facebook" => "messenger", "messenger" => "messenger",
      "facebook-messenger" => "messenger", "facebookgo" => "messenger"
    }.freeze

    def initialize(api)
      @api = api
      @snapshot_accounts = []
      @expected_accounts = {}
      @local_reads = {}
      @preview_reactions = {}
    end

    def close
      clear_contacts
      @expected_accounts.clear
      @snapshot_accounts = []
      @local_reads.clear
      @preview_reactions.clear
      @api.close
    end

    def retain_networks(networks)
      @expected_accounts.delete_if { |(network, _), _| !networks.include?(network) }
      @snapshot_accounts = @snapshot_accounts.select { |account| networks.include?(account.network) }
    end

    def snapshot(networks, limit, token, only_account: nil)
      incomplete = {}
      accounts = accounts_for(networks, token) { |id| incomplete[id] = true }
      accounts = accounts.select { |account| account == only_account } if only_account
      errors = (networks - accounts.map(&:network)).map { |network| [network, :unavailable] }
      chats = []
      events = []
      seen = {}
      more = false
      accounts.each do |account|
        token.raise_if_cancelled!
        query = URI.encode_www_form("accountIDs" => account.id, "limit" => limit)
        page = @api.request("chats?#{query}", token)
        rows = items(page).filter_map do |row|
          chat = decode_chat(account, row)
          if chat && !only_account && chat.last_mine
            track_preview_reactions(chat, row, seen, events)
          end
          local_count(chat, row) if chat
        end
        chats.concat(rows)
        more ||= page["hasMore"] == true
      rescue Failure => e
        raise if [:credentials, :expired, :offline].include?(e.reason)
        errors << [account.network, e.reason]
      end
      missing = []
      unless only_account
        token.raise_if_cancelled!
        missing = compare_accounts(networks, accounts, incomplete, errors)
        @snapshot_accounts = @snapshot_accounts.reject { |a| networks.include?(a.network) } + accounts
        @more = more
        active = chats.map(&:key)
        @local_reads.keep_if { |key, _| active.include?(key) }
        @preview_reactions = seen
      end
      Snapshot.new(chats, errors.uniq, more, events, missing)
    end

    def history(chat, cursor, token)
      details = nil
      current = verify(chat, token) { |row| details = row }
      raise Failure.new(:unavailable) unless current.title == chat.title
      path = "#{chat_path(chat)}/messages"
      path += "?" + URI.encode_www_form("cursor" => cursor, "direction" => "before") if cursor
      page = @api.request(path, token)
      rows = message_rows(chat, page)
      messages = rows.filter_map do |row|
        if row["isDeleted"] == true
          time = timestamp(row["timestamp"])
          next Message.removed(row["id"], Communicator.label(row["senderName"]), time, row["isSender"] == true) if time
          next
        end
        message = decode_message(chat, row, details)
        message&.mine ? message.with(status: delivery_state(message, row, details)) : message
      end.uniq(&:id)
      messages = Communicator.chronological(messages)
      pending = local_ids(current, details, messages: cursor ? nil : messages)
      through = remote_read_boundary(current, details, messages)
      if !cursor && pending.empty? && (prefix = outgoing_prefix(current, details, rows, messages))
        pending = remember_read(current, details, prefix, inferred: true)
      end
      if current.read_boundary && pending.include?(current.read_boundary)
        read_before = timestamp(details["preview"]["timestamp"])
      end
      messages.map! do |message|
        next message unless message.unread
        read = through == :all || pending.include?(message.id) || (read_before && message.time < read_before)
        read ? message.with(unread: false) : message
      end
      older = page["oldestCursor"]
      older = nil unless page["hasMore"] == true && valid_id?(older) && older != cursor
      Page.new(messages, older, through)
    end

    def message_info(chat, id, token)
      row, message, details = verified_message(chat, id, token)
      return MessageInfo.new(message, :received, [], []) unless message.mine
      receipts(message, row, details)
    end

    def copyable_message(chat, id, token, forwarding:)
      raise Failure.new(:denied) if forwarding
      row, message, details = verified_message(chat, id, token)
      if restricted?(details) || restricted?(row) || Array(row["attachments"]).any? { |file| file.is_a?(Hash) && restricted?(file) }
        raise Failure.new(:denied)
      end
      message
    end

    def set_muted(chat, value, token)
      current = verify(chat, token)
      raise Failure.new(:unavailable) unless current.title == chat.title && current.muted == chat.muted
      result = @api.request(chat_path(chat), token, { "isMuted" => value }, patch: true)
      updated = decode_chat(chat.account, result)
      raise Failure.new(:format) unless updated && updated.key == chat.key && result["isMuted"] == value
      updated
    end

    def send_text(chat, text, token, reply_to: nil)
      current = verify(chat, token) do |row|
        MessageLimits.validate!(chat.account.network, text, capabilities: row.fetch("capabilities", {}))
      end
      raise Failure.new(:readonly) if current.readonly
      raise Failure.new(:unavailable) if current.title.empty? || current.title != chat.title
      payload = { "text" => text }
      if reply_to
        fetch_message(chat, reply_to, token)
        payload["replyToMessageID"] = reply_to
      end
      submit(chat, payload, token)
    end

    def read(chat, id, token)
      details = nil
      current = verify(chat, token) { |row| details = row }
      raise Failure.new(:unavailable) unless current.title == chat.title
      raise Failure.new(:format) unless valid_id?(id)
      raise Failure.new(:unavailable) unless current.time == chat.time && current.read_boundary == chat.read_boundary
      if current.read_boundary
        raise Failure.new(:unavailable) unless id == current.read_boundary
      else
        _, last = fetch_message(chat, id, token)
        raise Failure.new(:unavailable) if last.time > current.time
      end
      remaining = confirm_read(current, id, token)
      @local_reads.delete(chat.key)
      return {} if remaining.nil?
      remember_read(current, details, [id]) if remaining.zero? && current.read_boundary == id && !current.reminder
      { "unread" => remaining }
    end

    def read_message(chat, message, token, through: [message.id])
      details = nil
      current = verify(chat, token) { |row| details = row }
      raise Failure.new(:unavailable) unless current.title == chat.title
      previous = local_ids(current, details)
      return 0 if current.unread.zero?
      return current.unread if details["isMarkedUnread"] == true && details["unreadCount"] == 0
      row, confirmed = fetch_message(chat, message.id, token)
      raise Failure.new(:unavailable) unless row["isSender"] == false
      return local_count(current, details).unread if row["isUnread"] == false
      unless confirmed.unread && confirmed.text == message.text && confirmed.sender == message.sender &&
          confirmed.time == message.time && confirmed.attachment == message.attachment && confirmed.reply_to == message.reply_to
        raise Failure.new(:unavailable)
      end
      return local_count(current, details).unread if previous.include?(message.id)
      remaining = confirm_read(current, message.id, token)
      # The list can lag behind a successful receipt. Keep the confirmed
      # prefix for the same preview, including an outgoing last message.
      if remaining&.positive? || details["isMarkedUnread"] == true
        @local_reads.delete(chat.key)
        return remaining || current.unread
      end
      remember_read(current, details, previous | through)
      remaining || local_count(current, details).unread
    end

    def unread(chat, token)
      current = verify(chat, token)
      raise Failure.new(:unavailable) unless current.title == chat.title
      result = @api.request("#{chat_path(chat)}/unread", token, {})
      updated = decode_chat(chat.account, result)
      raise Failure.new(:format) unless updated && updated.key == chat.key && updated.unread.positive?
      @local_reads.delete(chat.key)
      updated
    end

    private

    def confirm_read(chat, id, token)
      result = @api.request("#{chat_path(chat)}/read", token, { "messageID" => id })
      unless result.is_a?(Hash) && result.fetch("success", true) == true &&
          result.fetch("accountID", chat.account.id) == chat.account.id &&
          result.fetch("id", chat.id) == chat.id && result.fetch("chatID", chat.id) == chat.id
        raise Failure.new(:uncertain)
      end
      return nil unless result.key?("unreadCount")
      updated = decode_chat(chat.account, result)
      unless updated && updated.key == chat.key && result["unreadCount"].is_a?(Integer) && result["unreadCount"] >= 0
        raise Failure.new(:uncertain)
      end
      return 1 if updated.unread.zero? && updated.preview && updated.preview != id && result["preview"]["isUnread"] == true
      updated.unread
    end

    def remote_read_boundary(chat, details, messages)
      return unless details["unreadCount"].is_a?(Integer) && details["unreadCount"].zero?
      preview = details["preview"]
      return if preview.is_a?(Hash) && preview["isUnread"] == true
      # Chat details and history come from separate requests. An arrival
      # between them takes precedence over the earlier zero count.
      stamp = timestamp(preview["timestamp"]) if chat.last_mine || chat.preview
      return if messages.any? { |message| message.unread && (!stamp || message.time >= stamp) }
      :all
    end

    def sent_preview?(row)
      row.is_a?(Hash) && row["isSender"] == true && row["isUnread"] != true &&
        row["sendStatus"].is_a?(Hash) && row["sendStatus"]["status"] == "SUCCESS"
    end

    def outgoing_prefix(chat, details, rows, messages)
      return unless chat.last_mine && chat.unread.positive? && details["isMarkedUnread"] != true
      preview = details["preview"]
      last = messages.last
      return unless sent_preview?(preview) && last&.mine && last.id == preview["id"] &&
        last.time == chat.time && last.time == timestamp(preview["timestamp"])
      row = rows.find { |item| visible_message?(item, chat.account.id, chat.id) && item["id"] == last.id }
      return unless sent_preview?(row)
      unread = messages.select(&:unread)
      return unless unread.size == details["unreadCount"] && unread.all? { |message| message.time < last.time }
      unread.map(&:id)
    end

    def read_preview_id(chat, details)
      chat.last_mine ? details.dig("preview", "id") : chat.preview
    end

    def remember_read(chat, details, ids, inferred: false)
      @local_reads[chat.key] = LocalRead.new(chat, read_preview_id(chat, details), ids, inferred)
      ids
    end

    def local_ids(chat, details, messages: nil)
      read = @local_reads[chat.key]
      return [] unless read
      previous = read.chat
      if chat.unread.zero? || details["isMarkedUnread"] == true || !previous.same_thread?(chat)
        @local_reads.delete(chat.key)
        return []
      end
      same = previous.time == chat.time && previous.last_mine == chat.last_mine &&
        read.preview_id == read_preview_id(chat, details) && previous.unread == chat.unread
      if read.inferred && (!same || messages || !sent_preview?(details["preview"]))
        @local_reads.delete(chat.key)
        return []
      end
      return read.ids if same
      # Only a fresh history page can confirm which IDs still contribute
      # after a change on another device. Do not fetch it for a receipt.
      return [] unless messages
      unread = messages.select(&:unread).map(&:id)
      return [] if unread.size > chat.unread
      remember_read(chat, details, read.ids & unread)
    end

    def local_count(chat, details)
      ids = local_ids(chat, details)
      return chat if ids.empty?
      return chat.with(unread: 0) if chat.read_boundary && ids.include?(chat.read_boundary)
      # Another device may already have read part of this prefix. Subtracting
      # it twice must never hide a newer incoming preview.
      remaining = chat.preview ? 1 : 0
      chat.with(unread: [chat.unread - ids.size, remaining].max)
    end

    def message_rows(chat, page)
      # A page may include both an old copy and a deletion. A hidden copy
      # suppresses even the marker. Never use another account's flags.
      rows = items(page).select do |row|
        row["accountID"] == chat.account.id && row["chatID"] == chat.id && valid_id?(row["id"])
      end
      rows.group_by { |row| row["id"] }.values.filter_map do |copies|
        next if copies.any? { |row| row["isHidden"] }
        copies.find { |row| row["isDeleted"] } || copies.first
      end
    end

    def visible_message?(row, account_id, chat_id)
      row.is_a?(Hash) && row["accountID"] == account_id && row["chatID"] == chat_id &&
        valid_id?(row["id"]) && !row["isDeleted"] && !row["isHidden"]
    end

    def decode_message(chat, row, details = nil)
      return unless visible_message?(row, chat.account.id, chat.id)
      time = timestamp(row["timestamp"])
      return unless time
      text = Communicator.message_text(row["text"])
      link = row["linkedMessageID"]
      link = nil unless valid_id?(link) && link != row["id"]
      Message.new(row["id"], Communicator.label(row["senderName"]), text, time,
        row["isSender"] == true, MediaInfo.beeper(row["attachments"]), link,
        row["isUnread"] == true && row["isSender"] == false, nil,
        beeper_actions(details, row, time, text, chat.account.network), nil, nil, nil, nil,
        beeper_deletion(details, row, time))
    end

    def verified_message(chat, id, token)
      details = nil
      current = verify(chat, token) { |row| details = row }
      raise Failure.new(:unavailable) unless current.title == chat.title
      row, message = fetch_message(chat, id, token, details)
      [row, message, details]
    end

    def fetch_message(chat, id, token, details = nil)
      raise Failure.new(:format) unless valid_id?(id)
      row = @api.request("#{chat_path(chat)}/messages/#{URI.encode_uri_component(id)}", token)
      message = decode_message(chat, row, details)
      raise Failure.new(:unavailable) unless message && message.id == id
      [row, message]
    end

    def delivery_state(message, row, details)
      info = receipts(message, row, details)
      return "READ" unless info.readers.empty?
      return "DELIVERED" unless info.delivered.empty?
      info.status
    end

    def participant_names(details)
      participants = details["participants"]
      users = participants.is_a?(Hash) ? participants["items"] : nil
      names = {}
      own = []
      if users.is_a?(Array)
        users.each do |user|
          next unless user.is_a?(Hash) && valid_id?(user["id"])
          id = user["id"]
          own << id if user["isSelf"] == true
          name = Communicator.label(user["fullName"])
          name = Communicator.label(user["username"]) if name.empty?
          names[id] = name unless name.empty?
        end
      end
      [names, own]
    end

    def receipts(message, row, details)
      status = row["sendStatus"].is_a?(Hash) ? row["sendStatus"] : {}
      names, own = participant_names(details)
      delivered = status["deliveredToUsers"]
      delivered = [] unless delivered.is_a?(Array)
      recipients = (delivered.uniq - own).filter_map { |id| Receipt.new(names[id], nil) if valid_id?(id) }
      seen = row["seen"]
      entries = seen.is_a?(Hash) ? seen : { nil => seen }
      readers = entries.filter_map do |id, value|
        next if seen.is_a?(Hash) && (!valid_id?(id) || own.include?(id))
        time = timestamp(value)
        next unless value == true || time
        Receipt.new(names[id], time)
      end
      MessageInfo.new(message, status["status"], recipients, readers)
    end

    def submit(chat, payload, token)
      response = @api.request("#{chat_path(chat)}/messages", token, payload)
      unless response.is_a?(Hash) && response["chatID"] == chat.id && valid_id?(response["pendingMessageID"]) &&
          response.fetch("accountID", chat.account.id) == chat.account.id && response.fetch("success", true) == true
        raise Failure.new(:uncertain)
      end
      response["pendingMessageID"]
    rescue Failure => e
      raise if [:credentials, :expired, :busy].include?(e.reason)
      raise Failure.new(:uncertain)
    end

    # A partial lookup for a recipient says nothing about other accounts.
    # Only complete account rows can confirm a loss. Keep the last known
    # identity across malformed replies, without treating it as connected.
    def compare_accounts(networks, accounts, incomplete, errors)
      current = accounts.to_h { |account| [[account.network, account.id], account] }
      @expected_accounts.merge!(current)
      missing = []
      @expected_accounts.each do |key, account|
        next unless networks.include?(account.network) && !current.key?(key)
        if incomplete[nil] || incomplete[account.id]
          errors.delete([account.network, :unavailable])
          errors << [account.network, :service]
        else
          missing << account
        end
      end
      missing
    end

    def accounts_for(networks, token)
      accounts = @api.request("accounts", token)
      unless accounts.is_a?(Array)
        raise Failure.new(:format) unless block_given? && @expected_accounts.any?
        yield nil
        return []
      end
      rows = accounts.select { |row| row.is_a?(Hash) && valid_id?(row["accountID"]) }
      yield nil if block_given? && rows.size != accounts.size
      rows.group_by { |row| row["accountID"] }.values.filter_map do |copies|
        row = copies.first
        bridge = row["bridge"]
        unless copies.all? { |other| other.slice("bridge", "status", "network", "user") == row.slice("bridge", "status", "network", "user") } &&
            bridge.is_a?(Hash) && !bridge["type"].to_s.empty? && !bridge["provider"].to_s.empty? &&
            row["status"].is_a?(String) && !row["status"].empty?
          yield row["accountID"] if block_given?
          next
        end
        next unless bridge["provider"] == "local"
        next unless %w[connected backfilling].include?(row["status"])
        kind = bridge["type"].to_s.downcase
        network = TYPES[kind]
        if kind == "meta" && ["facebook messenger", "messenger", "facebook"].include?(row["network"].to_s.downcase)
          network = "messenger"
        end
        next unless network && networks.include?(network)
        user = row["user"].is_a?(Hash) ? row["user"] : {}
        name = Communicator.label(user["fullName"])
        name = Communicator.label(user["username"]) if name.empty?
        (network == "whatsapp" ? BeeperWhatsAppAccount : Account).new(network, row["accountID"].dup.freeze, name)
      end
    end

    def verify(chat, token)
      active = accounts_for([chat.account.network], token)
      raise Failure.new(:unavailable) unless active.include?(chat.account)
      row = @api.request(chat_path(chat), token)
      current = decode_chat(chat.account, row)
      raise Failure.new(:unavailable) unless current && current.key == chat.key && current.group == chat.group
      yield row if block_given?
      current
    end

    def chat_path(chat)
      "chats/" + URI.encode_uri_component(chat.id)
    end

    def items(page)
      raise Failure.new(:format) unless page.is_a?(Hash) && page["items"].is_a?(Array)
      page["items"].select { |row| row.is_a?(Hash) }
    end

    def valid_id?(id)
      id.is_a?(String) && !id.empty? && id.bytesize <= 4096 && ![".", ".."].include?(id)
    end

    def timestamp(value)
      Time.iso8601(value).getlocal if value.is_a?(String)
    rescue ArgumentError
      nil
    end

    def decode_chat(account, row)
      return unless row.is_a?(Hash) && row["accountID"] == account.id && valid_id?(row["id"])
      return if row["merge"] || row["mergedIntoChatID"] || row["isArchived"]
      preview = row["preview"]
      deleted = preview.is_a?(Hash) && preview["isDeleted"] == true && !preview["isHidden"] &&
        preview["accountID"] == account.id && preview["chatID"] == row["id"] && valid_id?(preview["id"])
      preview = {} unless visible_message?(preview, account.id, row["id"])
      time = timestamp(row["lastActivity"]) || timestamp(preview["timestamp"]) || Time.at(0)
      unread = row["unreadCount"].is_a?(Integer) ? row["unreadCount"].clamp(0, 999999) : 0
      reminder = unread.zero? && row["isMarkedUnread"] == true
      unread = 1 if reminder
      mine = preview["isSender"]
      incoming = preview["id"] if mine == false
      sender = Communicator.label(preview["senderName"]) if mine == false
      if deleted
        excerpt = Language.text("Message deleted.")
      elsif !restricted?(row) && !restricted?(preview) &&
          Array(preview["attachments"]).none? { |file| file.is_a?(Hash) && restricted?(file) }
        media = MediaInfo.beeper(preview["attachments"])
        excerpt = MediaLabels.preview_text(preview["text"], media.is_a?(MediaInfo) ? media.kind : nil)
        kind = if valid_id?(preview["linkedMessageID"])
          "linked_reply"
        elsif media.is_a?(MediaInfo)
          NotificationPreferences.media_kind(media.kind)
        end
      end
      outgoing_id = preview["id"] if mine == true && sent_preview?(preview) && timestamp(preview["timestamp"]) == time
      chat = Chat.new(account, row["id"], Communicator.label(row["title"]), time, unread,
        incoming, row["isMuted"] == true, row["isReadOnly"] == true, nil, row["type"] != "single",
        nil, nil, sender, mine, nil, excerpt, kind, false, reminder, outgoing_id)
      last = decode_message(chat, preview) if mine == true
      last ? chat.with(last_status: delivery_state(last, preview, row)) : chat
    end
  end
end
