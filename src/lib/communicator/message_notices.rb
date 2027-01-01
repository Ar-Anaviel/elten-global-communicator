module Communicator
  module MessageNotices
    attr_reader :previews

    def self.quiet?(kind)
      EltenAPI::UI.notifications_muted? || (NotificationPreferences::CALLS.include?(kind) && EltenAPI::UI.calls_muted?)
    end

    # A notification can outlive the background poll and be opened or revoked
    # much later. Keep its technical context, never the action token, in the log.
    def self.trace(log, point, result, context: nil, network: nil, kind: nil, **fields, &capture)
      return unless log
      category = DiagnosticTrace::ENUMS[:notice_kind].find { |item| item.to_s == kind }
      log.detail(point, result, network: network, context: context, notice_kind: category, surface: :notification,
        location: caller_locations(1, 1).first, **fields, &capture)
    end

    def self.post_local(host, body, kind, quiet: false, log: nil, context: nil, network: nil,
        preview: nil, grouped: nil, **options, &capture)
      dnd = quiet?(kind)
      quiet ||= dnd
      options[:sound] = nil if quiet
      fields = { network: network, context: context, kind: kind, dnd: !!dnd, quiet: !!quiet,
        sound: !!options[:sound], preview: preview, grouped: grouped }
      handle = host.notify_local(body, **options)
      # Keep the entry actionable in Elten's local notification window. Mute
      # presentation at creation, including calls-only DND and deferred dispatch.
      handle&.presentation&.suppress_default! if quiet
      trace(log, :notice_post, handle ? :ok : :unconfirmed, **fields, ready: !!handle, &capture)
      handle
    rescue StandardError => e
      trace(log, :notice_post, log.trace_error(e), **(fields || {}), error: e, ready: !!handle) if log
      raise
    end

    def self.revoke_local(handle, context: nil, kind: nil, reason: nil)
      revoked = handle&.revoke
      # Elten keeps revoked notifications actionable in local history until expiry.
      if defined?(::Programs::LocalNotification) && handle.is_a?(::Programs::LocalNotification) &&
          defined?(::Programs::LocalNotifications) && ::Programs::LocalNotifications.respond_to?(:limit_lifetime)
        ::Programs::LocalNotifications.limit_lifetime(handle, 0.001)
      end
      # Elten returns false when the handle is no longer registered, and
      # true both on removal from the queue and on a repeated revocation.
      result = if !handle || revoked == false then :skipped
      elsif revoked.nil? then :unconfirmed
      else :ok
      end
      trace(context&.log, :notice_revoke, result, context: context, kind: kind, reason: reason,
        ready: !!handle, accepted: !!revoked)
    rescue StandardError => e
      trace(context.log, :notice_revoke, context.log.trace_error(e), context: context, kind: kind, error: e) if context
      raise
    end

    Notice = Data.define(:handle, :token, :target, :expires, :kind, :context) do
      def revoke(reason: nil) = MessageNotices.revoke_local(handle, context: context, kind: kind, reason: reason)
      def inspect = "#<Notice>"
    end

    def notification_target(action, handle = nil, &capture)
      check_session
      if action.is_a?(Array) && action.size == 2 && action.first == "connection" && action.last.is_a?(String)
        return connection_notice_target(action.last, handle, &capture)
      end
      return notice_target(nil, :no_session) unless connected?
      return notice_target(nil, :format) unless action.is_a?(Array) && action.size == 2 && action.last.is_a?(String)
      if action.first == "call"
        call = @calls.find(action.last)
        return notice_target(nil, :no_target) unless call
        reason = call_alert_block(call) || @call_alerts.notice_block(call, handle)
        return notice_target(action, reason, call.diagnostic_context, call.alert_kind, &capture)
      end
      return notice_target(nil, :format) unless action.first == "notice"
      notice = (@notices.values + @reaction_notices.values).find { |entry| entry.token == action.last }
      return notice_target(nil, :no_target) unless notice
      reason = if handle && !notice.handle.equal?(handle)
        :stale_handle
      elsif notice.expires <= monotonic
        :expired
      end
      notice_target(notice.target, reason, notice.context, notice.kind, &capture)
    end

    def notify_chat?(chat, kind = @notifications.message_kind(chat))
      !notice_block(chat, kind)
    end

    def reaction_kind(chat)
      chat.group ? "group_reaction" : "reaction"
    end

    def notified_in_background?(id)
      @background_preview == id
    end

    def message_announcement(chat, message)
      return notice_text(chat, @notifications.message_kind(chat)) if chat.unread > 1
      if !@previews.include?(chat.account.network) && @notifications.message_kind(chat) == "missed"
        return Language.text("Missed call.")
      end
      return Language.text("New message.") unless @previews.include?(chat.account.network)
      # TDLib and Beeper apply privacy flags when creating the chat snapshot.
      # Never rebuild a hidden preview from history.
      if preview_from_snapshot?(chat)
        return Language.text("New message.") unless chat.preview == message.id && chat.preview_text
        return notice_body(chat, chat.last_sender, chat.preview_text)
      end
      media = message.attachment
      kind = message.voice_seconds ? "voice" : (media.kind if media.is_a?(MediaInfo))
      body = MediaLabels.preview_text(message.text, kind)
      body = [body, MediaLabels.group_label(media)].compact.join(". ") if media.is_a?(MediaGroup)
      body ||= Language.text("New message.")
      notice_body(chat, message.sender, body)
    end

    def take_reaction_announcement(key)
      return unless key == @active
      text, @active_reaction = @active_reaction, nil
      return if EltenAPI::UI.notifications_muted?
      chat = @inbox.chats[key]
      return unless text && chat && notify_chat?(chat, reaction_kind(chat))
      @previews.include?(key.first) ? text : Language.text("Reaction to your message.")
    end

    private

    def notice_target(target, reason, context = nil, kind = nil)
      # A new click after clearing diagnostics starts a new trace.
      context = nil unless @diagnostics.active_context?(context)
      MessageNotices.trace(@diagnostics, :notice_target, reason ? :skipped : :ok, trigger: :click,
        context: context, kind: kind, reason: reason) do |clicked|
        yield clicked if block_given? && !reason
      end
      target unless reason
    end

    def notice_block(chat, kind)
      if chat.muted
        client = thread_source(chat.key) if @wa_muted_mentions && kind == "mention" && chat.account.network == "whatsapp"
        return :muted unless client.is_a?(WhatsApp)
        return :unverified_mention unless client.muted_mention?(chat)
      end
      return :disabled unless @notifications.allow?(chat.account.network, kind)
      return :hidden if @inbox.hidden?(chat.key)
      :silent if chat.notice_silent && !%w[typing reaction group_reaction].include?(kind)
    end

    def skip_notice(chat, kind, reason)
      MessageNotices.trace(@diagnostics, :notice_decision, :skipped, network: chat&.account&.network,
        kind: kind, reason: reason, active: chat && @active == chat.key, muted: chat && !!chat.muted)
    end

    def preview_from_snapshot?(chat)
      chat.account.network == "telegram" || thread_source(chat.key).is_a?(Beeper)
    end

    def notice_body(chat, sender, text)
      name = Communicator.label(sender)
      name = chat.title if name.empty? && !chat.group
      name = Language.text("Unknown sender") if name.empty?
      [name, (chat.title if chat.group && !chat.title.empty? && chat.title != name), text].compact.join(", ")
    end

    def reaction_body(chat, event)
      return Language.text("Reaction to your message.") unless @previews.include?(chat.account.network)
      # A reaction can refer to an older message whose edits or withdrawal
      # are not reflected in the latest chat preview. Open it by ID instead.
      return Language.text("Reaction to your message.") if chat.account.network == "telegram" && !event.text
      text = Language.text("Reaction to your message. %{reaction}.") % { reaction: Reactions.name(event.emoji) }
      notice_body(chat, event.name, text)
    end

    def post_notice(chat, body, target, kind, quiet: false)
      # Only an ephemeral handle goes to Elten. Account, chat and message IDs stay here.
      token = SecureRandom.hex(16)
      context = nil
      handle = MessageNotices.post_local(@host, body, kind, quiet: quiet, title: NETWORKS.fetch(chat.account.network),
        log: @diagnostics, network: chat.account.network, grouped: target == :inbox, preview: @previews.include?(chat.account.network),
        sound: @sounds.notification(chat.account.network, group: chat.group, kind: kind),
        action: ["notice", token], expires_in: 300) { |issued| context = issued }
      Notice.new(handle, token, target, monotonic + 300, kind, context)
    end

    def expire_notices
      return if @notices.empty? && @reaction_notices.empty? && !@active_reaction
      @active_reaction = nil if EltenAPI::UI.notifications_muted?
      now = monotonic
      expired = nil
      [@notices, @reaction_notices].each do |entries|
        entries.delete_if do |_, notice|
          next false if notice.expires > now
          (expired ||= {})[notice.object_id] = notice
        end
      end
      expired&.each_value do |notice|
        MessageNotices.trace(@diagnostics, :notice_revoke, :stopped, kind: notice.kind, context: notice.context,
          reason: :expired, trigger: :timer)
      end
    end

    # Keep only message boundaries across a short transport interruption.
    # A fresh login, another account or the first sync is never a backlog.
    def remember_notice_boundaries(networks, reason)
      networks.each do |network|
        @notice_polls.delete(network)
        @resume_markers.delete(network)
        next unless reason == :offline
        rows = @inbox.known_chats.values.select { |chat| chat.account.network == network }
        @resume_markers[network] = rows.to_h { |chat| [chat.key, [chat.preview, chat.time]] } unless rows.empty?
      end
    end

    def resumed_notices(changes, interrupted, result, held_beeper)
      now = Time.now.to_f
      resumed = interrupted - result.errors.map(&:first)
      result.chats.group_by { |chat| chat.account.network }.each do |network, rows|
        next if held_beeper && @source.via_beeper.include?(network)
        next if result.errors.assoc(network)
        last = @notice_polls[network]
        @notice_polls[network] = now
        # Wall clock includes system sleep, unlike monotonic time on some hosts.
        resumed << network if last && now - last >= 60
        boundaries = @resume_markers.delete(network)
        next unless boundaries
        resumed << network
        latest = {}
        boundaries.each do |key, (_, time)|
          latest[key[1]] = time unless latest[key[1]] && latest[key[1]] >= time
        end
        rows.each do |chat|
          next unless chat.new_incoming? && chat.preview && (cutoff = latest[chat.account.id])
          past = boundaries[chat.key]
          next unless (past ? past.first != chat.preview && chat.time >= past.last : chat.time > cutoff)
          changes << chat unless changes.include?(chat)
        end
      end
      resumed
    end

    def notice_text(chat, kind)
      full = @previews.include?(chat.account.network) && (!preview_from_snapshot?(chat) || chat.preview_text)
      if chat.unread > 1 && kind != "missed"
        count = Language.text("Unread messages. %{count}.") % { count: chat.unread }
        return full && !chat.title.empty? ? [chat.title, count].join(", ") : count
      end
      return notice_body(chat, chat.last_sender, MediaLabels.preview_text(chat.preview_text) || Language.text("New message.")) if full
      kind == "missed" ? Language.text("Missed call.") : Language.text("New message.")
    end

    def update_notices(changes, events, previous, resumed = [])
      if @active_reaction
        current = @inbox.chats[@active]
        @active_reaction = nil unless current&.same_thread?(previous[@active]) && notify_chat?(current, reaction_kind(current))
      end
      notice_keys.each do |key|
        chat = @inbox.chats[key]
        if !chat || !chat.same_thread?(previous[key])
          revoke(key, reason: chat ? :wrong_thread : :no_target)
        else
          if (blocked = notice_block(chat, reaction_kind(chat)))
            @reaction_notices.delete(key)&.revoke(reason: blocked)
          end
          reason = notice_block(chat, @notifications.message_kind(chat))
          reason ||= :own_message if chat.last_mine
          reason ||= :reminder if chat.reminder
          reason ||= :read unless chat.new_incoming?
          reason = :stale_preview if !reason && stale_preview?(chat, previous.fetch(key))
          if reason
            withdraw_notice(key, reason: reason)
          elsif @notices[key]&.target == key && chat.unread != previous[key].unread
            # A read on another device must not repeat the alert.
            withdraw_notice(key, reason: :read)
            kind = @notifications.message_kind(chat)
            @notices[key] = post_notice(chat, notice_text(chat, kind), key, kind, quiet: true)
          end
        end
      end
      return unless connected?
      pending = changes.select do |chat|
        withdraw_notice(chat.key, reason: :replaced_request)
        kind = @notifications.message_kind(chat)
        reason = notice_block(chat, kind)
        skip_notice(chat, kind, reason) if reason
        !reason
      end
      pending.group_by { |chat| chat.account.network }.each do |network, rows|
        if resumed.include?(network)
          messages = rows.reject { |chat| @notifications.message_kind(chat) == "missed" }
          if messages.sum(&:unread) > 1
            first = messages.first
            summary = post_notice(first, Language.text("You have new messages."), :inbox, @notifications.message_kind(first))
            messages.each do |chat|
              @background_preview = chat.preview if @active == chat.key
              @notices[chat.key] = summary
            end
            rows -= messages
          end
        end
        rows.each do |chat|
          kind = @notifications.message_kind(chat)
          # A poll can finish before the conversation timer runs again.
          # Only one of the thread and the notification should speak.
          if @active == chat.key
            if Communicator.foreground? && !MessageNotices.quiet?(kind)
              skip_notice(chat, kind, :foreground)
              next
            end
            @background_preview = chat.preview
          end
          @notices[chat.key] = post_notice(chat, notice_text(chat, kind), chat.key, kind)
        end
      end
      events.select(&:mine).group_by(&:key).each do |key, reactions|
        chat = @inbox.chats[key]
        kind = chat ? reaction_kind(chat) : "reaction"
        reason = chat&.same_thread?(previous[key]) ? notice_block(chat, kind) : (chat ? :wrong_thread : :no_target)
        if reason
          skip_notice(chat, kind, reason)
          next
        end
        event = reactions.last
        body = reaction_body(chat, event)
        if reactions.size > 1 && @previews.include?(key.first)
          body += Language.text(" Other reactions. %{count}.") % { count: reactions.size - 1 }
        end
        if @active == key && Communicator.foreground? && !MessageNotices.quiet?(kind)
          skip_notice(chat, kind, :foreground)
          @active_reaction = body
        else
          @reaction_notices.delete(key)&.revoke(reason: :replaced_request)
          @reaction_notices[key] = post_notice(chat, body, ["reaction", key, event.id], kind)
        end
      end
    end

    def stale_preview?(chat, previous)
      chat.preview != previous.preview || chat.preview_text != previous.preview_text ||
        chat.last_sender != previous.last_sender || chat.last_mine != previous.last_mine
    end

    def notice_keys
      @notices.keys | @reaction_notices.keys
    end

    def withdraw_notice(key, reason: nil)
      entry = @notices.delete(key)
      return if !entry || (entry.target == :inbox && @notices.value?(entry))
      entry.revoke(reason: reason)
    end

    def revoke(key, reason: nil)
      @active_reaction = nil if key == @active
      withdraw_notice(key, reason: reason)
      @reaction_notices.delete(key)&.revoke(reason: reason)
    end

    def revoke_all
      @active_reaction = nil
      notice_keys.each { |key| revoke(key) }
    end
  end
end
