module Communicator
  class WhatsApp
    include BridgeMessages
    include WhatsAppGroups

    RECOVERY_RESULTS = { "pending" => :start, "failed" => :service, "empty" => :empty, "partial" => :partial }.freeze

    attr_reader :recovery, :account
    PartialRead = Data.define(:remaining)
    ChatActivity = Data.define(:key, :expires, :typing, :recording)

    EmptyHistory = Data.define(:can_request, :reminder, :can_recover_unread, :chat, :read_token) do
      def inspect = "#<WhatsApp::EmptyHistory>"
    end

    def empty_history(chat)
      @empty_histories&.[](chat.id) if @account == chat.account
    end

    def current_empty_read?(chat, expected)
      history = empty_history(chat)
      history&.read_token && history.chat == chat && history == expected
    end

    def initialize(pipe, diagnostics)
      @pipe, @log = pipe, diagnostics
      @cache_error = false
      @prefetch_lock = Mutex.new
      @prefetched = {}
    end

    def close
      clear_prefetched_voice
      super
    end

    CLOSING_STAGE = :wa_closing

    def voice_available?(chat, invitation)
      return false unless @voice_codec && CallAudio.available? && @account && chat && chat.account == @account
      return false unless chat.writable?
      unless invitation
        expected = chat.group ? (chat.group_call_ref || :group) : :private
        return @voice_chats&.fetch(chat.id, nil) == expected
      end
      invitation.incoming? && invitation.belongs_to?(@account) && !!invitation.group == !!chat.group &&
        invitation.voice_offer? && invitation.chat == chat.id && invitation.id.match?(/\A[0-9a-f]{32}\z/)
    end

    def voice_stream(output)
      VoiceStream.new(@pipe, @account, output: output, diagnostics: @log, verify: method(:voice_available?))
    end

    def reject_call(id, token)
      @pipe.call({ "op" => "reject_call", "id" => id }, token, timeout: 8)
    end

    def call_handoff?(chat, invitation)
      return false unless @desktop && @account
      return invitation.id.match?(/\A[0-9a-f]{32}\z/) if invitation
      chat && chat.account == @account && !chat.group && chat.writable? && @desktop_chats&.key?(chat.id)
    end

    def call_handoff(chat, invitation, token)
      raise Failure.new(:unavailable) unless call_handoff?(chat, invitation)
      request = { "op" => "call_desktop", "account" => @account.id }
      if invitation
        request["id"] = invitation.id
      else
        request["chat"] = identifier(chat.id)
      end
      result = @pipe.call(request, token, timeout: 16)
      raise Failure.new(:desktop) unless result["opened"] == true
      nil
    rescue Failure => e
      raise Failure.new(:desktop) if [:unsupported, :unavailable].include?(e.reason)
      raise
    end

    def pairing_confirmed?
      @pair_confirmed == true
    end

    def self.profile
      raise Failure.new(:unavailable) unless Session.logged? && !Session.name.to_s.empty?
      Digest::SHA256.hexdigest("egc/whatsapp/profile/" + Session.name.to_s.downcase)
    end

    def self.saved?(host)
      return false unless Session.logged? && !Session.name.to_s.empty? && host.respond_to?(:data_path)
      SessionFiles.new(host, "WhatsApp", profile).saved?
    end

    def restore(profile, token)
      verify_binary(token)
      @log.track(:wa_restore) do
        @pipe.call({ "op" => "restore", "profile" => profile }, token, timeout: 35)
      end
    end

    def remember(profile, token)
      @log.track(@saved_early ? :wa_checkpoint : :wa_save) do
        @pipe.call({ "op" => "remember", "profile" => profile }, token)
      end
    end

    def forget(profile, token)
      verify_binary(token)
      @log.track(:wa_forget) { @pipe.call({ "op" => "forget", "profile" => profile }, token) }
    end

    def verify_binary(token)
      @log.track(:wa_bridge) do
        hello = @pipe.call({ "op" => "hello" }, token)
        raise Failure.new(:binary) unless hello["protocol"] == 1
        @desktop = hello["desktop"] == true && Communicator.binary_target.start_with?("windows-")
        @voice_codec = hello["voice_call"] == "pcm48"
        @group_dial = hello["voice_group_dial"] == true
      @group_join = hello["voice_group_join"] == true
        @group_management = hello["group_management"] == true
        true
      end
    end

    def request_code(number, token, profile: nil)
      phone = InternationalPhone.digits(number)
      unless phone
        @log.detail(:auth_validation, :format, network: "whatsapp", auth_field: :phone,
          auth_issue: number.to_s.empty? ? :empty : :invalid_format, phase: :before)
        raise Failure.new(:format)
      end
      verify_binary(token)
      @log.track(:wa_code) do
        data = { "op" => "pair", "phone" => phone }
        data["profile"] = profile if profile
        result = @pipe.call(data, token, timeout: 35)
        code = result["code"]
        unless code.is_a?(String) && code.match?(/\A[A-Z0-9]{4}-?[A-Z0-9]{4}\z/i)
          @log.detail(:auth_validation, :format, network: "whatsapp", auth_field: :pair_code,
            auth_issue: :invalid_response, phase: :response)
          raise Failure.new(:format)
        end
        code.delete("-")
      ensure
        Secrets.erase(code)
      end
    ensure
      Secrets.erase(phone)
    end

    def initial_snapshot(limit, token, progress: nil, pairing: false)
      repeated = false
      loop do
        wait_ready(token, progress: progress, pairing: pairing)
        token.raise_if_cancelled!
        progress&.update(message: Language.text("Retrieving WhatsApp conversations."))
        begin
          return @log.track(:wa_sync) { snapshot(["whatsapp"], limit, token) }
        rescue Failure => e
          raise unless e.reason == :offline && @saved_early && !repeated
          repeated = true
          token.raise_if_cancelled!
        end
      end
    end

    def wait_ready(token, progress: nil, pairing: false)
      @log.track(:wa_wait) do
        last_state = nil
        retries = 0
        offline_checks = 0
        loop do
          token.raise_if_cancelled!
          result = @pipe.call({ "op" => "status" }, token)
          state = result["state"]
          if result["paired"] == true && !@pair_confirmed
            @pair_confirmed = true
            @saved_early = result["saved"] == true
            @log.record(:wa_paired, :ok)
            @log.record(:wa_save, @saved_early ? :ok : :storage)
            progress&.update(message: Language.text("WhatsApp confirmed pairing. Keys saved. Waiting for a connection.")) if @saved_early
          end
          case state
          when "ready" then break
          when "expired" then raise Failure.new(:expired)
          when "offline"
            raise Failure.new(:storage) if @pair_confirmed && !@saved_early
            if last_state != state
              @log.record(:wa_wait, :offline)
              message = @saved_early ? Language.text("Connection interrupted. Session saved. Waiting for the network to become available.") :
                Language.text("Connection interrupted. Checking for pairing confirmation.")
              progress&.update(message: message) if pairing
            end
            unless @saved_early
              offline_checks += 1
              raise Failure.new(:offline) unless pairing && offline_checks < 10
            end
          when "waiting"
          else raise Failure.new(:format)
          end
          last_state = state
          if @saved_early && result["retry"] == true && retries < 2
            retries += 1
            progress&.update(message: Language.text("Reconnecting to WhatsApp without a new code."))
            begin
              @log.track(:wa_reconnect) { @pipe.call({ "op" => "reconnect" }, token, timeout: 20) }
            rescue Failure => e
              raise unless [:offline, :busy].include?(e.reason)
              raise if retries == 2 && e.reason == :offline
            end
          end
          sleep(0.35)
        end
      end
    end

    def logout(token)
      @log.track(:wa_logout) { @pipe.call({ "op" => "logout" }, token, timeout: 12) }
    end

    def snapshot(networks, limit, token, active: nil)
      return Snapshot.new([], [], false) unless networks.include?("whatsapp")
      request = { "op" => "snapshot", "limit" => limit }
      request["chat"] = identifier(active.last) if @account && active&.first(2) == ["whatsapp", @account.id]
      page = @pipe.call(request, token)
      @account = DirectAccount.for_session(@account, "whatsapp", identifier(page["account"]))
      activity = nil
      desktop_chats = {}
      voice_chats = {}
      presence_chats = {}
      muted_mentions = {}
      empty_histories = {}
      chats = rows(page).map do |row|
        id = identifier(row["id"])
        unread = row["unread"]
        raise Failure.new(:format) unless unread.is_a?(Integer) && unread >= 0
        reminder = row["marked_unread"] == true
        recover = row["can_recover_unread"] == true && row["group"] == true && !reminder && unread.positive?
        desktop_chats[id] = true if @desktop && row["desktop_chat"] == true
        presence_chats[id] = row["can_observe"] == true && row["self_chat"] != true && row["group"] != true
        join_ref = nil
        if @voice_codec && @group_join && row["group"] == true && row.key?("voice_join")
          ref = row["voice_join"]
          raise Failure.new(:format) unless ref.is_a?(String) && ref.match?(/\A[0-9a-f]{32}\z/)
          voice_chats[id] = join_ref = ref.dup.freeze
        elsif @voice_codec && row["voice_chat"] == true
          if row["group"] == true
            voice_chats[id] = :group if @group_dial
          else
            voice_chats[id] = :private
          end
        end
        if id == request["chat"] && (row["typing"] == true || row["recording"] == true)
          activity = ChatActivity.new(active, Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5,
            row["typing"] == true, row["recording"] == true)
        end
        title = contact(row["title"])
        incoming = row["preview"] && identifier(row["preview"])
        if row["mention_verified"] == true && row["notice_kind"] == "mention" && row["group"] == true &&
            row["muted"] == true && row["last_mine"] == false && incoming && unread.positive? && !reminder
          muted_mentions[id] = incoming
        end
        states = id == request["chat"] && row["states"] ? message_states(row["states"]) : nil
        revision = row["revision"].is_a?(Integer) ? row["revision"] : nil
        mine = row["last_mine"] == true ? true : (incoming || row["last_mine"] == false ? false : nil)
        chat = Chat.new(@account, id, title, timestamp(row["time"]), unread, incoming, row["muted"] == true,
          row["readonly"] == true || title.empty?, mine ? state(row["last_status"]) : nil,
          row["group"] == true, revision, states, contact(row["last_sender"]), mine,
          [true, false].include?(row["pinned"]) ? row["pinned"] : nil,
          MediaLabels.preview_text(row["preview_text"], row["preview_kind"]), NotificationPreferences.bridge_kind(row), false, reminder, nil, join_ref)
        handle = row["empty_read_token"]
        read_token = if unread.positive? && mine.nil? && handle.is_a?(String) &&
            handle.ascii_only? && handle.match?(/\A[A-Z2-7]{26}\z/)
          handle.dup.freeze
        end
        if row.key?("can_request_older") || reminder || recover || read_token
          empty_histories[id] = EmptyHistory.new(row["can_request_older"] == true, reminder, recover, chat, read_token)
        end
        chat
      end
      @activity = activity
      @desktop_chats = desktop_chats.freeze
      @voice_chats = voice_chats.freeze
      @presence_chats = presence_chats.freeze
      @muted_mentions = muted_mentions.freeze
      @empty_histories = empty_histories.freeze
      update_recovery(page)
      Snapshot.new(chats.uniq(&:key), [], page["more"] == true, reaction_events(page, chats))
    end

    # "history" only walks the bounded archive in the local bridge. "older"
    # is a separate, explicit request to the user's phone. Never use it here.
    def stored_before(chat, cursor, token)
      pages, seen = [], {}
      count = 0
      while cursor
        token.raise_if_cancelled!
        raise Failure.new(:unavailable) if seen[cursor]
        seen[cursor] = true
        page = history(chat, cursor, token)
        count += page.items.size
        # Match maxMessages in bridge/whatsapp/archive.go. A non-advancing
        # page or a moving boundary must not produce an endless search.
        raise Failure.new(:unavailable) if count > 400 || (page.cursor && page.items.empty?) ||
          page.items.any? { |item| seen[item.id] }
        pages << page.items
        cursor = page.cursor
      end
      pages.reverse.flatten(1)
    end

    def recover_unread(chat, token)
      raise Failure.new(:unavailable) unless chat.group && chat.unread.positive? && empty_history(chat)&.can_recover_unread
      @log.track(:wa_recover_unread) do
        result = @pipe.call({ "op" => "recover_unread", "chat" => identifier(chat.id) }, token, timeout: 24)
        raise Failure.new(:media_mismatch) unless result["ok"] == true
      end
    end

    def request_older(chat, token)
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      @log.track(:wa_older) do
        @pipe.call({ "op" => "older", "chat" => identifier(chat.id) }, token, timeout: 18)
      end
    end

    def send_poll(chat, question, options, token, multiple: false)
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      raise Failure.new(:readonly) unless chat.writable?
      raise Failure.new(:format) unless Poll.valid?("whatsapp", question, options, multiple)
      @log.track(:send_poll, network: :whatsapp) do
        token.raise_if_cancelled!
        result = @pipe.call({ "op" => "send_poll", "chat" => identifier(chat.id), "text" => question,
          "options" => options, "value" => multiple }, token, timeout: 50)
        raise Failure.new(:uncertain) unless result["ok"] == true
        identifier(result["id"], :uncertain)
      end
      true
    end

    def send_document(chat, document, token, caption: nil)
      raise Failure.new(:format) unless document.is_a?(Document) && document.valid?
      fields = document.upload_fields.merge(caption_fields(chat, document.media_kind, caption))
      upload(chat, token, :document, fields.merge("op" => "document"), document.bytes)
    end

    def send_voice(chat, note, token, reply_to: nil)
      raise Failure.new(:recording) unless note.is_a?(VoiceNote) && note.valid?
      fields = { "op" => "send_voice", "seconds" => note.seconds }
      fields["media_kind"] = "audio" if note.kind == :audio
      fields["reply_to"] = identifier(reply_to) if reply_to
      upload(chat, token, :send_voice, fields, note.bytes)
    end

    def download(chat, item, token)
      unless @account && @account == chat.account && item.attachment.is_a?(DownloadableMedia)
        raise Failure.new(:unavailable)
      end
      # Use the cancellable file transfer even for short videos. Restoring a
      # missing copy from the phone may exceed the inline request timeout.
      download_body(item.attachment, token, stream: VideoFile.native?(item.attachment)) do |transfer, decode|
        payload = { "op" => "download", "chat" => identifier(chat.id), "id" => identifier(item.id) }
        payload["transfer"] = transfer if transfer
        result = @pipe.call(payload, token, timeout: transfer ? AttachmentTransfer::PIPE_TIMEOUT : 50)
        with_media_response(result, item.id, token, &decode)
      end
    end

    private def upload(chat, token, stage, fields, bytes)
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      raise Failure.new(:readonly) unless chat.writable?
      @log.track(stage, network: :whatsapp) do
        token.raise_if_cancelled!
        with_upload_fields(bytes) do |body|
          payload = fields.merge(body).merge("chat" => identifier(chat.id))
          result = @pipe.call(payload, token, timeout: body["transfer"] ? AttachmentTransfer::PIPE_TIMEOUT : 50)
          identifier(result["id"], :uncertain)
        end
      end
    end

    def muted_mention?(chat)
      chat.account == @account && chat.group && chat.notice_kind == "mention" && chat.new_incoming? &&
        chat.preview && @muted_mentions&.[](chat.id) == chat.preview
    end

    def presence_available?(chat)
      chat.account == @account && !chat.group && chat.writable? && @presence_chats&.[](chat.id) == true
    end

    def verify_presence_target(chat, token)
      raise Failure.new(:unsupported) unless verify_schedule_target(chat, token)["can_observe"] == true
      true
    end

    def contact_online?(chat, token, stop: false)
      # A restored schedule can refer to a chat outside the current page.
      # The bridge validates the account and peer again before subscribing.
      raise Failure.new(:unsupported) if chat.group || !stop && (!chat.writable? || @presence_chats&.[](chat.id) == false)
      result = query(:presence, "presence", chat, token, "account" => identifier(@account.id), "value" => !stop)
      raise Failure.new(:format) unless result["ok"] == true && [true, false].include?(result["online"])
      result["online"]
    end

    def typing?(chat)
      recent_activity(chat)&.typing
    end

    def recording_voice?(chat)
      recent_activity(chat)&.recording
    end

    private def recent_activity(chat)
      state = @activity
      state if state && state.key == chat.key && Process.clock_gettime(Process::CLOCK_MONOTONIC) < state.expires
    end

    def typing(chat, token, cancel: false, recording: false)
      raise Failure.new(:readonly) if chat.readonly
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      request = { "op" => recording ? "recording" : "typing", "chat" => identifier(chat.id), "value" => !cancel }
      request["account"] = identifier(@account.id) if recording
      @pipe.call(request, token, timeout: 4)
    end

    def search_contacts(query, token)
      number = InternationalPhone.digits(query)
      raise Failure.new(:format) unless number
      result = @pipe.call({ "op" => "probe_phone", "phone" => number }, token, timeout: 15)
      id = result["recipient"]
      unless id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) && result["phone"] == number
        raise Failure.new(:unavailable)
      end
      title = contact(result["title"])
      full = "+" + number
      chat = identifier(result["chat"]).freeze if result.key?("chat")
      [Recipient.new("whatsapp", id.freeze, title.empty? ? full : title, title.empty? || title == full ? "" : full, chat)]
    end

    def start_chat(recipient, text, token)
      MessageLimits.validate!("whatsapp", text)
      begin
        result = @pipe.call({ "op" => "start_chat", "recipient" => recipient.id, "text" => text }, token, timeout: 20)
        identifier(result["id"])
        identifier(result["chat"])
      rescue Failure => e
        raise if [:denied, :busy, :readonly, :unavailable, :expired].include?(e.reason)
        raise Failure.new(:uncertain)
      end
    end

    def delete_message_scopes(chat, item, token)
      scopes = super
      return scopes unless chat.group && !item.mine && !item.deleted && scopes.include?(:me)
      fields = { "account" => identifier(chat.account.id), "id" => identifier(item.id),
        "delete_revision" => item.deletion.revision }
      result = query(:delete_message_scopes, "delete_scopes", chat, token, fields)
      unless result.is_a?(Hash) && result["ok"] == true && result["chat"] == chat.id &&
          result["can_delete_me"] == true && fields.all? { |key, value| result[key] == value }
        raise Failure.new(:unavailable)
      end
      result["can_delete_everyone"] == true ? scopes + [:everyone] : scopes
    end

    def delete_message(chat, item, scope, token)
      accepted = super
      if accepted && item.voice_seconds
        @prefetch_lock.synchronize { @prefetched.delete([chat.key, item.id, item.time]) }&.close
      end
      accepted
    end

    PREFETCH_COUNT = 3
    PREFETCH_LIFETIME = 600
    PREFETCH_BYTES = 1 << 20

    def clear_prefetched_voice
      @prefetch_lock.synchronize do
        @prefetched.each_value(&:close)
        @prefetched.clear
      end
    end

    def prefetch_voice(changes)
      expired = busy = evicted = nil
      task = @prefetch_lock.synchronize do
        expired = expire_prefetched_voice
        chat = changes.find do |row|
          row.account == @account && row.new_incoming? && !row.muted && row.notice_kind == "voice" && row.preview &&
            (Time.now - row.time).between?(-120, 1800)
        end
        next unless chat
        key = [chat.key, chat.preview, chat.time]
        next if @prefetched.key?(key)
        busy = @prefetched.any? { |_, running| !running.done? }
        next if busy
        fetch = VoiceFetch.new(timeout: 12) do |token|
          @log.track(:voice, source: :prefetch, network: "whatsapp") do
            fetch_voice_preview(chat, chat.preview, token)
          end
        end
        evicted = @prefetched.size >= PREFETCH_COUNT
        @prefetched.shift.last.close if evicted
        @prefetched[key] = fetch
      end
      report_expired_voice(expired)
      if busy
        @log.detail(:voice_prefetch, :skipped, network: :whatsapp, kind: :voice, phase: :enqueue, reason: :worker_busy)
      elsif task
        @log.detail(:voice_prefetch, :queued, network: :whatsapp, kind: :voice, phase: :enqueue, discarded: evicted)
      end
      task
    rescue EltenAPI::Tasks::Busy, Failure => error
      @log.detail(:voice_prefetch, @log.trace_error(error), network: :whatsapp, kind: :voice, phase: :enqueue,
        error: error, handled: true)
      nil
    end

    private def expire_prefetched_voice
      cutoff = Process.clock_gettime(Process::CLOCK_MONOTONIC) - PREFETCH_LIFETIME
      before = @prefetched.size
      @prefetched.delete_if do |_, task|
        next false if task.started > cutoff
        task.close
        true
      end
      before - @prefetched.size
    end

    private def report_expired_voice(count)
      return if count.zero?
      @log.detail(:voice_prefetch, :skipped, network: :whatsapp, kind: :voice, phase: :close,
        reason: :expired, count: count, discarded: true)
    end

    def voice(chat, item, token)
      raise Failure.new(:unavailable) unless @account && @account == chat.account && item.voice_seconds
      expired = nil
      task = @prefetch_lock.synchronize do
        expired = expire_prefetched_voice
        @prefetched.delete([chat.key, item.id, item.time]) unless item.mine
      end
      report_expired_voice(expired)
      bytes = prefetched_voice(task, chat, item, token) if task
      return bytes if bytes
      download_voice(item, token, "audio") do |transfer, decode|
        request = { "op" => "voice", "chat" => identifier(chat.id), "id" => identifier(item.id) }
        request["transfer"] = transfer if transfer
        result = @pipe.call(request, token, timeout: transfer ? AttachmentTransfer::PIPE_TIMEOUT : 35)
        with_media_response(result, item.id, token, &decode)
      end
    end

    private def prefetched_voice(task, chat, item, token)
      begin
        bytes = task.wait(token)
      rescue Failure, EltenAPI::Tasks::TimedOut => e
        raise if e.is_a?(Failure) && !%i[busy timeout unavailable media_missing media_network].include?(e.reason)
        token.raise_if_cancelled!
        @log.detail(:voice_prefetch, @log.trace_error(e), network: :whatsapp, kind: :voice, phase: :retry,
          cached: false, retry: true, handled: true, error: e)
        return
      end
      current = message_info(chat, item.id, token).message
      token.raise_if_cancelled!
      unless !current.mine && current.time == item.time && current.attachment == item.attachment &&
          current.voice_seconds == item.voice_seconds && current.text == item.text && !current.actions.edited
        @log.detail(:voice_prefetch, :media_mismatch, network: :whatsapp, kind: :voice, phase: :check,
          reason: :content_changed, discarded: true, retry: false)
        raise Failure.new(:media_mismatch)
      end
      @log.detail(:voice_prefetch, :ok, network: :whatsapp, kind: :voice, phase: :take, cached: true)
      accepted = true
      bytes
    ensure
      Secrets.erase(bytes) unless accepted
    end

    private def fetch_voice_preview(chat, id, token)
      request = { "op" => "voice", "chat" => identifier(chat.id), "id" => identifier(id), "value" => true }
      result = @pipe.call(request, token, timeout: 10)
      with_media_response(result, id, token) do |frame|
        raise Failure.new(:media_mismatch) unless frame["time"] == chat.time.to_i
        audio = frame["audio"]
        raise Failure.new(:format) unless audio.is_a?(String) && audio.bytesize <= ((PREFETCH_BYTES + 2) / 3) * 4
        bytes = DownloadedFile.decode_bytes(audio)
        if bytes.bytesize > PREFETCH_BYTES || !DownloadedFile.ogg_opus?(bytes)
          Secrets.erase(bytes)
          raise Failure.new(:format)
        end
        bytes
      end
    end

    def read(chat, id, token)
      query(:receipt, "read", chat, token, "id" => identifier(id))
    end

    def read_empty(chat, expected, token)
      raise Failure.new(:unavailable) unless current_empty_read?(chat, expected)
      query(:receipt, "read_empty", chat, token, "id" => expected.read_token)
    end

    def voice_played(chat, message, token)
      raise Failure.new(:unavailable) if message.mine || message.deleted || !message.voice_seconds
      result = query(:receipt, "played", chat, token, "account" => identifier(chat.account.id), "id" => identifier(message.id))
      result["sent"] == true
    end

    def read_message(chat, message, token)
      fields = { "id" => identifier(message.id) }
      partial = nil
      loop do
        token.raise_if_cancelled!
        result = query(:receipt, "read_message", chat, token, fields)
        count = result["unread"]
        raise Failure.new(:format) unless count.is_a?(Integer) && count >= 0
        return count unless result["sync_failed"] == true

        # A receipt is already confirmed. Only the original conversation
        # marker may be retried, once, and only if the bridge still has it.
        retry_marker = !partial && result["retry_marker"] == true
        @log.detail(:read_sync, :sync_failed, network: "whatsapp", reason: :sync_failed,
          remaining: count, retry: retry_marker, changed: result["changed"] == true)
        return PartialRead.new(count) unless retry_marker
        partial = PartialRead.new(count)
        fields = fields.merge("value" => true)
      end
    rescue Failure
      raise unless partial
      partial
    end

    def unread(chat, token)
      query(:receipt, "unread", chat, token)
      chat.with(unread: [chat.unread, 1].max, reminder: true)
    end

    def set_network_pin(chat, value, token)
      unless [true, false].include?(value) && chat.network_pin == !value
        raise Failure.new(:unavailable)
      end
      query(:pin, "pin", chat, token, "value" => value)
      chat.with(network_pin: value)
    end

    private

    def update_recovery(page)
      state = page["recovery"]
      state = nil unless RECOVERY_RESULTS.key?(state)
      if state != @recovery
        @log.record(:wa_recovery, RECOVERY_RESULTS.fetch(state, :ok))
        @recovery = state
      end
      failed = page["cache_error"] == true
      if failed != @cache_error
        @log.record(:wa_cache, failed ? :cache_error : :ok)
        @cache_error = failed
      end
    end

    def chat_request(payload, token, _step)
      return @pipe.call(payload, token, timeout: 9) if payload["op"] == "presence"
      return @pipe.call(payload, token, timeout: 18) if payload["op"] == "delete"
      %w[forward album].include?(payload["op"]) ? @pipe.call(payload, token, timeout: AttachmentTransfer::PIPE_TIMEOUT) : @pipe.call(payload, token)
    end
  end
end
