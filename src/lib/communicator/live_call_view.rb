module Communicator
  class LiveCallView
    include FormChoices
    include MessageCopy
    include MessageLinks
    include MessageAuthors
    include SpokenDuration

    def initialize(view, hub)
      @view, @hub = view, hub
    end

    def run(chat, invitation: nil)
      @ending = @chat = @history = @input = @loading = @loaded = @retry_at = nil
      @history_busy = @history_started = nil
      @name = chat&.title.to_s
      @name = invitation.name if @name.empty? && invitation
      @name = Language.text("Unknown caller") if @name.empty?
      @chat = chat if chat && (!invitation || chat.id == invitation.chat) &&
        chat.same_thread?(@hub.inbox.chats[chat.key])
      @network = invitation&.network || chat.account.network
      source = @hub.live_source(@network)
      unless LiveSession.elten_audio?(source)
        call_refused(invitation, :unavailable, source ? :unsupported : :no_source)
        raise Failure.new(:unavailable)
      end
      @preferences = CallPreferences.resolve(@hub.call_preferences, diagnostics: @hub.diagnostics,
        network: @network, context: invitation&.diagnostic_context || Diagnostics.current)
      if invitation && !confirm(permission(invitation))
        return call_refused(invitation, :declined, :consent)
      end
      @hub.check_session
      unless source && source.equal?(@hub.live_source(@network)) && LiveSession.elten_audio?(source)
        call_refused(invitation, :unavailable, :no_source)
        raise Failure.new(:unavailable)
      end
      @hub.with_live_call(chat, invitation, preferences: @preferences) do |session|
        @session = session
        # A verified group invitation can precede its chat in the inbox.
        # Only the actual chat enables messaging and history controls.
        @group = invitation ? invitation.group == true : @chat&.group == true
        show_form
      end
      elapsed = @session.entry&.duration || @session.duration
      if !@ending && !elapsed && @network == "telegram" && @chat&.group_call_ref == :create
        # Cleanup is asynchronous. Once createVideoChat is in flight,
        # cancelling the local join cannot undo a server-side creation.
        @ending = if @session.status["room_created"]
          Language.text("Voice chat created. Joining cancelled.")
        else
          Language.text("Joining cancelled. Check whether Telegram created the voice chat before trying again.")
        end
      end
      if elapsed
        @ending = Language.text("%{status} Call duration. %{elapsed}.") % {
          status: @ending || Language.text("Disconnected."), elapsed: spoken_time(elapsed)
        }
      end
      alert(@ending) if @ending && Communicator.foreground? && !EltenAPI::UI.calls_muted?
    end

    private

    def call_refused(invitation, result, reason)
      @hub.diagnostics.detail(:call_request, result, network: @network, context: invitation&.diagnostic_context || Diagnostics.current,
        call_action: invitation ? :answer : :dial, surface: :call, call_block: reason, location: caller_locations(1, 1).first)
    end

    def permission(invitation)
      question = if invitation.group
        Language.text("Join the voice chat in this group?")
      else
        Language.text("Answer the call?")
      end
      notice = [NETWORKS.fetch(@network) + ".", @name + "."]
      notice << Language.text("You will receive audio only.") if invitation.video
      if @preferences.keys == []
        notice << Language.text("No push-to-talk shortcut is set. You can only listen through the EGK audio output. Your microphone will remain muted.")
      else
        notice << Language.text("The call will use the Elten microphone and the EGK audio output.")
        if @preferences.keys
          notice << Language.text("To speak, hold down the push-to-talk shortcut set for Elten conferences.")
        elsif @preferences.muted
          notice << Language.text("Your microphone will be muted when you join.")
        end
      end
      if @network == "messenger" && invitation.group
        notice << Language.text("EGK will disconnect you if it cannot securely verify the updated list of call participants.")
      end
      (notice << question).join(" ")
    end

    def member_rows
      target = @group ? Language.text("Group %{name}") % { name: @name } : @name
      @participants = @group ? @session.status["participants"] : nil
      @participant_slots = @group ? @session.status["participant_slots"] : nil
      @muted_members = @session.status["muted_members"]
      rows = { target: target }
      counts = Hash.new(0)
      names = Array(@participants).map { |name| name.empty? ? Language.text("Unknown participant") : name }
      totals = names.map(&:downcase).tally
      names.each_with_index do |name, index|
        key = name.downcase
        number = counts[key] += 1
        if totals[key] > 1 || name.casecmp?(Language.text("You")) || name.casecmp?(target)
          name = Language.text("%{name}, person %{number}") % { name: name, number: number }
        end
        slot = @participant_slots&.fetch(index)
        muted = @muted_members&.include?(slot || index)
        rows[slot || [key, number]] = muted ? Language.text("%{name}, muted") % { name: name } : name
      end
      rows[:self] = Language.text("You")
      rows
    end

    def show_form
      @bindings = EltenAPI::Controls::FormBindings.new
      @observed_status = @session.status
      rows = member_rows
      @members = ListBox.new(rows.values, keys: rows.keys, header: Language.text("Channel users"), index: 0)
      @messages = []
      fields = [@members]
      if @chat
        @timeline = CallTimeline.new(@hub, @chat)
        @timeline.refresh(@messages, force: true)
        @history = ListBox.new(@timeline.labels([]), keys: @timeline.keys, header: Language.text("Chat history"),
          index: @timeline.newest_index, quiet: true)
        @history.on(:move) { update_links }
        @history.on(:focus) { update_links }
        @history.on(:select) do
          call = @timeline.call(@history.index)
          next unless call && Communicator.foreground?
          if call.equal?(@session.entry)
            speak_live_status
          elsif current_chat && @hub.calls.find(call.key).equal?(call)
            alert(@history.options[@history.index])
          end
        end
        fields << @history
        unless @chat.readonly
          @input = Composer.new(Language.text("Chat message"), type: EditBox::Flags::MultiLine,
            text: "", quiet: true, detect_text_links: false)
          @hub.diagnostics.with_context(@session.diagnostic_context) do
            @input.trace_draft(@hub.diagnostics, @network, action: :message_send, surface: :call)
          end
          @input.on(:select) { send_message }
          fields << @input
        end
      end
      @status = Static.new(status_label)
      more = Button.new(Language.text("More options"))
      close = Button.new(Language.text("Close"))
      fields.push(@status, more, close)
      fields.each { |field| field.bind_context { |menu| context(menu, field) } }
      @form = Form.new(fields, index: 0, silent: false, quiet: true)
      @form.cancel_button = close
      more.on(:press) { $opencontextmenu = true }
      close.on(:press) do
        if @session.ended?
          @form.resume
        else
          accepted = confirm(Language.text("Would you like to disconnect?"))
          @session.report(:call_request, accepted ? :confirmed : :declined, call_action: :hangup)
          @form.resume if accepted
        end
      end
      @bindings.timer(@form, LiveSession::VIEW_INTERVAL, repeat: true) { tick }
      @form.wait
    ensure
      # The hub stops capture immediately after this form returns.
      close_link_check
      @link_list = @link_item = @listed_item = @media_slot = @message_urls = @link_source = nil
      @hub.diagnostics.defer_writes do
        @input&.flush_edits
        @bindings&.close
        @loading&.cancel
        @loading&.close
        history_event(:cancelled, reason: :thread_closed) if @loading
      end
    end

    def context(menu, field)
      item = @timeline.message(@history.index) if @history && field.equal?(@history)
      if copyable?(item)
        menu.option(Language.text("Copy to clipboard"), nil, "c") { copy(item) }
      end
      connected = @session.status["state"] == "connected"
      if connected && field.equal?(@members) && @members.index.zero?
        silenced = @session.status["peer_muted"] == true
        label = if @group
          silenced ? Language.text("Unmute audio from the whole group") : Language.text("Mute audio from the whole group")
        else
          silenced ? Language.text("Unmute user") : Language.text("Mute user")
        end
        menu.option(label, nil, "m") { control("mute_peer", "enabled" => !silenced) if @members.index.zero? }
      elsif connected && field.equal?(@members) && @group && @muted_members &&
          @members.index.between?(1, @participants.size)
        roster = @participants
        index = @members.index - 1
        muted_member = @muted_members.include?(@participant_slots&.fetch(index) || index)
        label = muted_member ? Language.text("Unmute user") : Language.text("Mute user")
        menu.option(label, nil, "m") do
          next unless @members.index == index + 1 && @session.status["participants"].equal?(roster)
          result = control("mute_member", "index" => index, "participants" => roster, "enabled" => !muted_member)
          next unless result
          refresh_members
          if Communicator.foreground? && !EltenAPI::UI.calls_muted?
            speak(muted_member ? Language.text("User unmuted") : Language.text("User muted"))
          end
        end
      end
      if connected || @session.status["media_started"]
        muted = @session.status["muted"]
        ptt = @session.status["push_to_talk"]
        if connected && @group && @network == "telegram"
          if @session.status["can_request_speaker"]
            menu.option(Language.text("Join as a speaker with your microphone muted")) { control("request_speaker", {}) }
          elsif @session.status.key?("hand_raised")
            raised = @session.status["hand_raised"]
            menu.option(raised ? Language.text("Lower hand") : Language.text("Raise hand")) { control("raise_hand", "enabled" => !raised) }
          end
        end
        if !@session.status["listen_only"] && ptt != :unavailable && (connected || !muted)
          label = if muted && ptt
            Language.text("Resume push-to-talk")
          else
            muted ? Language.text("Unmute microphone") : Language.text("Mute microphone")
          end
          menu.option(label, nil, "M") { control("mute", "enabled" => !muted) }
        end
        menu.option(Language.text("Adjust volumes"), nil, "u") { adjust_volume } if connected
      end
      session = @session
      menu.option(Language.text("Show status"), nil, field.equal?(@input) ? "" : "i") do
        speak_live_status if session.equal?(@session)
      end
    end

    def speak_live_status
      return unless Communicator.foreground? && !@session.ended?
      text = status_label
      text += ". " + Language.text("Transmitting") if @session.status["talking"]
      if (elapsed = @session.duration)
        text = Language.text("%{status}. Call duration. %{elapsed}.") % { status: text, elapsed: spoken_time(elapsed) }
      end
      speak(text)
    end

    def adjust_volume
      level = control("volume", {})&.fetch("level", nil)
      return unless level.is_a?(Integer) && level.between?(0, 100)
      choices = 100.downto(0).map { |value| "#{value}%" }
      output = ListBox.new(choices, header: Language.text("Master volume"), index: 100 - level)
      close = Button.new(Language.text("Close"))
      form = Form.new([output, close], index: 0, silent: false, quiet: true)
      form.accept_button = form.cancel_button = close
      close.on(:press) { form.resume }
      output.on(:move) { form.resume unless control("volume", "level" => 100 - output.index) }
      form.wait
    end

    def control(action, options)
      @hub.live_control(@session, action, options).tap { refresh_status(action) }
    rescue Failure
      if action == "request_speaker"
        alert(Language.text("Could not join as a speaker."))
      elsif action == "raise_hand"
        alert(Language.text("Could not update your request to speak."))
      elsif %w[volume mute_peer mute_member].include?(action)
        alert(Language.text("Call volume is unavailable."))
      else
        # If a device change failed we cannot promise that it is off.
        @session.fail_call
        @ending = Language.text("Could not change the device status. Disconnected.")
        @form.resume
      end
      nil
    end

    def status_label
      case @session.status["state"]
      when "dialling" then Language.text("Dialling…")
      when "ringing" then Language.text("Ringing…")
      when "connecting", "connected"
        connected = @session.status["state"] == "connected"
        return Language.text("Waiting for invitation details…") if !connected && @session.status["stage"] == :waiting_invitation
        return Language.text("Connecting…") unless connected || @session.status["media_started"]
        mic = microphone_status
        parts = [connected ? Language.text("Connected") : Language.text("Connecting…"), mic]
        parts << Language.text("Chat without end-to-end encryption") if @group && @network == "telegram"
        if @session.status["peer_muted"]
          parts << (@group ? Language.text("Group audio muted") : Language.text("User muted"))
        end
        parts.join(". ")
      when "failed"
        if @session.status["room_unconfirmed"]
          return Language.text("Could not confirm that the voice chat was created. Check the group before trying again.")
        end
        if @session.status["room_created"] && @session.duration.nil?
          return Language.text("Telegram created the voice chat, but you could not join it.")
        end
        return Language.text("The microphone stopped working. Disconnected.") if @session.status["failure"] == :recording
        return @view.error_text(:voice_output) if @session.status["failure"] == :voice_output
        return Language.text("The microphone status changed unexpectedly. Disconnected.") if @session.status["failure"] == :capture_changed
        return Language.text("Lost contact with the application. Disconnected.") if @session.status["failure"] == :control_lost
        return Language.text("Audio transmission interrupted. Disconnected.") if @session.status["failure"] == :frames_lost
        return Language.text("Disconnected after the list of call participants changed.") if @session.status["failure"] == :group_changed
        return @view.error_text(:ms_group_unavailable) if @session.status["failure"] == :ms_group_unavailable
      return @view.error_text(:join_unavailable) if @session.status["failure"] == :join_unavailable
      return @view.error_text(:group_unavailable) if @session.status["failure"] == :group_unavailable
        return Language.text("The connection timed out. Try again.") if @session.status["failure"] == :timeout
        return Language.text("Elten could not check the connection status. Try again.") if @session.status["failure"] == :busy
        return @view.error_text(:voice_encryption) if @network == "messenger" && @session.status["failure"] == :voice_encryption
        Language.text("%{network}. Connection error.") % { network: NETWORKS.fetch(@network) }
      when "missed" then Language.text("No answer.")
      when "declined" then Language.text("Call declined.")
      else Language.text("Disconnected.")
      end
    end

    def microphone_status
      return Language.text("You can join as a speaker.") if @session.status["can_request_speaker"]
      return Language.text("Hand raised. Waiting for permission to speak.") if @session.status["hand_raised"]
      return Language.text("Listen only") if @session.status["listen_only"]
      ptt = @session.status["push_to_talk"]
      return Language.text("No push-to-talk shortcut is set. Microphone muted") if ptt == :unavailable
      return Language.text("Microphone muted") if @session.status["muted"]
      ptt ? Language.text("Push to talk") : Language.text("Microphone unmuted")
    end

    def refresh_status(action = nil)
      label = status_label
      if @session.ended?
        @ending = label
        @form.resume
      elsif @status.label != label
        @status.label = label
        return unless Communicator.foreground? && !EltenAPI::UI.calls_muted?
        if action == "mute_peer"
          if @group
            speak(@session.status["peer_muted"] ? Language.text("Group audio muted") : Language.text("Group audio unmuted"))
          else
            speak(@session.status["peer_muted"] ? Language.text("User muted") : Language.text("User unmuted"))
          end
        elsif action == "mute"
          speak(microphone_status)
        else
          speak(label)
        end
      end
    end

    def tick
      phase = :check
      @hub.check_live_call(@session)
      phase = :execute
      @session.poll
      phase = :apply
      refresh_status
      return if @session.ended?
      announce_member_changes if @group && @network == "messenger"
      return unless Communicator.foreground?
      refresh_members
      update_chat if @history
      refresh_linked_media if @history
    rescue Failure, EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut => e
      @session.report(:call_window, @hub.diagnostics.trace_error(e), trigger: :timer, phase: phase,
        error: e, handled: true) unless @ending
      @session.fail_call
      @ending = Language.text("%{network}. Connection lost.") % { network: NETWORKS.fetch(@network) }
      @form.resume
    end

    def refresh_members
      return unless @group
      status = @session.status
      if @participants == status["participants"] && @participant_slots == status["participant_slots"] &&
          @muted_members == status["muted_members"]
        @participants = status["participants"]
        return
      end
      rows = member_rows
      @members.update_options(rows.values, keys: rows.keys)
    end

    def announce_member_changes
      # Consume changes even in the background. Returning to the window
      # must not replay old announcements or expose names outside the call.
      previous, @observed_status = @observed_status, @session.status
      before = previous["participant_slots"]
      after = @observed_status["participant_slots"]
      return unless before && after && before != after && previous["state"] == "connected" &&
        @observed_status["state"] == "connected" && Communicator.foreground?
      return if EltenAPI::UI.calls_muted? || @observed_status["peer_muted"] || @session.entry&.silent ||
        (@chat && current_chat&.muted)
      muted = @observed_status["muted_members"]
      joined = after - before - muted
      left = before - after - muted
      return if joined.empty? && left.empty?
      return speak(Language.text("The list of call participants has changed.")) if joined.size + left.size > 1
      status, slot = joined.empty? ? [previous, left.first] : [@observed_status, joined.first]
      names = status["participants"]
      name = names.fetch(status["participant_slots"].index(slot))
      if name.empty? || !@hub.previews.include?(@network) || names.count { |n| n.casecmp?(name) } > 1
        speak(joined.empty? ? Language.text("Someone left the call.") : Language.text("Someone joined the call."))
      else
        message = joined.empty? ? Language.text("%{name} left the call.") : Language.text("%{name} joined the call.")
        speak(message % { name: name })
      end
    end

    def current_chat
      chat = @hub.inbox.chats[@chat.key]
      chat if @chat.same_thread?(chat)
    end

    def history_event(result, context: @session.diagnostic_context, **fields)
      log = @hub.diagnostics
      return unless log.active_context?(context)
      elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @history_started) * 1000).round if @history_started
      log.detail(:call_history, result, context: context, network: @network, surface: :call,
        location: caller_locations(1, 1).first, elapsed_ms: elapsed, **fields)
    end

    def update_chat
      chat = current_chat
      return update_links(nil) unless chat
      update_rows
      if @loading
        return unless @loading.done?
        task, @loading = @loading, nil
        result = task.take
        task.close
        # A read that started before a successful send cannot confirm it.
        if !@loading_chat
          history_event(:superseded, reason: :replaced_request)
          @loaded = nil
        elsif !result || result.error || !result.value
          @retry_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          error = result&.error
          history_event(error ? @hub.diagnostics.trace_error(error) : :missing,
            error: error, retry: true, delay_ms: 5000, reason: error ? :exception : :missing_result)
          return
        else
          @loaded = @loading_chat
          update_rows(result.value.items)
          history_event(:ok, rows: result.value.items.size, phase: :apply)
        end
      end
      return if @loaded == chat
      return if @retry_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) < @retry_at
      retrying = !!(@retry_at || @history_busy)
      @retry_at = nil
      context = @session.diagnostic_context
      log = @hub.diagnostics
      @history_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @loading = DiagnosticWorker.start(:call_history, context: context, timeout: 20) do |token|
        unless log.active_context?(context)
          next @session.source.history(chat, nil, token)
        end
        log.with_context(context) do
          history_event(:start, context: context, phase: :execute, retry: retrying, timeout_ms: 20_000)
          @session.source.history(chat, nil, token)
        end
      end
      @history_busy = false
      @loading_chat = chat
    rescue EltenAPI::Tasks::Busy => e
      history_event(:busy, reason: :worker_busy, retry: true, error: e) unless @history_busy
      @history_busy = true
      nil
    end

    def update_rows(items = nil)
      field = @form.fields[@form.index]
      reading = field.equal?(@history) || reading_link?
      follow = @timeline.rows.empty? || (!reading && @history.index == @timeline.newest_index)
      @messages = items if items
      return unless @timeline.refresh(@messages, force: !items.nil?)
      labels = @messages.map do |item|
        text = item.text.strip.empty? ? Language.text("Attachment") : Communicator.label(item.text, 5000)
        [list_sender(item), text].join(" ")
      end
      @history.update_options(@timeline.labels(labels), keys: @timeline.keys)
      @history.index = @timeline.newest_index if follow && !@timeline.rows.empty?
      update_links
    end

    def update_links(item = current_chat && @timeline.message(@history.index))
      index = @form.fields.index(@history)
      update_linked_media(item, source: @session.source, index: index + 1, fallback: index)
    end

    def link_surface = :call

    def link_menu(menu, list, _item, _urls)
      context(menu, list)
    end

    def current_media_message?(item)
      Communicator.foreground? && !@session.ended? && current_chat &&
        same_content?(item, @timeline.message(@history.index))
    end

    def verify_link(item, list)
      current = proc do
        @hub.check_live_call(@session)
        list.equal?(@link_list) && current_media_message?(item)
      end
      raise Failure.new(:unavailable) unless current.call
      verified_copyable_message(item, chat: current_chat, &current) if @session.source.respond_to?(:copyable_message)
    end

    def send_message
      log = @hub.diagnostics
      log.with_context(@session.diagnostic_context) do
        log.action(:message_send, network: @network, surface: :call, trigger: :shortcut) do |step|
          text = @input.message_text
          if text.strip.empty?
            step.result = :skipped
            log.detail(:message_submit, :skipped, empty: true, surface: :call)
            return
          end
          @hub.check_live_call(@session)
          chat = current_chat
          raise Failure.new(:unavailable) unless chat && !@session.ended?
          if @network == "whatsapp"
            log.track(:wa_call_text) { @hub.send_text(chat, text, keep_draft: true) }
          else
            @hub.send_text(chat, text, keep_draft: true)
          end
          @input.reset_after_send
          @loaded = @loading_chat = @retry_at = nil
        end
      end
      alert(Language.text("Sent."))
    rescue MessageLimits::TooLong => e
      alert(e.hint)
    rescue Failure => e
      alert(@view.error_text(e.reason))
    end

    def copy(item)
      @hub.check_live_call(@session)
      copy_current_text(item, chat: current_chat) { current_chat && @timeline.message(@history.index) == item }
      speak(Language.text("Copied"))
    rescue Failure
      alert(Language.text("Could not copy the message."))
    end
  end
end
