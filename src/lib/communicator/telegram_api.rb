require "securerandom"

module Communicator
  class TelegramPipe < BridgePipe
    ERRORS = BridgePipe::ERRORS.merge("binary" => :binary, "macos_version" => :macos_version,
      "td_storage" => :td_storage).freeze

    private

    def sensitive?(payload)
      super || payload["op"] == "live" || (payload["op"] == "send" && payload["query"].is_a?(Hash) &&
        %w[sendMessage sendMessageAlbum editMessageText writeGeneratedFilePart].include?(payload.dig("query", "@type")))
    end

    def process_command(path, directory = nil)
      return super unless Communicator.posix?
      library = TelegramVoiceLibrary.new(@host).verified_directory
      library ? [path, "--stdio", "--voice-dir", library] : super
    end

    def windows_files(_path)
      TelegramBuild::BY_TARGET.fetch(Communicator.binary_target)
    end

    def verified_path
      target = Communicator.binary_target
      directory = "bin/#{target}/telegram"
      executable, suffix = if Communicator.linux?
        ["egc-telegram", /\.so(?:\.|\z)/i]
      elsif Communicator.mac?
        ["egc-telegram", /\.dylib\z/i]
      else
        ["egc-telegram.exe", /\.dll\z/i]
      end
      manifest = TelegramBuild::BY_TARGET.fetch(target)
      files = manifest.to_h do |name, digest|
        [name, verify_asset("#{directory}/#{name}", digest, executable: name == executable)]
      end
      path = files.fetch(executable)
      libraries = Dir.children(File.dirname(path)).grep(suffix)
      raise Failure.new(:binary) unless (libraries - files.keys).empty?
      path
    rescue StandardError => e
      Diagnostics.current&.log&.detail(:td_library, :binary, network: :telegram, td_step: :binary, handled: true, error: e)
      raise Failure.new(:binary), cause: nil
    end
  end

  class TelegramAPI
    include TelegramCalls

    CHANGES = %w[updateNewChat updateNewMessage updateMessageSendSucceeded updateMessageSendFailed
      updateMessageContent updateMessageEdited updateMessageInteractionInfo updateMessageUnreadReactions updateMessageMentionRead
      updateDeleteMessages updateChatLastMessage updateChatTitle updateChatVideoChat
      updateChatPosition updateChatReadInbox updateChatReadOutbox updateChatIsMarkedAsUnread
      updateChatNotificationSettings updateScopeNotificationSettings updateChatHasProtectedContent
      updateChatMessageAutoDeleteTime updateChatPermissions updateChatRemovedFromList updateChatAddedToList
      updateChatMessageSender updateChatBlockList updateChatViewAsTopics updateChatDefaultDisableNotification
      updateBasicGroup updateSupergroup].freeze
    UNCERTAIN_ON_INTERRUPTION = %w[sendMessage sendMessageAlbum editMessageText deleteMessages addMessageReaction
      removeMessageReaction toggleChatIsPinned].freeze
    CONNECTION_STEPS = {
      "connectionStateWaitingForNetwork" => :connection_waiting,
      "connectionStateConnectingToProxy" => :connection_proxy,
      "connectionStateConnecting" => :connection_connecting,
      "connectionStateUpdating" => :connection_updating,
      "connectionStateReady" => :connection_ready
    }.freeze

    RECENT_DELETIONS = 1024
    attr_reader :revision, :account_id, :display_name, :dir, :reaction_settings, :message_text_limit

    def initialize(pipe, diagnostics)
      @pipe, @log = pipe, diagnostics
      @lock = Mutex.new
      @revision = @global_revision = 0
      @chat_revisions = {}
      @users = {}
      @typing = {}
      @permanent_deletions = {}
      @visible_messages = {}.freeze
      @unread_reactions = {}
      @pending_reactions = {}
      @notification_chats = {}
      @notification_limits = {}
      @sim_restricted = false
      initialize_calls
    end

    def inspect = "#<#{self.class}>"

    def message_caption_limit
      @premium_caption_limit || @caption_limit || MessageLimits::CAPTION_DEFAULTS.fetch("telegram")
    end

    def verify_binary(token)
      @log.track(:td_bridge) do
        hello = @pipe.call({ "op" => "hello" }, token)
        target = Communicator.binary_target
        raise Failure.new(:binary) unless hello["protocol"] == 1 && hello["version"] == TelegramBuild.version(target)
        @live_pcm = hello["live_pcm"] == "pcm48" && TelegramBuild.calls_available?(target)
        @live_group_audio = @live_pcm && hello["live_group_audio"] == true
        @live_group_channel = @live_group_audio && hello["live_group_channel"] == true
        @live_group_create = @live_group_audio && hello["live_group_create"] == true
        true
      end
    end

    def check_installation(token)
      verify_binary(token)
      @log.track(:td_workspace) { @pipe.call({ "op" => "check_workspace" }, token) }
      true
    end

    def start(token)
      @connection_step = nil
      @message_text_limit = MessageLimits::DEFAULTS.fetch("telegram")
      @caption_limit = @premium_caption_limit = @premium = @caption_limit_pending = nil
      verify_binary(token)
      @log.track(:td_start) do
        result = @pipe.call({ "op" => "start" }, token)
        @client = result["client_id"]
        @dir = result["directory"]
        raise Failure.new(:format) unless @dir.is_a?(String) && !@dir.empty?
        @auth = TelegramAuthorization.new(@client, @log)
      end
      @log.track(:td_initial) do
        exchange_auth(:td_initial, { "@type" => "getAuthorizationState", "@extra" => SecureRandom.hex(16) }, token)
      end
    end

    def authorize_step(step, input, token)
      if step == :td_parameters
        key = SecureRandom.base64(32)
        input = input.merge("database_directory" => @dir, "files_directory" => @dir,
          "database_encryption_key" => key)
      end
      exchange_auth(step, @auth.request(step, input), token)
    ensure
      Secrets.erase(key)
    end

    def logout(token)
      @log.track(:td_logout) do
        @lock.synchronize do
          check_authorization
          @pipe.call({ "op" => "logout" }, token)
        end
      end
    end

    def request(query, token)
      @lock.synchronize { request_locked(query, token) }
    end

    def with_upload(transfer)
      @lock.synchronize do
        check_ready
        raise Failure.new(:busy) if @upload
        @upload = transfer
      end
      yield
    ensure
      @lock.synchronize do
        if @upload.equal?(transfer)
          @upload = nil
          transfer.active_generations.each { |id| cancel_generation(id) }
        end
      end
    end

    def wait_for_upload(token, deadline)
      loop do
        @lock.synchronize do
          check_ready
          return if yield
          raise Failure.new(:uncertain) if now >= deadline
          receive(250, token)
        end
      end
    end

    def drain(token)
      drained = @lock.synchronize { drain_locked(token, 128) }
      return drained if connection_pending?
      finish_login(token) if @login_pending
      refresh_caption_limit(token) if @caption_limit_pending
      drained
    end

    # This gates snapshots only. The receiver must keep processing updates,
    # including a closed session and responses to requests already in flight.
    def connection_pending?
      %i[connection_waiting connection_proxy connection_connecting].include?(@connection_step)
    end

    def chat_revision(id)
      [@global_revision, @chat_revisions.fetch(id, 0)].max
    end

    def watch_history(chat, items)
      @visible_messages = items.to_h { |item| [[chat, item.id], true] }.freeze
    end

    def deleted_message_ids(chat)
      @lock.synchronize do
        ids = {}
        @permanent_deletions.each_key { |owner, id| ids[id] = true if owner == chat }
        ids.freeze
      end
    end

    def cached_user(id) = @users[id]

    def notification_limits(chat, message)
      @notification_limits[[chat, message]]
    end

    def take_reaction_updates
      @lock.synchronize do
        pending, @pending_reactions = @pending_reactions, {}
        pending
      end
    end

    def typing?(id)
      @typing.fetch(id.to_i, 0) > now
    end

    def close
      return if @closed
      @closed = true
      close_calls
      @auth&.close
      @users.clear
      @typing.clear
      @permanent_deletions.clear
      @visible_messages = {}.freeze
      @unread_reactions.clear
      @pending_reactions.clear
      @notification_chats.clear
      @notification_limits.clear
      @pipe.shutdown
    end

    private

    def request_locked(query, token)
      check_ready
      mutation = UNCERTAIN_ON_INTERRUPTION.include?(query["@type"])
      id = SecureRandom.hex(16)
      submit(query.merge("@extra" => id), token)
      # Synchronous downloads include network transfer. Reserve time in
      # the outer task for reading the body and TDLib cleanup.
      download = query["@type"] == "downloadFile" && query["synchronous"] == true
      part_id = id if query["@type"] == "readFilePart"
      large = download && query["limit"].to_i > Document::MAX_BYTES
      started = now
      deadline = started + (large ? AttachmentTransfer::PIPE_TIMEOUT : (download ? 40 : 15))
      action = BridgePipe::PipeTrace::QUERIES.fetch(query["@type"], :td_query)
      responses = 0
      loop do
        if now > deadline
          reason = mutation ? :uncertain : :timeout
          @log.detail(:td_response, reason, network: :telegram, ipc_action: action, reason: :timeout,
            attempts: responses, timeout_ms: ((deadline - started) * 1000).round,
            elapsed_ms: ((now - started) * 1000).round, writing: mutation)
          raise Failure.new(reason)
        end
        event = receive(250, token, part_id)
        responses += 1
        # TDLib may execute a previously queued change after verification.
        raise Failure.new(:uncertain) if mutation && @sim_restricted
        check_ready
        next unless event && event["@extra"] == id
        if event["@type"] == "error"
          reason = error(event["code"], query["@type"])
          @log.detail(:td_response, reason, network: :telegram, ipc_action: action, td_code: event["code"], attempts: responses,
            elapsed_ms: ((now - started) * 1000).round, writing: mutation)
          raise Failure.new(reason)
        end
        if mutation || download || now - started >= 1
          @log.detail(:td_response, :ok, network: :telegram, ipc_action: action, attempts: responses,
            elapsed_ms: ((now - started) * 1000).round, writing: mutation)
        end
        return event
      end
    end

    def drain_locked(token, limit, updates_only: false, deadline: nil)
      # Continue receiving while restricted. The release arrives through
      # this same queue, including when Telegram is the only connected service.
      check_authorization
      drained = false
      limit.times do
        unless receive(0, token, deadline: deadline)
          drained = true
          break
        end
        check_authorization
      end
      check_ready unless updates_only
      drained
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def check_authorization
      raise Failure.new(:expired) if @closed || @auth&.step != :td_ready
    end

    def check_ready
      check_authorization
      raise Failure.new(:td_sim) if @sim_restricted
    end

    def submit(query, token, deadline: nil)
      token.raise_if_cancelled!
      options = deadline ? { timeout: remaining_live_time(deadline) } : {}
      @pipe.call({ "op" => "send", "query" => query }, token, **options)
    end

    def cancel_generation(id, deadline: nil)
      return if !id || @closed
      submit({ "@type" => "finishFileGeneration", "@extra" => SecureRandom.hex(16), "generation_id" => id,
        "error" => { "@type" => "error", "code" => 400, "message" => "Cancelled" } },
        EltenAPI::Tasks::CancellationToken.new, deadline: deadline)
    rescue Failure => e
      @log.detail(:td_fallback, e.reason, network: :telegram, td_step: :cancel_upload, handled: true, error: e)
      @log.record(:td_workspace, e.reason, error: e)
    end

    def exchange_auth(step, query, token)
      submit(query, token)
      deadline = now + 50
      while @auth.step == step
        raise Failure.new(:timeout) if now >= deadline
        event = receive(250, token)
        if step == :td_initial && event && event["@extra"] == query["@extra"]
          raise Failure.new(error(event["code"], query["@type"])) if event["@type"] == "error"
          @auth.accept("@client_id" => @client, "@type" => "updateAuthorizationState", "authorization_state" => event)
        end
        raise Failure.new(@auth.fault) if @auth.fault
      end
      case @auth.step
      when :td_ready
        @login_pending = true
        return @auth.step if connection_pending?
        begin
          finish_login(token)
        rescue Failure => e
          # Keep the authorised TDLib client alive until the main device
          # confirms the SIM, even if getMe or setOption was postponed.
          raise unless e.reason == :td_sim
          @log.detail(:td_fallback, :skipped, network: :telegram, td_step: :profile,
            reason: :td_sim, handled: true, retry: true, error: e)
        end
      when :td_closed, :td_closing then raise Failure.new(:expired)
      when :td_unsupported, :td_other_device then raise Failure.new(:unsupported)
      end
      @auth.step
    end

    def finish_login(token)
      check_ready
      unless @account_id
        @log.track(:td_profile) do
          me = request({ "@type" => "getMe" }, token)
          unless me["@type"] == "user" && me["id"].is_a?(Integer) && me["id"].positive?
            raise Failure.new(:format)
          end
          @account_id = me["id"].to_s
          caption_account(me)
          @display_name = Communicator.label([me["first_name"], me["last_name"]].compact.join(" "))
        end
      end
      enable_notification_updates(token)
      refresh_caption_limit(token) if @caption_limit_pending
      @login_pending = false
    end

    def caption_account(user)
      premium = user["is_premium"] == true
      return if @premium == premium
      @premium = @caption_limit_pending = premium
      @premium_caption_limit = nil
    end

    # message_caption_length_max is the ordinary config limit. TDLib exposes
    # the subscription-specific limit separately from its local app config.
    def refresh_caption_limit(token)
      @lock.synchronize do
        return unless @caption_limit_pending
        @caption_limit_pending = false
        type = { "@type" => "premiumLimitTypeCaptionLength" }
        limit = request_locked({ "@type" => "getPremiumLimit", "limit_type" => type }, token)
        return unless @premium && !@caption_limit_pending
        value = limit["premium_value"]
        unless limit["@type"] == "premiumLimit" && limit["type"] == type &&
            value.is_a?(Integer) && value.between?(1, 1_000_000)
          raise Failure.new(:format)
        end
        @premium_caption_limit = value
      end
    rescue Failure => e
      raise unless %i[format rejected unavailable unsupported denied busy service timeout].include?(e.reason)
      @log.detail(:td_fallback, :skipped, network: :telegram, td_step: :profile, reason: e.reason, handled: true, error: e)
    end

    def update_length_limit(name, option)
      return unless %w[message_text_length_max message_caption_length_max].include?(name)
      return unless option.is_a?(Hash) && option["@type"] == "optionValueInteger"
      value = option["value"].to_s
      return unless value.match?(/\A[1-9]\d{0,6}\z/) && value.to_i <= 1_000_000
      case name
      when "message_text_length_max" then @message_text_limit = value.to_i
      when "message_caption_length_max"
        if @premium && @caption_limit != value.to_i
          @premium_caption_limit = nil
          @caption_limit_pending = true
        end
        @caption_limit = value.to_i
      end
    end

    # TDLib defaults to zero notification groups, which suppresses updates
    # carrying is_silent and show_preview. This option is local to the client.
    def enable_notification_updates(token)
      result = request({ "@type" => "setOption", "name" => "notification_group_count_max",
        "value" => { "@type" => "optionValueInteger", "value" => "25" } }, token)
      raise Failure.new(:format) unless result["@type"] == "ok"
    rescue Failure => e
      raise unless [:rejected, :denied, :unavailable].include?(e.reason)
      @log.detail(:td_fallback, :skipped, network: :telegram, td_step: :notification_setup,
        reason: e.reason, handled: true, error: e)
      @log.record(:poll, :unsupported, network: :telegram, error: e)
    end

    def receive(timeout, token, part_id = nil, deadline: nil)
      timeout = [timeout, 4].min if @live_pcm && @live_ticket
      token.raise_if_cancelled!
      options = deadline ? { timeout: remaining_live_time(deadline) } : {}
      event = @pipe.call({ "op" => "receive", "timeout_ms" => timeout }, token, **options)["event"]
      if event.is_a?(Hash) && event["@type"] == "data" &&
          (@closed || event["@client_id"] != @client || !part_id || event["@extra"] != part_id)
        Secrets.erase_media(event)
      end
      raise Failure.new(:expired) if @closed
      return unless event
      raise Failure.new(:format) unless event.is_a?(Hash) && event["@client_id"] == @client
      @auth.accept(event)
      if event["@type"] == "updateFileGenerationStart" && event["conversion"].to_s.match?(/\Aegk-[a-f0-9]{32}\z/) &&
          !@upload&.owns_conversion?(event["conversion"])
        cancel_generation(event["generation_id"], deadline: deadline)
      else
        @upload&.accept(event)
      end
      case event["@type"]
      when "updateConnectionState"
        update_connection(event["state"])
      when "updateSimBindingState"
        update_sim_binding(event["state"])
      when "updateOption"
        update_length_limit(event["name"], event["value"])
      when "updateCall"
        update_call(event["call"])
      when "updateNotificationGroup"
        notification_group(event, event["notification_group_id"], event["added_notifications"])
      when "updateActiveNotifications"
        Array(event["groups"]).each do |group|
          notification_group(group, group["id"], group["notifications"]) if group.is_a?(Hash)
        end
      when "updateNotification"
        remember_notification(@notification_chats[event["notification_group_id"]], event["notification"], false)
      when "updateReactionNotificationSettings"
        @reaction_settings = event["notification_settings"]
      when "messages"
        Array(event["messages"]).each { |item| remember_reactions(item) }
      when "message"
        remember_reactions(event)
      when "chat"
        remember_reactions(event["last_message"])
      when "updateUser"
        user = event["user"]
        if user.is_a?(Hash) && user["id"].is_a?(Integer)
          caption_account(user) if user["id"].to_s == @account_id
          @global_revision = (@revision += 1) if @users[user["id"]] != user
          @users[user["id"]] = user
        end
      when "updateChatAction"
        id = event["chat_id"]
        @typing.delete_if { |_, deadline| deadline <= now }
        if event.dig("action", "@type") == "chatActionTyping"
          @typing[id] = now + 5
        else
          @typing.delete(id)
        end
      when *CHANGES
        remember_reactions(event, update: true) if event["@type"] == "updateMessageUnreadReactions"
        record_deletions(event) if event["@type"] == "updateDeleteMessages"
        invalidate_chat(event["chat_id"] || event.dig("message", "chat_id") || event.dig("chat", "id"))
      end
      event
    end

    def update_connection(state)
      step = CONNECTION_STEPS[state["@type"]] if state.is_a?(Hash)
      return unless step && step != @connection_step
      pending = connection_pending?
      @connection_step = step
      waiting = connection_pending?
      # On reconnection even a quiet chat may need a new preview. A
      # transition to Updating already means that TDLib has a connection.
      invalidate_chat(nil) if pending && !waiting
      @log.detail(:td_fallback, waiting ? :busy : :ok, network: :telegram, td_step: step,
        retry: waiting, restored: pending && !waiting)
    end

    # Never retain device details or the raw update. A required binding
    # alone doesn't block this session, and malformed updates can't clear it.
    def update_sim_binding(state)
      return unless state.is_a?(Hash) && state["@type"] == "simBindingState"
      required, restricted = state.values_at("is_required", "is_restricted")
      return unless required == false || (required == true && [true, false].include?(restricted))
      blocked = required && restricted
      return if blocked == @sim_restricted
      @sim_restricted = blocked
      invalidate_chat(nil)
    end

    def invalidate_chat(id)
      @revision += 1
      if id.is_a?(Integer) && @chat_revisions.size < 4096
        @chat_revisions[id] = @revision
      else
        @chat_revisions.clear
        @global_revision = @revision
      end
    end

    def notification_group(group, id, notifications)
      chat = group["chat_id"]
      return unless chat.is_a?(Integer) && chat.abs.between?(1, Telegram::MAX_ID)
      if id.is_a?(Integer) && id.positive?
        @notification_chats.delete(id)
        @notification_chats[id] = chat
        @notification_chats.shift while @notification_chats.size > 512
      end
      silent = group["notification_sound_id"].to_s == "0"
      Array(notifications).each { |notice| remember_notification(chat, notice, silent) }
    end

    # TDLib puts is_silent on the notification, not on the message. Keep only
    # restrictions, never a copy of the push payload or the sender's details.
    def remember_notification(chat, notice, silent)
      return unless notice.is_a?(Hash) && (type = notice["type"]).is_a?(Hash)
      case type["@type"]
      when "notificationTypeNewMessage"
        item = type["message"]
        return unless item.is_a?(Hash) && item["is_outgoing"] == false
        chat ||= item["chat_id"]
        return unless item["chat_id"] == chat
        message = item["id"]
        hidden = type["show_preview"] != true
      when "notificationTypeNewPushMessage"
        return unless type["is_outgoing"] == false
        message = type["message_id"]
        hidden = !type["content"].is_a?(Hash) || type["content"]["@type"] == "pushMessageContentHidden"
      else return
      end
      silent ||= notice["is_silent"] == true
      return unless (silent || hidden) && chat.is_a?(Integer) && chat.abs.between?(1, Telegram::MAX_ID) &&
        message.is_a?(Integer) && message.between?(1, Telegram::MAX_ID)
      key = [chat, message]
      previous = @notification_limits[key]
      limits = { silent: silent || previous&.fetch(:silent) == true, hidden: hidden || previous&.fetch(:hidden) == true }
      return if previous == limits
      @notification_limits[key] = limits.freeze
      @notification_limits.shift while @notification_limits.size > 1024
      invalidate_chat(chat)
    end

    def record_deletions(event)
      return unless event["is_permanent"] == true && event["from_cache"] == false && event["message_ids"].is_a?(Array)
      chat = event["chat_id"]
      return unless chat.is_a?(Integer) && chat.abs.between?(1, Telegram::MAX_ID)
      event["message_ids"].each do |id|
        next unless id.is_a?(Integer) && id.between?(1, Telegram::MAX_ID)
        @permanent_deletions[[chat, id.to_s]] = true
        key = [chat, id]
        @unread_reactions.delete(key)
        @pending_reactions.delete(key)
        @notification_limits.delete(key)
      end
      visible = @visible_messages
      if @permanent_deletions.size > RECENT_DELETIONS * 2 + visible.size
        oldest = @permanent_deletions.size - RECENT_DELETIONS
        @permanent_deletions.keys.take(oldest).each do |key|
          @permanent_deletions.delete(key) unless visible.key?(key)
        end
      end
    end

    def remember_reactions(item, update: false)
      return unless item.is_a?(Hash) && item["unread_reactions"].is_a?(Array)
      chat, message = item.values_at("chat_id", update ? "message_id" : "id")
      return unless chat.is_a?(Integer) && chat.abs.between?(1, Telegram::MAX_ID) &&
        message.is_a?(Integer) && message.between?(1, Telegram::MAX_ID)
      key = [chat, message]
      return if !update && @unread_reactions.key?(key)
      current = item["unread_reactions"].filter_map do |entry|
        next unless entry.is_a?(Hash) && entry["sender_id"].is_a?(Hash) && entry["type"].is_a?(Hash)
        sender = entry["sender_id"]
        case sender["@type"]
        when "messageSenderUser"
          next unless sender["user_id"].is_a?(Integer) && sender["user_id"].between?(1, Telegram::MAX_ID)
        when "messageSenderChat"
          next unless sender["chat_id"].is_a?(Integer) && sender["chat_id"].abs.between?(1, Telegram::MAX_ID)
        else next
        end
        [sender, entry["type"]]
      end.uniq
      previous = @unread_reactions.delete(key) || []
      unless current.empty?
        @unread_reactions[key] = current
        @unread_reactions.shift while @unread_reactions.size > 512
      end
      return unless update
      pending = (@pending_reactions.delete(key) || []) & current
      pending |= current - previous
      @pending_reactions[key] = pending unless pending.empty?
      @pending_reactions.shift while @pending_reactions.size > 64
    end

    def error(code, method)
      case code
      when 404
        case method
        when "getAuthorizationState" then :td_state
        when "getMe" then :td_account
        when "getChats" then :td_chats
        else :unavailable
        end
      when 429 then :busy
      when 401 then :expired
      when 400 then :rejected
      when 403 then :denied
      else :service
      end
    end
  end
end
