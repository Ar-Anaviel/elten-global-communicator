module Communicator
  class Messenger
    include BridgeMessages
    include SpokenDuration
    attr_reader :needs_pin, :account

    def self.profile
      raise Failure.new(:unavailable) unless Session.logged? && !Session.name.to_s.empty?
      Digest::SHA256.hexdigest("egc/messenger/profile/" + Session.name.to_s.downcase)
    end

    def self.saved?(host)
      return false unless Session.logged? && !Session.name.to_s.empty? && host.respond_to?(:data_path)
      SessionFiles.new(host, "Messenger", profile).saved?
    end

    def initialize(pipe, diagnostics)
      @pipe, @log = pipe, diagnostics
    end

    CLOSING_STAGE = :ms_closing

    def forget(profile, token)
      MessengerProbe.new(@pipe, @log).check(token)
      @log.track(:ms_forget) { @pipe.call({ "op" => "forget", "profile" => profile }, token) }
    end

    def start(profile, saved, token)
      @call_thread = @voice_codec = @voice_chats = @poll_chats = @group_dial = nil
      probe = MessengerProbe.new(@pipe, @log)
      probe.check(token)
      @call_thread = probe.call_thread
      @voice_codec = probe.voice_codec
      @group_dial = probe.group_dial
      @log.track(saved ? :ms_resume : :ms_login) do
        op = saved ? "resume" : "start"
        result = @pipe.call({ "op" => op, "profile" => profile }, token, timeout: 55)
        raise Failure.new(:format) unless result["step"] == (saved ? "ready" : "credentials")
        result
      end
    rescue Failure => e
      raise unless e.reason == :browser_required
      @log.detail(:auth_browser, :pending, network: :messenger, auth_field: :browser, restored: saved,
        phase: :response, handled: true, error: e)
      { "step" => "browser" }
    end

    def advance(step, value, token)
      field = { "credentials" => :credentials, "method" => :method, "code" => :code, "device" => :device }.fetch(step["step"], :method)
      request = case step["step"]
      when "credentials"
        raise Failure.new(:format) unless value.is_a?(Hash) && value.keys.sort == %w[password username]
        { "op" => "credentials", "username" => value["username"], "password" => value["password"] }
      when "method"
        raise Failure.new(:format) unless Array(step["methods"]).include?(value)
        { "op" => "method", "method" => value }
      when "code"
        raise Failure.new(:invalid_code) unless value.is_a?(String) && value.match?(/\A[0-9]{4,10}\z/)
        { "op" => "code", "code" => value }
      when "device"
        raise Failure.new(:format) unless value == :check
        { "op" => "poll" }
      else raise Failure.new(:unsupported)
      end
      @log.detail(:auth_submit, :start, network: "messenger", auth_field: field, phase: :before)
      @log.track(step["step"] == "credentials" ? :ms_login : :ms_confirm) do |entry|
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 24
        result = nil
        loop do
          result = @pipe.call(request, token, timeout: 55)
          break unless request["op"] == "poll" && result["step"] == "device" &&
            result["number"] == step["number"] && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          sleep(0.25)
        end
        raise Failure.new(:unsupported) unless %w[ready device method code browser].include?(result["step"])
        if result["retry"] == true
          unless step["step"] == "code" && result["step"] == "code" && step["channel"] == result["channel"]
            raise Failure.new(:format)
          end
          entry.result = :invalid_code
        end
        result
      end
    rescue Failure => e
      unless request
        @log.detail(:auth_validation, e.reason, network: "messenger", auth_field: field, phase: :before,
          auth_issue: e.reason == :unsupported ? :unsupported_method : :invalid_format)
      end
      raise unless e.reason == :browser_required
      @log.detail(:auth_browser, :pending, network: :messenger, auth_field: field, phase: :response,
        handled: true, error: e)
      { "step" => "browser" }
    end

    def restore_history(pin, token)
      unless pin.is_a?(String) && pin.match?(/\A\d{6}\z/)
        @log.detail(:auth_validation, :history_pin, network: "messenger", auth_field: :pin,
          auth_issue: :invalid_format, phase: :before)
        raise Failure.new(:history_pin)
      end
      @log.track(:ms_restore) do
        result = @pipe.call({ "op" => "restore_history", "account" => @account.id, "pin" => pin }, token, timeout: 50)
        raise HistoryFailure.new(:history_failed, nil) unless result["restored"] == true
        @needs_pin = false
      end
    end

    def snapshot(networks, limit, token, active: nil)
      return Snapshot.new([], [], false) unless networks.include?("messenger")
      request = { "op" => "snapshot", "limit" => limit }
      if @account && active&.first(2) == ["messenger", @account.id]
        request.merge!("account" => @account.id, "chat" => identifier(active.last))
      end
      fetch = proc { @pipe.call(request, token) }
      page = @account ? fetch.call : @log.track(:ms_sync, &fetch)
      owner = identifier(page["account"])
      @account = DirectAccount.for_session(@account, "messenger", owner)
      @needs_pin = page["needs_pin"] == true
      encryption, voice_chats, poll_chats = {}, {}, {}
      chats = rows(page).map do |r|
        id = identifier(r["id"])
        title = contact(r["title"])
        mine = [true, false].include?(r["last_mine"]) ? r["last_mine"] : nil
        count = r["unread"]
        raise Failure.new(:format) unless count.is_a?(Integer) && count >= 0
        encryption[id] = r["e2ee"] if [true, false].include?(r["e2ee"])
        # Duplicate IDs, unknown protection and missing membership all fail closed.
        poll_chats[id] = !poll_chats.key?(id) && r["poll_chat"] == true && r["group"] == true &&
          id != owner && !title.empty? && r["readonly"] != true && r["e2ee"] == false
        if @voice_codec || @call_thread
          # Keep a negative entry for ambiguous rows so the invitation
          # fallback for callers outside this page cannot override it.
          voice_chats[id] = if !voice_chats.key?(id) && r["e2ee"] == true && id != owner && !title.empty? && r["readonly"] != true
            if r["group"] == true
              :group
            elsif r["group"] == false
              r["voice_chat"] == true ? :private : :browser
            end
          end
        end
        ref = r["voice_group_id"]
        if @group_dial && voice_chats[id] == :group && r["voice_chat"] == true &&
            ref.is_a?(String) && ref.match?(/\A[0-9a-f]{64}\z/)
          voice_chats[id] = ref.freeze
        else
          ref = nil
        end
        removed = if id == request["chat"] && r["removed_messages"].is_a?(Array)
          r["removed_messages"].filter_map do |entry|
            message(entry) if entry.is_a?(Hash) && entry["deleted"] == true
          end.to_h { |entry| [entry.id, entry] }
        end
        Chat.new(account: @account, id: id, title: title, time: timestamp(r["time"]), unread: count,
          preview: r["preview"] && identifier(r["preview"]), muted: r["muted"] == true,
          readonly: r["readonly"] == true || title.empty?, last_status: mine ? state(r["last_status"]) : nil,
          group: r["group"] == true, revision: nil, states: removed, last_sender: contact(r["last_sender"]),
          last_mine: mine, network_pin: nil, preview_text: chat_preview(r), notice_kind: chat_notice(r), group_call_ref: ref)
      end
      @encryption = encryption.freeze
      @voice_chats = voice_chats.freeze
      @poll_chats = poll_chats.freeze
      Snapshot.new(chats.uniq(&:key), [], page["more"] == true, reaction_events(page, chats))
    end

    def end_to_end(chat)
      @encryption&.fetch(chat.id, nil) if chat.account == @account
    end

    def poll_supported?(chat)
      chat.group && chat.writable? && end_to_end(chat) == false && @poll_chats&.fetch(chat.id, false) == true
    end

    def send_poll(chat, question, options, token, multiple: true)
      raise Failure.new(:unavailable) unless poll_supported?(chat)
      raise Failure.new(:format) unless Poll.valid?("messenger", question, options, multiple)
      query(:send_poll, "send_poll", chat, token, "text" => question, "options" => options)
      true
    end

    def close
      @call_thread = @poll_chats = nil
      super
    end

    def voice_available?(chat, invitation)
      voice_target?(chat, invitation) && CallAudio.available?
    end

    def voice_target?(chat, invitation)
      return false unless @voice_codec
      return false if invitation && !invitation.voice_offer?
      call_target?(chat, invitation, native: true)
    end

    def reject_voice(chat, invitation, token)
      raise Failure.new(:unavailable) unless invitation&.rejectable && voice_target?(chat, invitation)
      ticket = SecureRandom.hex(16)
      request = { "op" => "voice_call", "action" => "decline", "ticket" => ticket,
        "account" => @account.id, "chat" => invitation.chat, "id" => invitation.id }
      result = @pipe.call(request, token, timeout: 8)
      unless result["ticket"] == ticket && result["state"] == "declined" && !result.key?("audio")
        Secrets.erase(result["audio"])
        raise Failure.new(:format)
      end
      true
    end

    def voice_stream(output)
      raise Failure.new(:unsupported) unless @voice_codec && @account
      VoiceStream.new(@pipe, @account, output: output, diagnostics: @log, verify: method(:voice_target?))
    end

    def call_handoff?(chat, invitation)
      return false unless @call_thread
      call_target?(chat, invitation, native: false)
    end

    def call_handoff(chat, invitation, token)
      raise Failure.new(:unavailable) unless call_handoff?(chat, invitation)
      id = identifier(invitation ? invitation.chat : chat.id)
      request = { "op" => "call_thread", "account" => @account.id, "chat" => id }
      request["id"] = invitation.id if invitation
      reply = @pipe.call(request, token)
      path = reply["thread_path"]
      if !call_handoff?(chat, invitation) || reply["account"] != @account.id || reply["chat"] != id ||
          reply["group"] != (invitation || chat).group ||
          !CallHistory.messenger_path?(path) || (invitation&.path && invitation.path != path)
        raise Failure.new(:unavailable)
      end
      path
    end

    def search_contacts(query, token)
      raise Failure.new(:unavailable) unless @account
      raise Failure.new(:format) unless query.is_a?(String) && query.size <= 120 && !query.match?(/[[:cntrl:]]/)
      result = @pipe.call({ "op" => "contacts", "account" => @account.id, "query" => query.strip }, token, timeout: 18)
      items = rows(result)
      raise Failure.new(:format) if items.size > 30
      seen = {}
      items.map do |row|
        id = row["recipient"]
        title = contact(row["title"])
        detail = contact(row["detail"])
        unless id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) && !seen[id] && row["title"].is_a?(String) &&
            !title.empty? && (row["detail"].nil? || row["detail"].is_a?(String))
          raise Failure.new(:format)
        end
        seen[id] = true
        chat = identifier(row["chat"]).freeze if row.key?("chat")
        chat = :unavailable if row["chat_unavailable"]
        Recipient.new("messenger".freeze, id.freeze, title.freeze, detail.freeze, chat)
      end
    end

    def start_chat(recipient, text, token)
      raise Failure.new(:unavailable) unless @account && recipient.network == "messenger"
      MessageLimits.validate!("messenger", text)
      begin
        result = @pipe.call({ "op" => "start_chat", "account" => @account.id, "recipient" => recipient.id,
          "text" => text }, token, timeout: 50)
        identifier(result["chat"])
      rescue Failure => e
        raise if [:denied, :busy, :send_wait, :readonly, :unavailable, :expired, :unsupported, :encryption].include?(e.reason)
        @log.detail(:send_result, :uncertain, network: :messenger, action: :new_chat,
          phase: :response, reason: e.reason, handled: true, retry: false, error: e)
        raise Failure.new(:uncertain)
      end
    end

    def recent_history(chat, token, opening:)
      flag = opening ? "opening" : "refresh"
      page = query(:ms_recent, "history", chat, token, "cursor" => nil, flag => true)
      [history_page(page, nil), recent_result(page)]
    end

    def send_document(chat, document, token, caption: nil)
      raise Failure.new(:format) unless document.is_a?(Document) && document.valid?
      fields = document.upload_fields.merge(caption_fields(chat, document.media_kind, caption))
      result = with_upload_fields(document.bytes) do |body|
        query(:document, "document", chat, token, body.merge(fields))
      end
      caption_warning(result, caption) || result
    end

    private def caption_warning(result, caption)
      return if caption.to_s.empty? || result["ok"] != true
      case result["caption_status"]
      when "omitted" then :caption_omitted
      when "unconfirmed" then :caption_unconfirmed
      end
    end

    def send_voice(chat, note, token, reply_to: nil)
      raise Failure.new(:unsupported) if reply_to
      raise Failure.new(:recording) unless note.is_a?(VoiceNote) && note.valid?
      with_upload_fields(note.bytes) do |fields|
        fields["media_kind"] = "audio" if note.kind == :audio
        query(:send_voice, "send_voice", chat, token, fields).fetch("id")
      end
    end

    def download(chat, item, token, part: nil)
      if item.attachment.is_a?(MediaGroup)
        raise Failure.new(:unavailable) unless item.attachment.parts.include?(part) && part.media.is_a?(DownloadableMedia)
      elsif part
        raise Failure.new(:unavailable)
      end
      selected = part ? part.media : item.attachment
      raise Failure.new(:unavailable) unless selected.is_a?(DownloadableMedia)
      download_body(selected, token, preserve_name: true) do |transfer, decode|
        media(chat, item, token, part: part, transfer: transfer, &decode)
      end
    end

    def voice(chat, item, token)
      raise Failure.new(:unavailable) unless item.voice_seconds
      download_voice(item, token, "data") do |transfer, decode|
        media(chat, item, token, transfer: transfer, &decode)
      end
    end

    def read(chat, id, token)
      query(:receipt, "read", chat, token, "id" => id)
    end

    def read_message(chat, item, token)
      result = query(:receipt, "read", chat, token, "id" => identifier(item.id), "single" => true)
      count = result["unread"]
      raise Failure.new(:format) unless count.is_a?(Integer) && count >= 0
      count
    end

    private

    def call_target?(chat, invitation, native:)
      targets = @voice_chats
      return false unless @account && targets
      if invitation
        return false unless invitation.chat_key && invitation.belongs_to?(@account) &&
          invitation.incoming? && !invitation.outgoing && !(invitation.group && invitation.rejectable) &&
          invitation.id.is_a?(String) && invitation.id.match?(/\A[0-9a-f]{64}\z/)
        peer = invitation.chat
        unless chat
          return false if native && invitation.group && invitation.name.to_s.empty?
          return peer.is_a?(String) && peer.match?(/\A[1-9][0-9]{0,18}\z/) && peer.to_i < (1 << 63) &&
            peer != @account.id && !targets.key?(peer)
        end
        return false unless peer == chat.id && invitation.group == chat.group
      end
      return false unless chat && chat.account == @account && chat.writable?
      case targets[chat.id]
      when :group then chat.group && (!native || !invitation.nil?)
      when String then chat.group && (!native || !invitation.nil? || targets[chat.id] == chat.group_call_ref)
      when :private then !chat.group
      when :browser then !native && !chat.group
      else false
      end
    end

    def call_summary(card, mine)
      return unless card.is_a?(Hash) && [true, false].include?(card["video"])
      return CallLabels.missed(card["video"], mine) if card["state"] == "missed"
      return unless card["state"] == "ended"
      type = card["video"] ? Language.text("Video call") : Language.text("Voice call")
      seconds = card["duration"]
      length = if seconds.is_a?(Integer) && seconds.between?(1, 86_400)
        spoken_time(seconds)
      elsif card["duration_text"].is_a?(String)
        label = card["duration_text"]
        label if label.match?(/\A[\p{N}\p{L}\p{M}\p{Zs}:.,]{1,60}\z/) && label.match?(/\p{N}/)
      end
      [type, length].compact.join(". ")
    end

    def message(row)
      return super unless row.is_a?(Hash) && (summary = call_summary(row["call"], row["mine"] == true))
      super(row.merge("text" => [row["text"].to_s, summary].reject(&:empty?).uniq.join("\n")))
    end

    def chat_notice(row)
      card = row["call"]
      return NotificationPreferences.bridge_kind(row) unless card.is_a?(Hash)
      return "missed" if row["e2ee"] == false && card["state"] == "missed" && row["last_mine"] == false
      "silent"
    end

    def chat_preview(row)
      summary = call_summary(row["call"], row["last_mine"] == true)
      return summary if summary
      count = row["preview_count"]
      if row["preview_kind"] == "photo" && count.is_a?(Integer) && count.between?(2, 0xffff_ffff)
        [MediaLabels.preview_text(row["preview_text"]), MediaLabels.photo_count(count)].compact.join(". ")
      else
        MediaLabels.preview_text(row["preview_text"], row["preview_kind"])
      end
    end

    def media(chat, item, token, part: nil, transfer: nil, &block)
      fields = { "id" => identifier(item.id) }
      fields["transfer"] = transfer if transfer
      fields["attachment_token"] = part.token if part
      result = query(:download, "media", chat, token, fields)
      with_media_response(result, item.id, token, part: part, &block)
    end

    def recent_result(page)
      return :ms_pin if page["recent_status"] == "pin"
      return :ms_cached if page["recent_failed"] == true
      case page["recent_status"]
      when "fresh" then :ms_fresh
      when "cached" then :ms_cached
      else :ms_local
      end
    end

    def chat_request(payload, token, step)
      payload["account"] = @account.id
      large = payload["transfer"] || %w[forward album].include?(payload["op"])
      data = @pipe.call(payload, token, timeout: large ? AttachmentTransfer::PIPE_TIMEOUT : 50)
      identifier(data["id"], :uncertain) if payload["op"] == "send_voice"
      if payload["op"] == "send_poll" &&
          !(data["ok"] == true && data["account"] == @account.id && data["chat"] == payload["chat"])
        raise Failure.new(:uncertain)
      end
      if payload["op"] == "history" && !payload["cursor"]
        step.result = recent_result(data)
        if !payload["opening"] && !payload["refresh"] && %i[ms_fresh ms_cached].include?(step.result)
          @log.record(:ms_recent, step.result)
        end
      end
      data
    end
  end
end
