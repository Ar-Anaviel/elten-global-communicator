module Communicator
  class CallView
    include CallLabels

    def initialize(view, hub, from_thread: false)
      @view, @hub, @from_thread = view, hub, from_thread
    end

    def invitation_options(call)
      return {} unless @from_thread && call.incoming? && @hub.calls.find(call.key).equal?(call)
      actions(call)
    end

    def show_from_thread(chat, entry, action)
      @hub.check_session
      @hub.call_viewed(entry.key)
      @hub.tick_calls
      raise Failure.new(:unavailable) unless @from_thread && @hub.calls.find(entry.key).equal?(entry) &&
        @hub.call_chat(entry)&.key == chat.key && chat.same_thread?(@hub.inbox.chats[chat.key])
      return join(chat, entry) if action == :join
      action ? execute(entry.key, action) : details(entry.key)
    end

    def run(chat: nil, key: nil, automatic: false)
      @hub.check_session
      @hub.call_viewed(key) if key && !automatic
      @hub.tick_calls
      return details(key, automatic: automatic) if key
      loop do
        rows = entries(chat)
        return alert(Language.text("No calls in this session.")) if rows.empty?
        selected = select_call(rows, chat)
        break unless selected
        @position, action = selected
        action ? execute(@position, action) : details(@position)
      end
    ensure
      @hub.call_window_closed(key) if automatic && key
    end

    def handoff(chat, invitation = nil)
      network = invitation ? invitation.network : chat.account.network
      @hub.diagnostics.with_context(invitation&.diagnostic_context || Diagnostics.current) do
        @hub.diagnostics.action(:call_handoff, network: network, surface: :call, incoming: !!invitation) do |step|
          open_handoff(chat, invitation, network, step)
        end
      end
    end

    private

    def open_handoff(chat, invitation, network, step)
      source = @hub.handoff_source(chat, invitation)
      unless source
        @hub.diagnostics.detail(:call_handoff, :unavailable, call_block: @hub.live_call? ? :live_call : :no_source)
        raise Failure.new(:unavailable)
      end
      unless invitation
        question = if network == "whatsapp"
          Language.text("Check the phone number for %{name} on WhatsApp and open the chat in the Windows app? Check the account and contact there before calling.")
        else
          Language.text("Open the conversation with %{name} in your browser? Check your Facebook account. You will need to start the call there yourself.")
        end
        unless confirm(question % { name: chat.title })
          step.result = :declined
          return
        end
      end
      path = @hub.handoff_call(source, chat, invitation)
      if network == "messenger"
        raise Failure.new(:unavailable) unless CallHistory.messenger_path?(path)
        raise Failure.new(:browser) unless platform_open_url("https://www.facebook.com" + path)
      end
    end

    def join(chat, entry)
      unless entry.incoming?
        call_problem(entry, :join, :stale, :stale_invitation)
        return alert(Language.text("This call is no longer available."))
      end
      blocked = if @hub.live_call? then :live_call
      elsif Conference.opened? then :conference
      elsif $recording then :recording
      end
      if blocked
        call_problem(entry, :join, :busy, blocked)
        return alert(Language.text("End the current call or recording first."))
      end
      choices = actions(entry)
      # LiveCallView checks the invitation again after the single microphone
      # confirmation. Never substitute a new outgoing call for an old invite.
      return execute(entry.key, :answer) if choices.key?(:answer)
      unless choices.key?(:handoff)
        call_problem(entry, :join, :unavailable, :unsupported)
        return alert(Language.text("You cannot join this call in EGK."))
      end
      prompt = if entry.network == "whatsapp"
        Language.text("EGK cannot accept this invitation. Open the WhatsApp app to join there?")
      else
        Language.text("EGK cannot accept this invitation. Open the conversation in your browser to join there?")
      end
      return execute(entry.key, :handoff) if confirm(prompt)
      call_problem(entry, :handoff, :declined, :consent)
    end

    def call_problem(call, action, result, reason)
      @hub.diagnostics.detail(:call_request, result, network: call&.network, context: call&.diagnostic_context || Diagnostics.current,
        surface: :call, call_action: action, call_block: reason, location: caller_locations(1, 1).first)
    end

    def entries(chat)
      @hub.calls.list.filter_map do |call|
        next if chat && @hub.call_chat(call)&.key != chat.key
        [call.key, label(call)]
      end.to_h
    end

    def label(call, automatic: false)
      chat = @hub.call_chat(call)
      name = @hub.caller_name(call, automatic: automatic)
      name = automatic ? nil : Language.text("Unknown caller") if name.empty?
      type, status, duration = call_parts(call, group: call.group || chat&.group)
      [name, status, type, duration, NETWORKS.fetch(call.network), Time.at(call.time).strftime("%d.%m %H:%M")].compact.join(", ")
    end

    def select_call(rows, chat)
      list = ListBox.new(rows.values, keys: rows.keys, header: Language.text("Calls in this session"),
        quiet: true, index: rows.keys.index(@position) || 0)
      back = Button.new(Language.text("Back"))
      form = Form.new([list, back], quiet: true)
      form.cancel_button = back
      chosen = nil
      back.on(:press) { form.resume }
      list.on(:select) do
        chosen = [rows.keys[list.index], nil]
        form.resume
      end
      list.bind_context do |menu|
        key = rows.keys[list.index]
        call = @hub.calls.find(key)
        next unless call
        actions(call).each do |action, text|
          menu.option(text) do
            chosen = [key, action]
            form.resume
          end
        end
      end
      watch(form) do
        updated = entries(chat)
        if updated.empty?
          form.resume
        elsif updated != rows || updated.keys != rows.keys
          rows = updated
          list.update_options(rows.values, keys: rows.keys)
        end
      end
      chosen
    end

    def actions(call)
      choices = {}
      if call.incoming?
        if !$recording && !Conference.opened? && @hub.live_available?(invitation: call)
          choices[:answer] = if call.group
            Language.text("Join in EGK")
          elsif call.video
            Language.text("Answer with audio only")
          else
            call.network == "telegram" ? Language.text("Answer") : Language.text("Answer in EGK")
          end
        end
        choices[:reject] = Language.text("Reject") if @hub.reject_source(call)
        choices[:silence] = Language.text("Silence the ringtone in Elten") unless call.silent
      end
      chat = @hub.call_chat(call)
      if !call.incoming? && call.state != "active" && !call.group && chat && !chat.group &&
        !$recording && !Conference.opened? && @hub.live_available?(chat: chat)
        choices[:redial] = call.outgoing ? Language.text("Make another voice call in EGK") : Language.text("Call back by voice in EGK")
      end
      if @hub.handoff_source(chat, call)
        choices[:handoff] = call.network == "whatsapp" ? Language.text("Open the WhatsApp app") : Language.text("Open conversation in browser")
      end
      choices[:thread] = Language.text("Open conversation in EGK") if chat && !@from_thread && !@hub.inbox.hidden?(chat.key)
      choices
    end

    def outcome(call)
      case call.state
      when "answered" then Language.text("Answered on another device.")
      when "declined" then Language.text("Call declined.")
      when "missed" then call.video ? Language.text("Missed video call.") : Language.text("Missed voice call.")
      else Language.text("Ringing stopped.")
      end
    end

    def bring_to_front
      return if ::EltenWindow.active_or_child? && !::EltenWindow.minimized?
      $window_hidden_to_tray = false
      ::EltenWindow.restore_from_tray
    end

    def details(key, automatic: false)
      @hub.call_viewed(key) unless automatic
      call = @hub.calls.find(key)
      if automatic
        return unless @hub.call_window?(call)
        @hub.call_viewed(key)
        bring_to_front if @hub.restore_window?(call.network)
      end
      return alert(Language.text("The call is no longer available.")) unless call
      choices = actions(call)
      return alert(label(call, automatic: automatic)) if choices.empty?
      heading = Static.new(label(call, automatic: automatic))
      back = Button.new(Language.text("Back"))
      buttons = {}
      form = action = nil
      fields = lambda do
        available = choices.map do |name, text|
          buttons[name] ||= Button.new(text).tap do |button|
            button.on(:press) do
              action = name
              form.resume
            end
          end
        end
        [heading, *available, back]
      end
      form = Form.new(fields.call, index: 0, quiet: true)
      form.cancel_button = back
      back.on(:press) { form.resume }
      state = call.state
      watch(form) do
        if !@hub.calls.find(key) || state != call.state || (automatic && !@hub.call_window?(call))
          form.resume
        elsif call.incoming?
          updated = actions(call)
          if updated != choices
            choices = updated
            heading.label = label(call, automatic: automatic)
            form.replace_fields(fields.call, fallback: :first)
          end
        end
      end
      return unless @hub.calls.find(key)
      return if automatic && EltenAPI::UI.calls_muted?
      if state != call.state
        alert(outcome(call)) unless EltenAPI::UI.calls_muted?
        return
      end
      execute(key, action) if action
    end

    def watch(form, &refresh)
      bindings = EltenAPI::Controls::FormBindings.new
      bindings.timer(form, 0.5, repeat: true) do
        @hub.check_session
        @hub.tick_calls
        refresh.call
      end
      form.wait
    ensure
      bindings&.close
    end

    def execute(key, action)
      @hub.check_session
      @hub.call_viewed(key)
      @hub.tick_calls
      call = @hub.calls.find(key)
      unless call && actions(call).key?(action)
        call_problem(call, action, :unavailable, call&.incoming? ? :unsupported : :stale_invitation)
        raise Failure.new(:unavailable)
      end
      case action
      when :redial
        LiveCallView.new(@view, @hub).run(@hub.call_chat(call))
      when :answer
        LiveCallView.new(@view, @hub).run(@hub.call_chat(call), invitation: call)
      when :thread
        @view.dispatch(@hub.call_chat(call).key)
      when :handoff
        handoff(@hub.call_chat(call), call)
      when :silence, :reject
        @hub.call_action(key, action)
        alert(action == :reject ? Language.text("Declined.") : Language.text("Muted."))
      end
    rescue Failure => e
      alert(e.reason == :unavailable ? Language.text("The call is no longer available.") : @view.error_text(e.reason))
    end
  end
end
