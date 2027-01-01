module Communicator
  class Telegram
    include TelegramActions
    include TelegramContacts
    include TelegramVoice
    include TelegramUploads

    MAX_ID = (1 << 53) - 1
    MAX_SECONDS = (1 << 31) - 1
    MAIN_LIST = { "@type" => "chatListMain" }.freeze
    CachedChat = Data.define(:revision, :chat, :active, :blocked, :video_chat, :channel)
    class GroupCallInfo < MessageInfo
      def group_call_info = message.text
    end
    GROUP_CALL_EVENTS = %w[messageVideoChatScheduled messageVideoChatStarted messageVideoChatEnded
      messageInviteVideoChatParticipants messageGroupCall].freeze

    attr_reader :account

    def initialize(api, diagnostics)
      @api, @log = api, diagnostics
      @rows = {}
      @own_messages = {}
    end

    def inspect = "#<#{self.class}>"

    def logout(token) = @api.logout(token)

    def close
      @snapshot = nil
      @rows.clear
      @own_messages.clear
      @api.close
    end

    def typing?(chat)
      @account == chat.account && @api.typing?(chat.id)
    end

    def drain_calls
      @api.drain_calls.map do |event|
        event.merge("name" => username(@api.cached_user(event["chat"].to_i)))
      end
    end

    def reject_call(id, token)
      @api.reject_call(id, token)
    end

    def elten_audio? = @api.respond_to?(:live_pcm?) && @api.live_pcm?
    def live_audio? = elten_audio? && CallAudio.available?

    def group_call_info(chat)
      return unless @account && chat.account == @account
      id = chat.id.to_i
      cached = @rows[id]
      return unless cached&.chat&.key == chat.key && cached.revision == @api.chat_revision(id)
      cached.video_chat
    end

    def voice_stream(output)
      raise Failure.new(:unsupported) unless elten_audio?
      TelegramPCM.new(self, @account, output: output, diagnostics: @log)
    end

    # A pending private call may arrive before its chat has been loaded.
    # Never substitute a different peer, a group or the saved messages chat.
    def call_target?(chat, invitation)
      return false unless @account
      if chat&.group
        return false if invitation || !chat.group_call_ref || chat.account != @account || chat.title.empty?
        cached = @rows[chat.id.to_i]
        return !!(cached && !cached.blocked && cached.revision == @api.chat_revision(chat.id.to_i) &&
          (cached.channel ? channel_audio? : cached.chat&.writable?) &&
          (chat.group_call_ref != :create || room_creation?) &&
          chat.same_thread?(cached.chat) && cached.chat.group_call_ref == chat.group_call_ref &&
          @api.respond_to?(:live_group_audio?) && @api.live_group_audio?)
      end
      peer = invitation ? invitation.chat : chat&.id
      return false unless peer.is_a?(String) && peer.match?(/\A[1-9][0-9]{0,15}\z/) && peer.to_i <= MAX_ID && peer != @account.id
      return false if @rows[peer.to_i]&.blocked
      return false if chat && (chat.account != @account || chat.id != peer || chat.group)
      return !chat.title.empty? unless invitation
      invitation.incoming? && invitation.belongs_to?(@account) && !invitation.group && invitation.id.match?(/\A[0-9a-f]{32}\z/)
    end

    def start_live(ticket, chat, invitation, token)
      raise Failure.new(:unavailable) unless call_target?(chat, invitation)
      if chat&.group
        channel = @rows.fetch(chat.id.to_i).channel
        row = verify(chat, token, writing: !channel) do |current, peer|
          raise Failure.new(:unavailable) unless room_reference(current, peer, token) == chat.group_call_ref
        end
        raise Failure.new(:unavailable) if row["block_list"] || channel != channel?(row)
        return @api.start_live(ticket, row.fetch("id"), nil, token, group_call_id: chat.group_call_ref, channel: channel)
      elsif invitation
        raise Failure.new(:unavailable) unless invitation.belongs_to?(current_account)
        peer = number(invitation.chat)
      else
        row = verify(chat, token)
        peer = row.dig("type", "user_id")
        unless !group?(row) && positive_id?(peer) && peer.to_s == chat.id && peer.to_s != @account.id && !row["block_list"]
          raise Failure.new(:unavailable)
        end
        info = request("getUserFullInfo", "userFullInfo", token, "user_id" => peer)
        if info["can_be_called"] != true || info["has_private_calls"] == true || info["block_list"]
          raise Failure.new(:call_denied)
        end
      end
      @api.start_live(ticket, peer, invitation&.id, token)
    end

    def control_live(...) = @api.control_live(...)
    def end_live(ticket) = @api.end_live(ticket)

    def snapshot(networks, limit, token, active: nil)
      return Snapshot.new([], [], false) unless networks.include?("telegram")
      raise Failure.new(:format) unless limit.is_a?(Integer) && limit.positive?
      token.raise_if_cancelled!
      drained = @api.drain(token)
      @reported_sim = false
      return pending_snapshot if connection_pending?
      account = current_account
      revision = @api.revision
      active_id = active_private_id(active, account)
      key = [account, limit, revision, active_id]
      if @mute_expiry && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @mute_expiry
        @rows.delete_if { |_, cached| cached.chat&.muted }
        @snapshot = @mute_expiry = nil
      end
      if @snapshot && @snapshot_key == key
        @reactions_ready ||= drained
        return @snapshot
      end
      @log.track(:chats, network: :telegram) do
        rows = []
        seen = {}
        scopes = {}
        # If the first extra row is the active chat, only a second one means "more".
        needed = limit + (active_id ? 2 : 1)
        count = needed
        loop do
          list = request("getChats", "chats", token, "chat_list" => MAIN_LIST, "limit" => count)
          ids = list["chat_ids"]
          raise Failure.new(:format) unless ids.is_a?(Array)
          before = seen.size
          ids.each do |id|
            next if seen[id]
            seen[id] = true
            current = cached_preview(account, id, scopes, token)
            rows << current if current
            break if rows.size >= needed
          rescue Failure => e
            raise unless e.reason == :unavailable || (id == active_id && [:denied, :rejected].include?(e.reason))
            td_fallback(:preview, e)
            @rows.delete(id)
          end
          break if rows.size >= needed || ids.size < count || before == seen.size
          count *= 2
        end
        selected = rows.first(limit)
        missing = seen[active_id] && !@rows.key?(active_id)
        if active_id && !missing && selected.none? { |chat| chat.id == active_id.to_s }
          extra = active_preview(account, active_id, scopes, token)
          selected << extra if extra
        end
        current_account
        next pending_snapshot if connection_pending?
        @rows.keep_if { |id, _| seen[id] || (extra && id == active_id) }
        more = rows.drop(limit).any? { |chat| chat.id != extra&.id }
        page = Snapshot.new(selected.freeze, [].freeze, more)
        updates = @api.take_reaction_updates
        events = @reactions_ready ? reaction_events(updates, page.chats, scopes, token) : []
        @reactions_ready ||= drained
        @snapshot_key, @snapshot = key, page
        events.empty? ? page : page.with(reaction_events: events.freeze)
      end
    rescue Failure => e
      raise unless e.reason == :td_sim
      @snapshot = nil
      td_fallback(:sim, e) unless @reported_sim
      @reported_sim = true
      Snapshot.new([], [["telegram", :td_sim]], false)
    end

    private def connection_pending?
      @api.respond_to?(:connection_pending?) && @api.connection_pending?
    end

    private def pending_snapshot
      current_account if @account || @api.account_id
      # Retain this client's last view without replaying its notifications.
      Snapshot.new(@snapshot&.chats || [], [["telegram", :busy]], @snapshot&.more || false)
    end

    def watch_history(chat, items)
      @api.watch_history(number(chat.id, signed: true), items) if @account && chat.account == @account
    end

    def history(chat, cursor, token)
      @log.track(:history, network: :telegram) do
        row = verify(chat, token)
        start = cursor ? number(cursor) : 0
        data = request("getChatHistory", "messages", token, "chat_id" => row["id"],
          "from_message_id" => start, "offset" => 0, "limit" => 51, "only_local" => false)
        rows = data["messages"]
        raise Failure.new(:format) unless rows.is_a?(Array)
        rows.each { |item| check_message(item, row["id"]) }
        rows = rows.select { |item| start.zero? || item["id"] < start }.uniq { |item| item["id"] }
        rows.sort_by! { |item| item["id"] }
        older = rows.first&.fetch("id")&.to_s
        items = rows.filter_map { |item| message(row, item, token) if visible?(item) }
        removed = @api.deleted_message_ids(row["id"])
        Page.new(items, older, read_through(row), removed)
      end
    end

    def message_info(chat, id, token)
      @log.track(:message_info, network: :telegram) do
        row = verify(chat, token)
        item = fetch_message(row, id, token)
        current = message(row, item, token)
        readers = current.mine ? receipts(row, item, token) : []
        status = readers.empty? ? current.status : "READ"
        details = GROUP_CALL_EVENTS.include?(item.dig("content", "@type")) ? GroupCallInfo : MessageInfo
        details.new(current, current.mine ? status : :received, [], readers)
      end
    end

    def copyable_message(chat, id, token, forwarding:)
      row = verify(chat, token)
      item = fetch_message(row, id, token)
      rights = properties(row, item, token)
      unless rights["can_be_copied"] == true && (!forwarding || rights["can_be_forwarded"] == true) &&
          !rights["has_protected_content_by_current_user"] && !rights["has_protected_content_by_other_user"]
        raise Failure.new(:denied)
      end
      message(row, item, token)
    end

    def message_text_limit
      @api.message_text_limit if @api.respond_to?(:message_text_limit)
    end

    def message_caption_limit
      @api.message_caption_limit if @api.respond_to?(:message_caption_limit)
    end

    def send_text(chat, text, token, reply_to: nil)
      MessageLimits.validate!("telegram", text, client: self)
      content = { "@type" => "inputMessageText", "text" => formatted_text(text),
        "link_preview_options" => { "@type" => "linkPreviewOptions", "is_disabled" => true }, "clear_draft" => false }
      send_content(chat, content, token, reply_to)
    end

    def presence_available?(chat)
      chat.account == @account && !chat.group && chat.id != @account.id
    end

    def contact_online?(chat, token, stop: false)
      return false if stop
      raise Failure.new(:unsupported) unless presence_available?(chat)
      row = verify(chat, token, writing: true)
      id = row.dig("type", "user_id")
      raise Failure.new(:unavailable) unless row.dig("type", "@type") == "chatTypePrivate" && id.to_s == chat.id
      user = request("getUser", "user", token, "user_id" => id)
      raise Failure.new(:unsupported) unless user["id"] == id && user.dig("type", "@type") == "userTypeRegular"
      status = user["status"]
      status.is_a?(Hash) && status["@type"] == "userStatusOnline" &&
        status["expires"].is_a?(Integer) && status["expires"] > Time.now.to_i
    end

    def typing(chat, token)
      row = verify(chat, token, writing: true)
      request("sendChatAction", "ok", token, "chat_id" => row["id"], "action" => { "@type" => "chatActionTyping" })
    end

    def read(chat, id, token)
      @log.track(:receipt, network: :telegram) do
        row = verify(chat, token)
        last = row["last_message"]
        raise Failure.new(:unavailable) unless last && last["id"] == number(id) && visible?(last) && !last["sending_state"]
        viewed(row, last, token, clear_reminder: true)
        current = verify(chat, token)
        { "unread" => unread_count(current), "changed" => current.dig("last_message", "id") != number(id) }
      end
    end

    def read_message(chat, item, token)
      @log.track(:receipt, network: :telegram) do
        row = verify(chat, token)
        target = fetch_message(row, item.id, token)
        raise Failure.new(:unavailable) unless target["is_outgoing"] == item.mine
        own_last = item.mine && row.dig("last_message", "id") == target["id"] &&
          !target["sending_state"] && row["unread_count"].positive?
        if (own_last && !row["is_marked_as_unread"]) || unread_message?(row, target)
          viewed(row, target, token)
          row = verify(chat, token)
        end
        unread_count(row)
      end
    end

    def unread(chat, token)
      @log.track(:receipt, network: :telegram) do
        row = verify(chat, token)
        raise Failure.new(:unavailable) unless unread_count(row).zero?
        marked(row, true, token)
        chat.with(unread: 1, reminder: true)
      end
    end

    def set_network_pin(chat, value, token)
      @log.track(:pin, network: :telegram) do
        row = verify(chat, token)
        unless [true, false].include?(value) && chat.network_pin == !value && main_list_pin(row) == chat.network_pin
          raise Failure.new(:unavailable)
        end
        invalidate(row)
        request("toggleChatIsPinned", "ok", token, "chat_list" => MAIN_LIST, "chat_id" => row["id"], "is_pinned" => value)
        chat.with(network_pin: value)
      end
    end

    def set_muted(chat, value, token, seconds: nil)
      NetworkMute.validate!("telegram", value, seconds)
      @log.track(:mute, network: :telegram) do
        row = verify(chat, token)
        raise Failure.new(:unavailable) unless muted?(row, {}, token) == chat.muted
        settings = row.fetch("notification_settings").merge("use_default_mute_for" => false,
          "mute_for" => value ? (seconds || MAX_SECONDS) : 0)
        invalidate(row)
        request("setChatNotificationSettings", "ok", token, "chat_id" => row["id"], "notification_settings" => settings)
        chat.with(muted: value)
      end
    end

    private

    def td_fallback(step, error)
      @log.detail(:td_fallback, :skipped, network: :telegram, td_step: step,
        reason: error.reason, handled: true, error: error, location: caller_locations(1, 1).first)
    end

    def invalidate(row)
      @snapshot = nil
      @rows.delete(row["id"])
    end

    def request(method, expected, token, fields = {})
      token.raise_if_cancelled!
      result = @api.request(fields.merge("@type" => method), token)
      unless result.is_a?(Hash) && (!expected || result["@type"] == expected)
        raise Failure.new(%w[sendMessage sendMessageAlbum toggleChatIsPinned].include?(method) ? :uncertain : :format)
      end
      result
    end

    def positive_id?(id)
      id.is_a?(Integer) && id.between?(1, MAX_ID)
    end

    def number(id, signed: false)
      raise Failure.new(:format) unless id.is_a?(String) && id.match?(/\A-?[1-9][0-9]{0,15}\z/)
      value = id.to_i
      raise Failure.new(:format) unless positive_id?(signed ? value.abs : value)
      value
    end

    def timestamp(time)
      raise Failure.new(:format) unless time.is_a?(Integer) && time.between?(0, MAX_SECONDS)
      Time.at(time).getlocal
    end

    def label(value)
      name = Communicator.label(value)
      name.match?(/\A[+-]?[0-9][0-9 ()-]*\z/) ? "" : name
    end

    def current_account
      id = @api.account_id
      number(id)
      @account = DirectAccount.for_session(@account, "telegram", id) { label(@api.display_name) }
    end

    def fetch_chat(id, token)
      raise Failure.new(:format) unless id.is_a?(Integer) && positive_id?(id.abs)
      row = request("getChat", "chat", token, "chat_id" => id)
      raise Failure.new(:unavailable) unless row["id"] == id
      check_message(row["last_message"], id) if row["last_message"]
      row
    end

    def peer_for(row, token)
      return unless row["has_protected_content"] == false && row["message_auto_delete_time"] == 0
      type = row["type"]
      case type&.fetch("@type", nil)
      when "chatTypePrivate"
        user = user_for(type["user_id"], token)
        user if user && user.dig("type", "@type") == "userTypeRegular" && !user["restriction_info"]
      when "chatTypeBasicGroup" then type
      when "chatTypeSupergroup"
        id = type["supergroup_id"]
        channel = channel?(row)
        return unless positive_id?(id) && (type["is_channel"] == false || channel)
        if channel
          return unless channel_audio? && !row["block_list"]
          room = video_chat_id(row)
          return unless room || empty_room?(row)
        end
        group = request("getSupergroup", "supergroup", token, "supergroup_id" => id)
        return if group["id"] != id || group["is_channel"] != channel || group["is_direct_messages_group"] ||
          group["is_administered_direct_messages_group"] || group["restriction_info"]
        if channel
          return unless %w[chatMemberStatusMember chatMemberStatusAdministrator chatMemberStatusCreator].include?(group.dig("status", "@type"))
          return unless room ? active_video_chat?(row, room, token) : room_manager?(group)
        end
        group
      end
    end

    def group?(row)
      row.dig("type", "@type") != "chatTypePrivate"
    end

    def channel?(row)
      row.dig("type", "@type") == "chatTypeSupergroup" && row.dig("type", "is_channel") == true
    end

    def channel_audio?
      @api.respond_to?(:live_group_channel?) && @api.live_group_channel?
    end

    def room_creation?
      @api.respond_to?(:live_group_create?) && @api.live_group_create?
    end

    def empty_room?(row)
      return false unless room_creation?
      video = row["video_chat"]
      video.is_a?(Hash) && video["@type"] == "videoChat" && video["group_call_id"] == 0 &&
        video["has_participants"] == false && personal_participant?(video)
    end

    def room_manager?(peer)
      case peer.dig("status", "@type")
      when "chatMemberStatusCreator"
        peer.dig("status", "is_member") == true && !peer.dig("status", "is_anonymous")
      when "chatMemberStatusAdministrator"
        peer.dig("status", "rights", "can_manage_video_chats") == true && !peer.dig("status", "rights", "is_anonymous")
      else false
      end
    end

    def room_reference(row, peer, token)
      return unless group?(row) && row["id"].negative? && !row["block_list"]
      if (id = video_chat_id(row))
        # Channels have already been checked before exposing the chat.
        return id if channel?(row) || active_video_chat?(row, id, token)
        return
      end
      return unless empty_room?(row)
      if peer["@type"] == "chatTypeBasicGroup"
        basic_id = peer["basic_group_id"]
        return unless positive_id?(basic_id)
        peer = request("getBasicGroup", "basicGroup", token, "basic_group_id" => basic_id)
        return unless peer["id"] == basic_id && peer["is_active"] == true && peer.fetch("upgraded_to_supergroup_id", 0) == 0
      end
      :create if room_manager?(peer)
    end

    def readonly?(row, peer)
      return true if channel?(row)
      sender = row["message_sender_id"]
      return true if sender && sender["user_id"].to_s != @account.id
      return true if row["block_list"] || row["view_as_topics"] || peer["paid_message_star_count"].to_i.positive?
      case peer.dig("status", "@type")
      when "chatMemberStatusBanned", "chatMemberStatusLeft" then return true
      when "chatMemberStatusRestricted"
        return true unless peer.dig("status", "is_member") && peer.dig("status", "permissions", "can_send_basic_messages")
      end
      row.dig("permissions", "can_send_basic_messages") != true
    end

    def active_private_id(key, account)
      return unless key.is_a?(Array) && key.size == 3 && key.first(2) == ["telegram", account.id]
      number(key.last)
    rescue Failure => e
      # Group keys are valid but intentionally excluded from private previews.
      td_fallback(:active_key, e) unless key.last.is_a?(String) && key.last.start_with?("-")
      nil
    end

    def active_preview(account, id, scopes, token)
      chat = cached_preview(account, id, scopes, token, active_only: true)
      chat unless chat&.readonly
    rescue Failure => e
      raise unless [:unavailable, :denied, :rejected].include?(e.reason)
      td_fallback(:active_preview, e)
      nil
    end

    def cached_preview(account, id, scopes, token, active_only: false)
      version = @api.chat_revision(id)
      cached = @rows[id]
      if cached && cached.revision == version
        return cached.chat unless active_only && !cached.active
        return
      end
      row = fetch_chat(id, token)
      eligible = active_private_chat?(row)
      return if active_only && !eligible
      peer = peer_for(row, token)
      result = preview(account, row, peer, scopes, version, token) if peer
      @rows[id] = CachedChat.new(version, result, eligible, !!row["block_list"], result && video_chat_summary(row), channel?(row))
      result
    end

    def verify(chat, token, writing: false)
      raise Failure.new(:unavailable) unless @account && current_account == chat.account
      row = fetch_chat(number(chat.id, signed: true), token)
      peer = peer_for(row, token)
      unless peer && title_for(row, peer) == chat.title && group?(row) == chat.group
        raise Failure.new(:unavailable)
      end
      raise Failure.new(:readonly) if writing && (!chat.writable? || readonly?(row, peer))
      yield row, peer if block_given?
      row
    end

    def title_for(row, peer)
      title = label(row["title"])
      title.empty? && !group?(row) ? username(peer) : title
    end

    def preview(account, row, peer, scopes, revision, token)
      title = title_for(row, peer)
      last = row["last_message"]
      last = nil unless last && visible?(last)
      mine = last && last["is_outgoing"]
      remember_own_message(last) if mine
      id = last && !mine ? last["id"].to_s : nil
      sender = last && !mine ? author(row, last, token) : ""
      muted = muted?(row, scopes, token)
      text, kind, silent = notice_for(row, last, scopes, token) if id && !channel?(row)
      kind, silent = "silent", true if channel?(row)
      reminder = row["is_marked_as_unread"] == true && (row["unread_count"] == 0 || confirmed_own_last?(row))
      outgoing_id = last["id"].to_s if mine && !last["sending_state"]
      Chat.new(account, row["id"].to_s, title, timestamp(last ? last["date"] : 0), unread_count(row), id,
        muted, title.empty? || readonly?(row, peer), mine ? status(row, last) : nil,
        group?(row), revision, nil, sender, mine, main_list_pin(row), text, kind, muted || !!silent, reminder, outgoing_id,
        room_reference(row, peer, token))
    end

    def active_private_chat?(row)
      return false if group?(row) || row.dig("type", "user_id") != row["id"] || !main_list_position(row)
      # TDLib can assign a position in a list the chat does not belong to.
      lists = row["chat_lists"]
      lists.is_a?(Array) && lists.one? { |item| item == MAIN_LIST } &&
        lists.none? { |item| item.is_a?(Hash) && item["@type"] == "chatListArchive" } &&
        row["positions"].none? { |item| item.is_a?(Hash) && item["list"].is_a?(Hash) && item["list"]["@type"] == "chatListArchive" }
    end

    def main_list_position(row)
      positions = row["positions"]
      return unless positions.is_a?(Array)
      main = positions.select do |item|
        item.is_a?(Hash) && item["list"].is_a?(Hash) && item["list"]["@type"] == "chatListMain"
      end
      return unless main.one? && !main.first["source"] && main.first["order"].to_s.match?(/\A[1-9]\d*\z/)
      main.first
    end

    def main_list_pin(row)
      value = main_list_position(row)&.fetch("is_pinned", nil)
      value if [true, false].include?(value)
    end

    def notification_setting(row, field, scopes, token)
      settings = row["notification_settings"]
      raise Failure.new(:format) unless settings.is_a?(Hash)
      flag = field == "sound_id" ? "use_default_sound" : "use_default_#{field}"
      if settings[flag]
        type = if channel?(row)
          "notificationSettingsScopeChannelChats"
        elsif group?(row)
          "notificationSettingsScopeGroupChats"
        else
          "notificationSettingsScopePrivateChats"
        end
        settings = scopes[type] ||= request("getScopeNotificationSettings", "scopeNotificationSettings", token,
          "scope" => { "@type" => type })
      end
      settings[field]
    end

    def notice_for(row, item, scopes, token)
      content = item.fetch("content")
      return [nil, "silent", true] if content["@type"] == "messageCall"
      limits = @api.notification_limits(row["id"], item["id"])
      silent = limits&.fetch(:silent) || notification_setting(row, "sound_id", scopes, token).to_s == "0"
      fallback = group?(row) ? "group" : "private"
      if limits&.fetch(:hidden) || notification_setting(row, "show_preview", scopes, token) != true
        return [nil, fallback, silent]
      end
      formatted = content["@type"] == "messageText" ? content["text"] : content["caption"]
      if content["has_spoiler"] || telegram_spoiler?(formatted)
        return [Language.text("Message with hidden content."), fallback, silent]
      end
      kind, text = notice_content(row, content)
      kind = notice_kind(row, item, kind, scopes, token)
      [text, kind || fallback, silent]
    end

    def notice_kind(row, item, kind, scopes, token)
      # TDLib treats disabled mention and pin exceptions as ordinary messages.
      if kind == "pin"
        return kind unless notification_setting(row, "disable_pinned_message_notifications", scopes, token)
        return
      end
      return kind if %w[contact invite group_event topic video_chat].include?(kind)
      reply = item["reply_to"]
      to_me = reply.is_a?(Hash) && reply["@type"] == "messageReplyToMessage" &&
        reply["chat_id"] == row["id"] && @own_messages.key?([row["id"], reply["message_id"]])
      return kind unless to_me || item["contains_unread_mention"] == true
      return if notification_setting(row, "disable_mention_notifications", scopes, token)
      to_me ? "reply" : "mention"
    end

    # A reply target doesn't contain its sender. Use only confirmed IDs from
    # this session. Never fetch the quoted message to generate a notification.
    def remember_own_message(item)
      return if item["sending_state"]
      @own_messages[[item["chat_id"], item["id"]]] = true
      @own_messages.shift while @own_messages.size > 1024
    end

    def notice_content(row, content)
      kind = case content["@type"]
      when "messagePinMessage" then return ["pin", Language.text("Message pinned.")]
      when "messageContactRegistered" then return ["contact", Language.text("A contact joined Telegram.")]
      when "messageChatAddMembers", "messageBasicGroupChatCreate"
        return ["invite", Language.text("You were added to a group.")] if Array(content["member_user_ids"]).include?(@account.id.to_i)
        return ["group_event", Language.text("Group updated.")]
      when *GROUP_CALL_EVENTS then return ["video_chat", group_call_event(content)]
      when "messageForumTopicCreated", "messageForumTopicEdited", "messageForumTopicIsClosedToggled",
          "messageForumTopicIsHiddenToggled" then return ["topic", Language.text("Group topic updated.")]
      when "messageChatJoinByLink", "messageChatJoinByRequest", "messageChatJoinFromCommunity",
          "messageChatDeleteMember", "messageChatOwnerLeft", "messageChatOwnerChanged", "messageChatChangeTitle",
          "messageChatChangePhoto", "messageChatDeletePhoto", "messageSupergroupChatCreate",
          "messageChatUpgradeFrom", "messageChatUpgradeTo"
        return ["group_event", Language.text("Group updated.")] if group?(row)
      when "messageLocation", "messageLiveLocation", "messageVenue" then return ["location", Language.text("Location.")]
      when "messageChecklist", "messageChecklistTasksDone", "messageChecklistTasksAdded"
        return ["checklist", Language.text("Checklist.")]
      when "messagePoll", "messagePollOptionAdded", "messagePollOptionDeleted" then return ["poll", Language.text("Poll.")]
      when "messageVoiceNote" then "voice"
      when "messagePhoto", "messageVideo", "messageVideoNote", "messageAudio", "messageAnimation" then "media"
      when "messageDocument" then "file"
      when "messageSticker" then "sticker"
      end
      text, media = body(content)
      [kind, MediaLabels.preview_text(text, media.is_a?(MediaInfo) ? media.kind : nil)]
    end

    def muted?(row, scopes, token)
      seconds = notification_setting(row, "mute_for", scopes, token)
      raise Failure.new(:format) unless seconds.is_a?(Integer) && seconds >= 0
      if seconds.positive? && seconds < MAX_SECONDS
        expiry = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        @mute_expiry = expiry if !@mute_expiry || expiry < @mute_expiry
      end
      seconds.positive?
    end

    def unread_count(row)
      count = row["unread_count"]
      raise Failure.new(:format) unless count.is_a?(Integer) && count >= 0
      count = 0 if confirmed_own_last?(row)
      row["is_marked_as_unread"] ? [1, count].max : count
    end

    def confirmed_own_last?(row)
      last = row["last_message"]
      last && last["is_outgoing"] && !last["sending_state"] && visible?(last)
    end

    def read_through(row)
      return :all if row["unread_count"] == 0
      return row["last_message"]["id"] if confirmed_own_last?(row)
      last = row["last_read_inbox_message_id"]
      last if last.is_a?(Integer) && last.between?(0, MAX_ID)
    end

    def marked(row, value, token)
      invalidate(row)
      request("toggleChatIsMarkedAsUnread", "ok", token, "chat_id" => row["id"], "is_marked_as_unread" => value)
    end

    def viewed(row, item, token, clear_reminder: false)
      invalidate(row)
      if row["unread_count"].positive?
        request("viewMessages", "ok", token, "chat_id" => row["id"], "message_ids" => [item["id"]],
          "source" => { "@type" => "messageSourceChatHistory" }, "force_read" => true)
      end
      marked(row, false, token) if clear_reminder && row["is_marked_as_unread"]
    end

    def check_message(item, chat_id)
      unless item.is_a?(Hash) && item["@type"] == "message" && positive_id?(item["id"]) &&
          item["chat_id"] == chat_id && item["content"].is_a?(Hash) && [true, false].include?(item["is_outgoing"])
        raise Failure.new(:format)
      end
    end

    def visible?(item)
      item["can_be_saved"] == true && !item["is_channel_post"] && !item["self_destruct_type"] &&
        !item["ephemeral_content"] && !item["restriction_info"] && !item["scheduling_state"] &&
        item["self_destruct_in"] == 0 && item["auto_delete_in"] == 0 && item["ephemeral_message_id"].to_i.zero? &&
        !%w[messageExpiredPhoto messageExpiredVideo messageExpiredVideoNote messageExpiredVoiceNote].include?(item.dig("content", "@type"))
    end

    def fetch_message(row, id, token)
      value = number(id)
      item = request("getMessage", "message", token, "chat_id" => row["id"], "message_id" => value)
      check_message(item, row["id"])
      raise Failure.new(:unavailable) unless item["id"] == value && visible?(item)
      item
    end

    def user_for(id, token)
      return unless positive_id?(id)
      user = @api.cached_user(id) || request("getUser", "user", token, "user_id" => id)
      user if user["id"] == id
    rescue Failure => e
      raise unless e.reason == :unavailable
      td_fallback(:user, e)
      nil
    end

    def username(user)
      return "" unless user
      name = label([user["first_name"], user["last_name"]].compact.join(" "))
      return name unless name.empty?
      nick = label(user.dig("usernames", "active_usernames")&.first)
      nick.empty? ? "" : "@#{nick}"
    end

    def author(row, item, token)
      sender = item["sender_id"]
      return "" unless sender
      if sender["@type"] == "messageSenderUser"
        title = label(row["title"])
        return title if !title.empty? && sender["user_id"] == row.dig("type", "user_id")
        username(user_for(sender["user_id"], token))
      elsif sender["@type"] == "messageSenderChat"
        sender["chat_id"] == row["id"] ? label(row["title"]) : label(item["author_signature"])
      else
        ""
      end
    end

    def unread_message?(row, item)
      return false unless item["is_outgoing"] == false && row["unread_count"].positive?
      last = read_through(row)
      last.is_a?(Integer) && item["id"] > last
    end

    def status(row, item)
      state = item["sending_state"]
      if state
        return "PENDING" if state["@type"] == "messageSendingStatePending"
        return unless state["@type"] == "messageSendingStateFailed"
        return state["can_retry"] ? "FAIL_RETRIABLE" : "FAIL_PERMANENT"
      end
      last = row["last_read_outbox_message_id"]
      last.is_a?(Integer) && last >= item["id"] ? "READ" : "SUCCESS"
    end

    # A chat-bound videoChat and an independent messageGroupCall use
    # different protocols. A past invitation is not a current join offer.
    def video_chat_id(row)
      video = row["video_chat"]
      return unless group?(row) && row["id"].negative? && video.is_a?(Hash) && video["@type"] == "videoChat" &&
        [true, false].include?(video["has_participants"]) && video["group_call_id"].is_a?(Integer) &&
        video["group_call_id"].between?(1, MAX_SECONDS)
      video["group_call_id"] if personal_participant?(video)
    end

    def active_video_chat?(row, id, token)
      return true if row["video_chat"]["has_participants"]
      return false unless @api.respond_to?(:live_group_audio?) && @api.live_group_audio?
      # An empty room can be running or scheduled. Only the former accepts a join.
      call = request("getGroupCall", "groupCall", token, "group_call_id" => id)
      call["id"] == id && call["is_active"] == true && call["is_video_chat"] == true &&
        call["scheduled_start_date"] == 0 && call["is_live_story"] == false && call["is_rtmp_stream"] == false &&
        call["is_joined"] == false && call["need_rejoin"] == false
    rescue Failure => e
      raise if e.reason == :expired
      td_fallback(:group_call, e)
      false
    end

    def personal_participant?(video)
      sender = video["default_participant_id"]
      sender.nil? || (sender.is_a?(Hash) && sender["@type"] == "messageSenderUser" &&
        sender["user_id"].is_a?(Integer) && sender["user_id"].to_s == @account.id)
    end

    def video_chat_summary(row)
      video = row["video_chat"]
      if group?(row) && video.is_a?(Hash) && video["@type"] == "videoChat" &&
          video["group_call_id"].is_a?(Integer) && video["group_call_id"].between?(1, MAX_SECONDS)
        return Language.text("Voice or video chat in progress without end-to-end encryption.") if video["has_participants"] == true
        return Language.text("Voice or video chat without end-to-end encryption. No participants.") if video["has_participants"] == false
      end
      last = row["last_message"]
      return unless last && visible?(last) && last.dig("content", "@type") == "messageGroupCall"
      group_call_event(last["content"])
    end

    def group_call_event(content)
      duration = content["duration"]
      seconds = Language.text("Duration %{duration}.") % { duration: "%d:%02d" % duration.divmod(60) } if
        duration.is_a?(Integer) && duration.between?(1, MAX_SECONDS)
      case content["@type"]
      when "messageGroupCall"
        kind = case content["is_video"]
        when true then Language.text("End-to-end encrypted video conference.")
        when false then Language.text("End-to-end encrypted voice conference.")
        else Language.text("End-to-end encrypted conference.")
        end
        state = if content["is_active"] == true
          Language.text("In progress.")
        elsif content["was_missed"] == true
          Language.text("Missed or declined.")
        elsif seconds
          seconds
        end
        [kind, state].compact.join(" ")
      when "messageVideoChatScheduled"
        date = content["start_date"]
        if date.is_a?(Integer) && date.between?(1, MAX_SECONDS)
          Language.text("Voice or video chat without end-to-end encryption scheduled for %{time}.") %
            { time: timestamp(date).strftime("%d.%m.%Y %H:%M") }
        else
          Language.text("Voice or video chat without end-to-end encryption scheduled.")
        end
      when "messageVideoChatStarted"
        Language.text("Voice or video chat without end-to-end encryption started.")
      when "messageVideoChatEnded"
        [Language.text("Voice or video chat without end-to-end encryption ended."), seconds].compact.join(" ")
      when "messageInviteVideoChatParticipants"
        Language.text("Invitation to a voice or video chat without end-to-end encryption.")
      end
    end

    def body(content)
      kind = content["@type"]
      return [group_call_event(content), nil] if GROUP_CALL_EVENTS.include?(kind)
      media = MediaInfo.telegram(content)
      formatted = kind == "messageText" ? content["text"] : content["caption"]
      if telegram_spoiler?(formatted)
        return [Language.text("Message with hidden content."), !!media]
      end
      text = if formatted
        formatted["text"]
      elsif kind == "messagePoll"
        poll_text(content)
      elsif kind == "messageAnimatedEmoji"
        content["emoji"]
      elsif !media
        Language.text("EGK does not support this message type.")
      end
      [Communicator.message_text(text), media]
    end

    def telegram_spoiler?(formatted)
      formatted && Array(formatted["entities"]).any? { |entity| entity.dig("type", "@type") == "textEntityTypeSpoiler" }
    end

    def message(row, item, token)
      reply = item["reply_to"]
      if reply && reply["@type"] == "messageReplyToMessage" && reply["chat_id"] == row["id"] &&
          positive_id?(reply["message_id"]) && reply["message_id"] != item["id"]
        target = reply["message_id"].to_s
      end
      text, attachment = body(item.fetch("content"))
      attachment = telegram_attachment(item, attachment)&.first || attachment
      mine = item["is_outgoing"]
      remember_own_message(item) if mine
      revision = telegram_forward_revision(item)
      # Polls have an identity for deletion but cannot be forwarded by this adapter.
      forwardable = false unless revision && FORWARD_PERMISSIONS.key?(item.dig("content", "@type"))
      Message.new(item["id"].to_s, mine ? "" : author(row, item, token), text,
        timestamp(item["date"]), mine, attachment, target, unread_message?(row, item), mine ? status(row, item) : nil,
        telegram_actions(item), telegram_voice_duration(item), forwardable, revision)
    end

    def properties(row, item, token)
      request("getMessageProperties", "messageProperties", token, "chat_id" => row["id"], "message_id" => item["id"])
    end

    def receipts(row, item, token)
      return [] if item["sending_state"]
      rights = properties(row, item, token)
      target = { "chat_id" => row["id"], "message_id" => item["id"] }
      if !group?(row) && rights["can_get_read_date"]
        date = request("getMessageReadDate", nil, token, target)
        return [] unless date["@type"] == "messageReadDateRead" && date["read_date"].to_i.positive?
        title = label(row["title"])
        title = username(user_for(row.dig("type", "user_id"), token)) if title.empty?
        [Receipt.new(title.empty? ? nil : title, timestamp(date["read_date"]))]
      elsif group?(row) && rights["can_get_viewers"]
        data = request("getMessageViewers", "messageViewers", token, target)
        data.fetch("viewers").map do |viewer|
          name = username(user_for(viewer["user_id"], token))
          time = viewer["view_date"]
          Receipt.new(name.empty? ? nil : name, time.is_a?(Integer) && time.positive? ? timestamp(time) : nil)
        end
      else
        []
      end
    rescue Failure => e
      raise unless [:unavailable, :denied, :unsupported].include?(e.reason)
      td_fallback(:receipts, e)
      []
    end
  end
end
