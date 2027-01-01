module Communicator
  class View
    include SecretInput
    include FormChoices
    include ConnectionStatus
    include ConnectionRecovery
    include InboxTools
    include HiddenChatsView
    include ListManagement

    def initialize(host)
      @host = host
      @hub = host.hub
      @inbox = @hub.inbox
    end

    def run(intent, inbox_trigger: nil, notification: nil)
      @hub.check_session
      return recover_connection(intent, notification: notification) if intent.is_a?(ConnectionProblems::Problem)
      @hub.release_history.after_update if intent.nil?
      reviewed = {}
      review_connection_problems(reviewed) if !notification && [nil, :home, :inbox].include?(intent)
      if notification
        # Link just the hand-off. The open form must not make all further
        # commands and unrelated timers descendants of a notification.
        parent = notification if @hub.diagnostics.active_context?(notification)
        result = dispatch(intent, surface: :notification, trigger: :click, parent: parent)
        return result unless intent == :inbox
      elsif inbox_trigger
        result = dispatch(intent, surface: :widget, trigger: inbox_trigger)
        return result unless [:home, :inbox].include?(intent)
      else
        return dispatch(intent) unless [nil, :home, :inbox].include?(intent)
        dispatch(:inbox) if intent == :inbox
      end
      selected = :inbox
      loop do
        choices = {
          inbox: Language.text("Inbox"),
          filtered_inbox: Language.text("Filter conversations"),
          calls: Language.text("Calls"),
          scheduled: Language.text("Scheduled messages"),
          settings: Language.text("Settings"),
          about: Language.text("About"),
          history: Language.text("Change log")
        }
        selected = main_choice(choices, selected)
        break unless selected
        # A background sign-in can fail while the main menu is open.
        review_connection_problems(reviewed) if [:inbox, :filtered_inbox].include?(selected)
        dispatch(selected, surface: :home, trigger: :select)
      end
    end

    def chat_name(chat)
      name = chat.title
      name = chat.group ? Language.text("Unnamed group") : Language.text("Unnamed conversation") if name.empty?
      network = NETWORKS.fetch(chat.account.network)
      if chat.account.name.empty? || whatsapp?(chat)
        return Language.text("%{name}, %{network}") % { name: name, network: network }
      end
      account = chat.account.name
      Language.text("%{name}, %{network}, account %{account}") % { name: name, network: network, account: Communicator.label(account) }
    end

    def last_author(chat)
      return if chat.last_mine.nil?
      sender = chat.last_mine ? Language.text("Me") : chat.last_sender.to_s
      sender = chat.title if sender.empty? && !chat.group
      sender = Language.text("Unknown sender") if sender.empty?
      Language.text("Last message. %{name}") % { name: sender }
    end

    def delivery_label(chat, status)
      case status
      when "SUCCESS" then Language.text("Sent")
      when "DELIVERED" then chat.group ? Language.text("Delivered to at least one person") : Language.text("Delivered")
      when "READ" then chat.group ? Language.text("Seen by at least one person") : Language.text("Seen")
      when "PENDING" then Language.text("Sending")
      when "FAIL_RETRIABLE", "FAIL_PERMANENT" then Language.text("Could not send the message")
      end
    end

    def whatsapp?(chat)
      @hub.direct_network(chat) == "whatsapp"
    end

    def messenger?(chat)
      @hub.direct_messenger?(chat)
    end

    def telegram?(chat)
      @hub.direct_network(chat) == "telegram"
    end

    def live_call_options(chat)
      choices = {}
      if @hub.live_available?(chat: chat)
        choices[:audio_call] = if chat.group && telegram?(chat) && chat.group_call_ref == :create
          Language.text("Start a voice chat without end-to-end encryption")
        elsif chat.group && telegram?(chat)
          Language.text("Join a voice chat without end-to-end encryption")
        elsif chat.group && whatsapp?(chat) && chat.group_call_ref
          Language.text("Join the ongoing group call in WhatsApp")
        elsif chat.group
          Language.text("Call the entire group in EGK")
        else
          telegram?(chat) ? Language.text("Start a voice call") : Language.text("Start a voice call in EGK")
        end
      end
      if @hub.handoff_source(chat)
        label = whatsapp?(chat) ? Language.text("Open the chat in WhatsApp to make a call") :
          Language.text("Open the conversation in a browser to call via Messenger")
        choices[:call_handoff] = label
      end
      choices
    end

    def start_call(chat, action)
      return CallView.new(self, @hub).handoff(chat) if action == :call_handoff
      LiveCallView.new(self, @hub).run(chat)
    end

    def thread_call_options(entry)
      CallView.new(self, @hub, from_thread: true).invitation_options(entry)
    end

    def show_thread_call(chat, entry, action = nil)
      CallView.new(self, @hub, from_thread: true).show_from_thread(chat, entry, action)
    end

    def error_text(reason)
      case reason
      when :audio then Language.text("Could not play this voice message.")
      when :voice_output then Language.text("The selected audio output is unavailable. Check the audio devices in EGK settings.")
      when :voice_call then Language.text("Could not establish a voice call in EGK.")
      when :mention_edit then Language.text("Keep the mentions unchanged and in their original order. If any names have changed, refresh the conversation.")
      when :group_unavailable then Language.text("Could not call the entire group. Check the group membership and the limit of 32 participants.")
      when :join_unavailable then Language.text("This group call is no longer available to join.")
      when :group_changed then Language.text("The group call has changed. Open the menu again to check the available actions.")
      when :schedule_storage then Language.text("Could not read or save scheduled messages on this computer.")
      when :schedule_full then Language.text("The schedule is full. Remove an entry before adding another.")
      when :schedule_time then Language.text("Select a valid date and time in the future.")
      when :ms_group_unavailable then Language.text("Could not verify the members of the Messenger group. The group must have between 3 and 8 members.")
      when :voice_encryption then Language.text("Messenger. Could not verify voice call encryption. The call has been disconnected.")
      when :call_denied then Language.text("This person does not accept Telegram calls.")
      when :desktop then Language.text("Could not open WhatsApp. Check the contact’s phone number and the WhatsApp installation on Windows.")
      when :recording then Language.text("Elten recorder error.")
      when :recording_empty then Language.text("The recording is empty. Record the message again.")
      when :recording_read then Language.text("Could not read the recording.")
      when :recording_encode then Language.text("Could not encode the recording.")
      when :recording_format then Language.text("Invalid recording format.")
      when :media_host then Language.text("Unsupported file server address.")
      when :media_network then Language.text("The file server is unavailable. Try again.")
      when :media_response then Language.text("Could not verify the file or the server response.")
      when :media_missing then Language.text("The file is no longer available.")
      when :media_phone then Language.text("WhatsApp on your phone did not respond in time. Check that the phone is online and can open the attachment, then try again.")
      when :media_request then Language.text("Could not ask WhatsApp on your phone to retrieve the attachment.")
      when :media_mismatch then Language.text("Could not confirm that the file matches the attachment.")
      when :media_kind_unsupported then Language.text("Messenger accepted the upload but detected a different attachment type. No message was sent to the conversation.")
      when :caption_unsupported then Language.text("Documents cannot have captions in encrypted Messenger conversations.")
      when :caption_omitted then Language.text("The attachment was sent without a caption. Do not send the file again.")
      when :caption_unconfirmed then Language.text("The attachment was sent. Check the caption in the conversation.")
      when :album_partial then Language.text("Only part of the album was confirmed as sent. Check the conversation before sending again.")
      when :album_limit then Language.text("Too many files selected for one album. Select fewer files.")
      when :media_storage then Language.text("Could not read or write the temporary file. Check the available disk space and your access to the folder.")
      when :binary then Language.text("The correct module file for this messaging service is missing. Install the full, signed EGK package.")
      when :invalid_code then Language.text("Incorrect code or number. Try again.")
      when :macos_version then Language.text("Elten on Mac requires macOS 26 or later.")
      when :elten_login then Language.text("Sign in to Elten and try again.")
      when :td_storage then Language.text("Could not prepare temporary files for Telegram. Check the available disk space and your write permissions.")
      when :td_sim then Communicator.telegram_sim_prompt
      when :td_state then Language.text("Could not start signing in to Telegram. Run the TDLib test in connection diagnostics.")
      when :td_account then Language.text("Telegram did not return your profile details after sign-in. Try again.")
      when :td_chats then Language.text("Could not retrieve the Telegram conversation list. Try again.")
      when :td_audio_denied then Language.text("Telegram does not allow audio files in this conversation.")
      when :td_voice_denied then Language.text("Telegram does not allow you to send voice messages in this conversation. This may be due to the recipient’s privacy settings.")
      when :td_document_denied then Language.text("Telegram does not allow you to send files in this conversation.")
      when :td_photo_denied then Language.text("Telegram does not allow you to send photos in this conversation.")
      when :td_video_denied then Language.text("Telegram does not allow you to send videos in this conversation.")
      when :td_photo_limits then Language.text("The photo exceeds Telegram’s limits on file size, dimensions or aspect ratio. You can send it as a document.")
      when :td_video_format then Language.text("Telegram requires an MP4 file with H.264 video. You can send this file as a document.")
      when :td_poll_denied then Language.text("Telegram does not allow you to send polls in this conversation.")
      when :secret_tool then Language.text("The secret-tool command is missing. Install the libsecret tools and try again.")
      when :storage
        if Communicator.linux?
          Language.text("Could not read or save the session. Check your access to the data folder, check that secret-tool is available and unlock the system password store.")
        elsif Communicator.mac?
          Language.text("Could not read or save the session. Check your access to the keychain and data folder.")
        else
          Language.text("Could not read or save the session. Check your Windows account and your access to the data folder.")
        end
      when :rejected then Language.text("The service rejected the details you entered or the request. Check which stage failed in diagnostics.")
      when :timeout then Language.text("The request timed out. Check which stage failed in connection diagnostics.")
      when :expired then Language.text("The session or code has expired. Reconnect.")
      when :unsafe then Language.text("Beeper returned an unexpected address. Sign-in stopped.")
      when :unsupported then Language.text("This version of the messaging service does not support the required feature.")
      when *WhatsAppPipe::STOP_REASONS then ConnectionRecovery.whatsapp_stop(reason)
      when :denied then Language.text("This action requires consent or permissions that have not been granted.")
      when :browser then Language.text("Could not open your default browser.")
      when :listener then Language.text("Could not open a local port to receive the response.")
      when :credentials then Language.text("Sign-in details rejected. Check the connection status in settings.")
      when :busy then Language.text("The service is busy. Try again later.")
      when :send_wait then Language.text("Messenger was not ready. Nothing was sent. Try again.")
      when :offline then Language.text("Connection lost. Check the connection status in settings and on your phone.")
      when :format then Language.text("The messaging service sent invalid data.")
      when :message_too_long then Language.text("The message is too long.")
      when :unavailable then Language.text("No local account or conversation is available.")
      when :ms_read_changed then Language.text("The Messenger conversation or the selected message has changed. Refresh the conversation and try again.")
      when :ms_read_activity then Language.text("Messenger reports newer activity than the last available message. Open the conversation and mark the last visible message as read.")
      when :ms_read_sender then Language.text("EGK could not verify the sender for this Messenger read receipt. Refresh the conversation and try again.")
      when :ms_read_system then Language.text("The last entry is a Messenger system event. Mark the last message as read inside the conversation.")
      when :ms_read_failed then Language.text("EGK could not confirm the read status in Messenger. Refresh the conversation before trying again.")
      when :hidden_storage then Language.text("Could not save the change to the list of hidden conversations. Try again.")
      when :hidden_chat then Language.text("This conversation is hidden. In the inbox menu, choose “Hidden conversations”, select this conversation and press %{modifier}+H.") % Communicator.shortcut_keys
      when :readonly then Language.text("This conversation is read-only.")
      when :interrupted then Language.text("Operation interrupted.")
      when :uncertain then Language.text("Could not confirm the outcome. Check the conversation in the messaging service before trying again.")
      else Language.text("Could not complete the operation in the messaging service.")
      end
    end

    # A navigation event ends at the hand-off. A form can run its own timer
    # and handle many unrelated actions before returning to this call.
    NAVIGATION = %i[home inbox filtered_inbox calls scheduled settings about history diagnostics connect_telegram
      telegram_voice connect_messenger restore_messenger_history pair_whatsapp report clear connect
      new_chat organise shortcuts wa_history_help hidden_chats].freeze
    DIAGNOSTIC_MODULES = { environment: "beeper", probe: "beeper", bridge_test: "whatsapp",
      td_test: "telegram", messenger_test: "messenger" }.freeze

    def dispatch(key, surface: nil, trigger: :dispatch, parent: Diagnostics.current)
      @hub.check_session
      surface ||= key.is_a?(ChatCommand) || key.is_a?(Array) ? :inbox : :home
      return chat_action(key, surface: surface, trigger: trigger) if key.is_a?(ChatCommand)
      return dispatch_target(key, surface, trigger, parent) if key.is_a?(Array)
      return if key == :redraw || !key.is_a?(Symbol)
      if NAVIGATION.include?(key)
        @hub.diagnostics.action(key, parent: parent, surface: surface, trigger: trigger, ready: @hub.ready?) { nil }
        dispatch_menu(key)
      else
        @hub.diagnostics.action(key, network: DIAGNOSTIC_MODULES[key], surface: surface, trigger: trigger, ready: @hub.ready?) do |step|
          dispatch_menu(key, step)
        end
      end
    rescue Failure => e
      return alert(Language.text("The local test failed. Check the technical log.")) if key == :environment
      failed = { pair_whatsapp: "whatsapp", connect_telegram: "telegram", connect_messenger: "messenger",
        restore_messenger_history: "messenger", forget_messenger: "messenger", connect: @hub.pending_beeper.first,
        extend_beeper: @hub.pending_beeper.first }[key]
      alert(failed ? NETWORKS.fetch(failed) + ". " + connection_error(failed, e.reason) : error_text(e.reason))
    end

    def dispatch_target(key, surface, trigger, parent)
      if key.size == 2 && %w[call incoming].include?(key.first)
        @hub.diagnostics.action(:calls, parent: parent, surface: surface, trigger: trigger, automatic: key.first == "incoming") { nil }
        return CallView.new(self, @hub).run(key: key.last, automatic: key.first == "incoming")
      end
      if key.first == :error
        return @hub.diagnostics.action(:refresh, network: key[1], surface: surface, trigger: trigger) { refresh_inbox }
      end
      reaction = key.size == 3 && key.first == "reaction"
      chat = @inbox.chats[reaction ? key[1] : key]
      context = nil
      @hub.diagnostics.action(:open, network: chat&.account&.network, parent: parent, surface: surface, trigger: trigger) do
        raise Failure.new(:unavailable) unless chat
        raise Failure.new(:hidden_chat) if @inbox.hidden?(chat.key)
        context = Diagnostics.current
        @hub.diagnostics.detail(:inbox_select, actual_unread: chat.unread, group: chat.group, writable: chat.writable?)
      end
      ThreadView.new(@hub, self, chat).run(focus_id: reaction ? key.last : nil, open_context: context)
    end
    private :dispatch_target

    def dispatch_menu(key, step = nil)
      case key
      when :inbox then InboxView.new(self, @host).run
      when :filtered_inbox
        applied = @hub.ready? && @hub.diagnostics.action(:filter, surface: :home, trigger: :select) { |choice| filter(choice) }
        InboxView.new(self, @host).run if applied
      when :calls then CallView.new(self, @hub).run
      when :scheduled then ScheduleView.new(@hub).manage
      when :settings then ModuleSettings.new(@host, self).run
      when :about then About.new(@host).run
      when :history then @hub.release_history.run
      when :diagnostics then diagnostics
      when :connect_telegram then TelegramLogin.new(@hub).run if @hub.direct?("telegram")
      when :telegram_voice then TelegramVoiceSetup.new(@host).run if @hub.direct?("telegram")
      when :connect_messenger
        return unless @hub.direct?("messenger") && !@hub.resuming_messenger?
        @hub.cancel_messenger_resume
        MessengerLogin.new(@hub, self).run
      when :cancel_ms_resume
        return stop_action(step, :inactive) unless @hub.resuming_messenger?
        @hub.cancel_messenger_resume
        alert(Language.text("Resuming Messenger was cancelled. The saved session remains on this computer."))
      when :restore_messenger_history then MessengerLogin.new(@hub, self).restore_history if @hub.messenger?
      when :leave_messenger
        return stop_action(step, :not_ready) unless @hub.messenger?
        return unless confirm_action(Language.text("Disconnect from Messenger and delete its drafts? The saved session will remain on this computer."), step)
        @hub.detach("messenger")
      when :forget_messenger
        return stop_action(step, :skipped) if @hub.messenger? || @hub.resuming_messenger? || !@hub.saved_messenger?
        return unless confirm_session_removal("messenger", Language.text("Delete your Messenger keys and history from this computer? Check your active devices separately in Facebook settings."), step)
        session_removed(step, @hub.forget_messenger, Language.text("Local Messenger session removed."))
      when :leave_telegram
        return stop_action(step, :not_ready) unless @hub.telegram?
        return unless confirm_action(Language.text("Sign out of Telegram and delete drafts from your Telegram conversations?"), step)
        begin
          session_removed(step, @hub.leave_telegram, Language.text("Signed out of Telegram."))
        rescue Failure => e
          raise if @hub.telegram?
          step.result = e.reason
          if e.reason == :td_storage
            alert(Language.text("Could not delete the temporary Telegram files. Check your active sessions under Devices in Telegram settings."))
          else
            alert(Language.text("Disconnected locally. Telegram did not confirm sign-out. Check your active sessions under Devices in Telegram settings."))
          end
        end
      when :pair_whatsapp then WhatsAppLogin.new(@hub).run if @hub.direct?("whatsapp") && !@hub.resuming_whatsapp?
      when :cancel_wa_resume
        return stop_action(step, :inactive) unless @hub.resuming_whatsapp?
        @hub.cancel_whatsapp_resume
        @inbox.invalidate
        alert(Language.text("Resuming WhatsApp was cancelled. The saved session remains on this computer."))
      when :download_beeper
        return unless confirm_action(Language.text("Open https://www.beeper.com/download in your default browser? The Beeper Desktop installer may start downloading automatically."), step)
        platform_open_url("https://www.beeper.com/download")
      when :extend_beeper
        pending = @hub.pending_beeper
        return stop_action(step, :not_ready) if pending.empty? || !@hub.beeper?
        names = pending.map { |network| NETWORKS.fetch(network) }.join(", ")
        return unless confirm_action(Communicator.beeper_limits + " " +
          Language.text("Add local accounts for %{names} from Beeper Desktop to your inbox?") % { names: names }, step)
        return stop_action(step, :changed) unless pending == @hub.pending_beeper
        @hub.extend_beeper
      when :forget_whatsapp
        return stop_action(step, :skipped) unless !@hub.whatsapp? && @hub.saved_whatsapp? && !@hub.resuming_whatsapp?
        return unless confirm_session_removal("whatsapp", Language.text("Delete your WhatsApp keys and local conversation history from this computer? You will need to pair this device again. Also remove the previous pairing on your phone."), step)
        session_removed(step, @hub.forget_whatsapp, Language.text("WhatsApp keys and local history deleted."))
      when :leave_whatsapp
        return stop_action(step, :not_ready) unless @hub.whatsapp?
        return unless confirm_action(Language.text("Unlink this device from WhatsApp and delete the keys, local history and drafts from this computer?"), step)
        begin
          session_removed(step, @hub.leave_whatsapp, Language.text("WhatsApp disconnected."))
        rescue Failure => e
          raise if @hub.whatsapp?
          step.result = e.reason
          if @hub.saved_whatsapp?
            alert(Language.text("The session remains on this computer. Before restarting, delete the keys in EGK’s WhatsApp settings and unlink this device on your phone."))
          else
            alert(Language.text("No confirmation from WhatsApp. Check the linked devices on your phone and remove this device if it is still listed."))
          end
        end
      when :leave_beeper
        return stop_action(step, :not_ready) unless @hub.beeper?
        @hub.detach("beeper") if confirm_action(Language.text("Disconnect from Beeper Desktop and delete drafts from its conversations?"), step)
      when :report, :clear, *DIAGNOSTIC_MODULES.keys then diagnostic_action(key, step)
      when :connect then connect
      when :new_chat then NewConversationView.new(@hub, self).run
      when :search then search_chats(step)
      when :clear_search then @inbox.search = ""
      when :filter then filter(step)
      when :organise then organise_chats
      when :shortcuts then shortcuts
      when :wa_history_help
        return unless @hub.whatsapp_recovery == "empty"
        display_text([
          Language.text("WhatsApp is connected. New messages will appear in the inbox. %{modifier}+N starts a conversation using a phone number.") % Communicator.shortcut_keys,
          Language.text("When the conversation appears in the list, open it and choose “Retrieve earlier messages from the phone” from the message menu."),
          Language.text("If you need the earlier conversation list immediately, pairing again may start synchronisation. Unlinking the device deletes your WhatsApp keys, drafts and history from this computer. There is no guarantee that the entire history will be downloaded.")
        ].join("\r\n"), header: Language.text("WhatsApp history"))
      when :refresh then refresh_inbox
      when :hidden_chats then show_hidden_chats
      when :more then show_older_chats(step)
      when :read_all then read_inbox(step)
      end
    end

    def session_removed(step, cleared, notice)
      unless cleared
        step.result = :storage
        notice += " " + Language.text("Could not remove all files from the cache. Try again in the media storage settings.")
      end
      alert(notice)
    end
    private :dispatch_menu

    def chat_action(command, surface: :inbox, trigger: :dispatch)
      chat = command.chat
      navigation = nil
      result = @hub.diagnostics.action(command.action, network: chat.account.network, surface: surface, trigger: trigger) do |step|
        check_chat_action!(command)
        case command.action
        when :hidden_chats
          navigation = proc { show_hidden_chats(chat.account.network) }
        when :group_members
          navigation = proc { WhatsAppGroupView.new(@hub, self).manage(chat) }
        when :audio_call, :call_handoff
          navigation = proc { start_call(chat, command.action) }
        when :calls
          navigation = proc { CallView.new(self, @hub).run(chat: chat) }
        when :open, :reply
          context = Diagnostics.current
          navigation = proc { ThreadView.new(@hub, self, chat).run(reply: command.action == :reply, open_context: context) }
        else
          apply_chat_action(command, step)
        end
      end
      navigation ? navigation.call : result
    end

    def check_chat_action!(command)
      chat = command.chat
      if command.generation != @hub.check_session
        @hub.diagnostics.detail(:inbox_check, :session_changed)
        raise Failure.new(:unavailable)
      end
      current = @inbox.chats[chat.key]
      reason = if !current
        :missing
      elsif current != chat
        :changed
      elsif @inbox.hidden?(chat.key)
        :hidden
      end
      @hub.diagnostics.detail(:inbox_check, reason || :ok, current: current == chat,
        expected_unread: chat.unread, actual_unread: current&.unread, group: chat.group)
      raise Failure.new(:unavailable) if reason
    end
    private :check_chat_action!

    def apply_chat_action(command, step)
      chat = command.chat
      service = NETWORKS.fetch(@hub.direct_network(chat), "Beeper")
      case command.action
      when :read
        last_id = chat.read_boundary
        @hub.diagnostics.detail(:read_check, chat.unread.positive? ? :ready : :no_unread,
          boundary: !!last_id, expected_unread: chat.unread, reminder: chat.reminder)
        return stop_action(step, :no_unread) unless chat.unread.positive?
        unless last_id
          source = @hub.thread_source(chat.key)
          history = source.empty_history(chat) if source.is_a?(WhatsApp)
          @hub.diagnostics.detail(:read_history, :pending, has_token: !!history&.read_token,
            recoverable: !!history&.can_recover_unread, can_request: !!history&.can_request)
          page = @hub.history(chat)
          state = page.items.empty? && !history&.read_token ? :no_history : :ok
          @hub.diagnostics.detail(:read_history, state,
            rows: page.items.size, empty: page.items.empty?, cursor: !!page.cursor, mine: page.items.last&.mine)
          check_chat_action!(command)
          if history&.read_token
            unless page.items.empty? && !page.cursor && source.current_empty_read?(chat, history)
              @hub.diagnostics.detail(:read_check, :changed, reason: :empty_changed, empty: page.items.empty?,
                cursor: !!page.cursor, has_token: true)
              raise Failure.new(:unavailable)
            end
            prompt = [Language.text("EGK has no messages from the conversation %{name}.") % { name: chat_name(chat) }]
            if history.can_recover_unread
              prompt << Language.text("Once you mark the conversation as read, EGK will no longer be able to retrieve the unread message from your phone.")
            end
            prompt << Language.text("Mark this conversation as read in WhatsApp?")
            return unless confirm_action(prompt.join(" "), step, :read_decision)
            check_chat_action!(command)
            empty = history
          elsif (last = page.items.last)
            unless last.time <= chat.time && (!whatsapp?(chat) || last.mine)
              @hub.diagnostics.detail(:read_check, :changed, reason: :boundary_changed,
                current: last.time <= chat.time, mine: last.mine)
              raise Failure.new(:unavailable)
            end
            last_id = last.id
          else
            step.result = :no_history
            return empty_read_hint(source, history)
          end
        end
        result = read_and_report(chat, last_id, empty, step)
        case result
        when 0 then alert(Language.text("Marked as read."))
        when Integer then alert(Language.text("Still unread. %{count}.") % { count: result })
        when :changed then alert(Language.text("The conversation has changed. Check the latest messages."))
        when :sync_failed then alert(Language.text("Could not synchronise the read status."))
        else alert(Language.text("No confirmation that the conversation was marked as read."))
        end
      when :unread
        return unless confirm_action(Language.text("Mark the conversation %{name} as unread in the messaging service?") % { name: chat_name(chat) }, step)
        check_chat_action!(command)
        @hub.mark_unread(chat)
        @hub.diagnostics.detail(:read_response, expected_unread: chat.unread, actual_unread: @inbox.chats[chat.key]&.unread)
        alert(Language.text("Marked as unread."))
      when :remote_mute
        value = !chat.muted
        seconds = nil
        if value && (network = @hub.direct_network(chat))
          seconds = mute_period(network, Language.text("Mute the conversation %{name} in %{service}") % { name: chat_name(chat), service: service })
          return stop_action(step, :cancelled) if seconds == :cancel
        else
          question = value ? Language.text("Mute the conversation %{name} in %{service}?") : Language.text("Unmute the conversation %{name} in %{service}?")
          prompt = question % { name: chat_name(chat), service: service }
          prompt += " " + Language.text("Beeper may not pass this change on to the original application.") unless @hub.direct_network(chat)
          return unless confirm_action(prompt, step)
        end
        check_chat_action!(command)
        @hub.set_muted(chat, value, seconds: seconds)
        @hub.diagnostics.detail(:inbox_decision, muted: value)
        alert(value ? Language.text("A request to mute the conversation has been sent.") : Language.text("A request to unmute the conversation has been sent."))
      when :chat_details then chat_details(chat)
      when :discard_draft
        return stop_action(step, :missing) unless @hub.drafts.key?(chat.key)
        before = @hub.drafts[chat.key].dup
        return unless confirm_action(Language.text("Delete the unsent draft from the conversation %{name}?") % { name: chat_name(chat) }, step)
        check_chat_action!(command)
        raise Failure.new(:unavailable) unless @hub.drafts[chat.key] == before
        @hub.save_draft(chat.key, "")
        alert(Language.text("Draft deleted."))
      when :lists then choose_chat_list([chat], command.generation)
      when :favourite
        add = !@inbox.lists.include?(:favourites, chat.key)
        @inbox.change_list(:favourites, [chat.key], add)
        @hub.diagnostics.detail(:inbox_decision, enabled: add)
        alert(add ? Language.text("Added to favourites in Elten for this session.") : Language.text("Removed from favourites in Elten."))
      when :network_pin
        raise Failure.new(:unavailable) if chat.network_pin.nil?
        question = chat.network_pin ? Language.text("Unpin the conversation %{name} on your %{service} account?") :
          Language.text("Pin the conversation %{name} on your %{service} account?")
        return unless confirm_action((question % { name: chat_name(chat), service: service }) + " " +
          Language.text("This change may appear on other devices. It will not affect pinning in Elten."), step)
        check_chat_action!(command)
        @hub.set_network_pin(chat, !chat.network_pin)
        @hub.diagnostics.detail(:inbox_decision, pinned: !chat.network_pin)
        alert(chat.network_pin ? Language.text("A request to unpin the conversation on your account has been sent.") : Language.text("A request to pin the conversation on your account has been sent."))
      when :pin
        value = !@inbox.pinned?(chat.key)
        @inbox.pin(chat.key, value)
        @hub.diagnostics.detail(:inbox_decision, pinned: value)
        alert(value ? Language.text("Conversation pinned in Elten.") : Language.text("Conversation unpinned."))
      when :remove
        question = Language.text("Hide the conversation %{name} in EGK? EGK will mute notifications for messages and calls linked to this conversation until you restore it manually. The history will remain in the messaging service.")
        return false unless confirm_action(question % { name: chat_name(chat) }, step)
        check_chat_action!(command)
        @hub.remove(chat)
        @hub.diagnostics.detail(:inbox_decision, hidden: true)
        alert(Language.text("Conversation hidden. To restore it, press %{modifier}+H in the “Hidden conversations” list.") % Communicator.shortcut_keys)
        true
      end
    end
    private :apply_chat_action

    def messenger_encryption(chat)
      return unless messenger?(chat)
      case @hub.thread_source(chat.key).end_to_end(chat)
      when true then Language.text("End-to-end encryption")
      when false then Language.text("No end-to-end encryption")
      else Language.text("No information about end-to-end encryption")
      end
    end

    def unread_label(chat, details: false)
      return Language.text("Marked as unread") if chat.reminder
      return Language.text("Unread in this conversation. %{count}") % { count: chat.unread } if chat.last_mine
      return Language.text("Unread messages. %{count}") % { count: chat.unread } if details
      Language.text("Unread %{count}") % { count: chat.unread }
    end

    def chat_details(chat)
      details = [chat_name(chat), chat.group ? Language.text("Group") : Language.text("One-to-one conversation")]
      details << messenger_encryption(chat)
      if telegram?(chat)
        client = @hub.thread_source(chat.key)
        details << client.group_call_info(chat) if client.respond_to?(:group_call_info)
      end
      details << Language.text("Read-only") if chat.readonly
      details << unread_label(chat, details: true)
      details << Language.text("Pinned in Elten") if @inbox.pinned?(chat.key)
      details << network_pin_label(chat) if chat.network_pin
      details << Language.text("Favourite in Elten") if @inbox.lists.include?(:favourites, chat.key)
      @inbox.lists.named.each do |list|
        details << filter_name(list) if @inbox.lists.include?(list, chat.key)
      end
      details << Language.text("Has a draft") if @hub.drafts.key?(chat.key)
      details << Language.text("Has bookmarks") if @inbox.bookmarked?(chat.key)
      details << Language.text("Muted in the messaging service") if chat.muted
      details << last_author(chat)
      details << delivery_label(chat, chat.last_status)
      details << chat.time.strftime("%d.%m.%Y, %H:%M") if chat.time.to_i > 0
      display_text(details.compact.join("\r\n"), header: Language.text("Conversation information"))
    end

    def network_pin_label(chat)
      whatsapp?(chat) ? Language.text("Pinned in WhatsApp") : Language.text("Pinned in Telegram")
    end

    def network_pin_action(chat)
      return if chat.network_pin.nil? || chat.title.empty?
      if whatsapp?(chat)
        chat.network_pin ? Language.text("Unpin conversation in WhatsApp") : Language.text("Pin conversation in WhatsApp")
      elsif telegram?(chat)
        chat.network_pin ? Language.text("Unpin conversation in Telegram") : Language.text("Pin conversation in Telegram")
      end
    end

    def mute_period(network, header)
      durations = NetworkMute::PERIODS.fetch(network)
      labels = { 900 => Language.text("15 minutes"), 3600 => Language.text("1 hour"), 28_800 => Language.text("8 hours"),
        86_400 => Language.text("Day"), 604_800 => Language.text("1 week"), nil => Language.text("Until unmuted") }
      index = choose_index(durations.map { |duration| labels.fetch(duration) }, header: header)
      index < 0 ? :cancel : durations.fetch(index)
    end

    def mute_options(chat)
      options = {}
      if @hub.connected?
        options[:remote_mute] = if whatsapp?(chat)
          chat.muted ? Language.text("Unmute conversation in WhatsApp") : Language.text("Mute conversation in WhatsApp")
        elsif telegram?(chat)
          chat.muted ? Language.text("Unmute conversation in Telegram") : Language.text("Mute conversation in Telegram")
        elsif messenger?(chat)
          chat.muted ? Language.text("Unmute conversation in Messenger") : Language.text("Mute conversation in Messenger")
        else
          chat.muted ? Language.text("Unmute conversation in Beeper") : Language.text("Mute conversation in Beeper")
        end
      end
      options
    end

    def diagnostic_options
      choices = { report: Language.text("EGK technical log") }
      choices[:bridge_test] = Language.text("Test the WhatsApp module offline without signing in")
      choices[:td_test] = Language.text("Test TDLib and the Telegram module offline without signing in")
      choices[:messenger_test] = Language.text("Check the Messenger module and key signature offline")
      choices[:environment] = Language.text("Test PKCE and the callback port locally without Beeper")
      choices[:probe] = Language.text("Test the local API and sign-in support without accessing any accounts")
      choices[:clear] = Language.text("Clear both technical logs")
      choices
    end

    def filter_name(key)
      case key
      when ChatList then return Language.text("My list. %{name}") % { name: key.name }
      when :favourites then return Language.text("Favourites")
      when Account then return account_label(key)
      when :unread then return Language.text("Unread only")
      when :drafts then return Language.text("With drafts")
      when :bookmarks then return Language.text("With bookmarks")
      when :network_pins then return Language.text("Pinned on the messaging service account")
      when :pinned then return Language.text("Pinned in Elten", :plural)
      when :groups then return Language.text("Groups")
      when :private then return Language.text("One-to-one conversations")
      when :muted then return Language.text("Muted")
      end
      NETWORKS.fetch(key, Language.text("All messaging services"))
    end

    private

    def stop_action(step, reason)
      step.result = reason
      nil
    end

    def confirm_action(prompt, step, point = :inbox_decision)
      @hub.diagnostics.detail(point, :pending)
      accepted = confirm(prompt)
      @hub.diagnostics.detail(point, accepted ? :confirmed : :cancelled)
      step.result = :cancelled unless accepted
      accepted
    end

    def refresh_inbox
      @hub.diagnostics.detail(:inbox_refresh, :pending, phase: :before, ready: @hub.ready?, rows: @inbox.chats.size,
        errors: @inbox.errors.size, more: @inbox.more?)
      result = @hub.refresh
      @hub.diagnostics.detail(:inbox_refresh, @inbox.errors.empty? ? :ok : :partial, phase: :after, ready: @hub.ready?,
        rows: @inbox.chats.size, errors: @inbox.errors.size, more: @inbox.more?)
      result
    end

    def show_older_chats(step)
      return stop_action(step, :skipped) unless @hub.ready? && @inbox.more?
      generation = @hub.generation
      previous = @inbox.visible.map(&:key) if @inbox.selection == :more
      @inbox.expand { refresh_inbox }
      return unless previous && generation == @hub.check_session
      keys = @inbox.visible.map(&:key)
      anchor = keys.index(previous.last)
      # New arrivals above the previous page are not the requested older chats.
      @inbox.selection = (anchor ? keys[anchor + 1] : (keys - previous).first) ||
        (@inbox.more? ? :more : keys.last)
    end

    def empty_read_hint(source, history)
      hints = [Language.text("No messages. The conversation was not marked as read.")]
      if source.is_a?(WhatsApp)
        @hub.diagnostics.record(:receipt, :unread_missing, network: :whatsapp)
        hints << if history&.can_recover_unread
          Language.text("In the message menu, choose “Retrieve the unread message from the phone”.")
        elsif history&.can_request
          Language.text("In the message menu, choose “Retrieve earlier messages from the phone”.")
        else
          Language.text("Check the conversation in WhatsApp on your phone.")
        end
      end
      hints << Language.text("%{modifier}+H hides the conversation in EGK and mutes notifications for messages and calls until you restore it.") % Communicator.shortcut_keys
      alert(hints.join(" "))
    end

    def read_and_report(chat, id, empty = nil, step = nil)
      network = chat.account.network
      @hub.diagnostics.detail(:read_request, :pending, network: network, expected_unread: chat.unread,
        boundary: !!id, has_token: !!empty, reminder: chat.reminder)
      result = empty ? @hub.mark_read(chat, nil, empty: empty) : @hub.mark_read(chat, id)
      outcome = case result
      when 0 then :ok
      when Integer then :partial
      when :changed, :sync_failed then result
      else :unconfirmed
      end
      step.result = outcome if step
      @hub.diagnostics.detail(:read_response, outcome, network: network, expected_unread: chat.unread,
        actual_unread: @inbox.chats[chat.key]&.unread, remaining: result.is_a?(Integer) ? result : nil)
      result
    rescue Failure => e
      @hub.diagnostics.detail(:read_response, e.reason, network: network, expected_unread: chat.unread,
        actual_unread: @inbox.chats[chat.key]&.unread, error: e)
      raise
    end

    def read_inbox(step)
      generation = @hub.check_session
      return stop_action(step, :not_ready) unless @hub.ready?
      if @inbox.more? || @inbox.errors.any?
        @inbox.expand(all: true) { refresh_inbox }
        raise Failure.new(:unavailable) unless generation == @hub.check_session
      end
      hidden = 0
      chats = @inbox.chats.values.select do |chat|
        next false unless chat.unread.positive?
        if @inbox.hidden?(chat.key)
          hidden += 1
          next false
        end
        true
      end
      @hub.diagnostics.detail(:read_batch, chats.empty? ? :no_unread : :ready,
        total: @inbox.chats.size, selected: chats.size, hidden_count: hidden, filtered: !!@inbox.filter,
        searched: !@inbox.search.empty?, more: @inbox.more?, errors: @inbox.errors.size)
      limits = inbox_read_limits
      if chats.empty?
        step.result = :no_unread
        return alert([Language.text("No unread conversations in the loaded inbox."), *limits].join(" "))
      end
      prompt = [Language.text("Mark all conversations loaded in the inbox as read? Number of conversations. %{count}.") % { count: chats.size }]
      if @inbox.filter || !@inbox.search.empty?
        prompt << Language.text("This includes conversations outside the current filter and search results.")
      end
      prompt.concat(limits)
      prompt << Language.text("Messaging services may send read receipts.")
      return unless confirm_action(prompt.join(" "), step, :read_decision)
      marked = 0
      errors = 0
      chats.each do |chat|
        if generation != @hub.check_session
          step.result = :session_changed
          break
        end
        # A count without an ID is not a boundary. Never resolve it from
        # fresh history after confirmation, which could include a new arrival.
        skipped = if chat.read_boundary.to_s.empty?
          :no_boundary
        elsif @inbox.hidden?(chat.key)
          :hidden
        elsif @inbox.chats[chat.key] != chat
          :changed
        end
        if skipped
          @hub.diagnostics.detail(:read_check, skipped, network: chat.account.network,
            expected_unread: chat.unread, actual_unread: @inbox.chats[chat.key]&.unread)
          next
        end
        marked += 1 if read_and_report(chat, chat.read_boundary) == 0
      rescue Failure => e
        errors += 1
        if [:interrupted, :busy, :timeout].include?(e.reason)
          step.result = e.reason
          break
        end
      end
      step.result ||= marked == chats.size ? :ok : :partial
      @hub.diagnostics.detail(:read_batch, step.result, total: chats.size, marked: marked,
        skipped: chats.size - marked, errors: errors)
      result = Language.text("Conversations marked as read in EGK. %{count}.") % { count: marked }
      result += " " + Language.text("Skipped or unconfirmed. %{count}.") % { count: chats.size - marked } if marked < chats.size
      alert(result)
    end

    def inbox_read_limits
      limits = []
      limits << Language.text("Hidden conversations will remain unchanged.") if @inbox.hidden.any?
      limits << Language.text("The list is incomplete. The limit is %{limit} conversations per account.") % { limit: Inbox::MAX_LIMIT } if @inbox.truncated?
      if @inbox.errors.any? || (@hub.connected? && @hub.configured.any? { |key| !@hub.connected_network?(key) })
        limits << Language.text("Some accounts are unavailable.")
      end
      limits
    end

    def main_choice(choices, selected)
      available = proc { @hub.ready? ? choices : choices.except(:filtered_inbox) }
      header = proc { Language.text("Elten Global Communicator. %{status}") % { status: connection_summary } }
      rows = available.call
      state = { keys: rows.keys }
      previous = @hub.connection_state
      list = ListBox.new(rows.values, keys: state[:keys], header: header.call,
        index: state[:keys].index(selected) || 0, quiet: true)
      back = Button.new(Language.text("Return to Elten"))
      form = Form.new([list, back], quiet: true)
      form.cancel_button = back
      result = nil
      list.on(:move) { state.delete(:review) }
      list.on(:focus) { state.delete(:review) }
      list.on(:select) do
        unless selection_ready?(list, state)
          @hub.diagnostics.detail(:inbox_select, Communicator.foreground? ? :review : :inactive,
            surface: :home, trigger: :select)
          next
        end
        result = state[:keys][list.index]
        form.resume
      end
      back.on(:press) { @hub.diagnostics.action(:close, surface: :home, trigger: :button) { form.resume } }
      bindings = EltenAPI::Controls::FormBindings.new
      bindings.timer(form, 0.5, repeat: true) do
        next if result
        current = @hub.connection_state
        if current != previous
          previous = current
          list.header = header.call
          rows = available.call
          replace_choices(list, state, rows) unless rows.keys == state[:keys]
        elsif state[:review] && form.fields[form.index].equal?(list)
          selection_ready?(list, state)
        end
      end
      Communicator.foreground? ? form.wait : form.wait_without_announcement
      result
    ensure
      bindings&.close
    end

    def search_chats(step)
      version = @hub.check_session
      return stop_action(step, :not_ready) unless @hub.ready?
      query = input_text(Language.text("Search loaded conversations by name, last sender, account or messaging service"),
        text: @inbox.search.dup, select_all: true, escapable: true, max_length: 120)
      return stop_action(step, :cancelled) unless query
      return stop_action(step, :session_changed) unless version == @hub.check_session
      @inbox.search = query
      count = @inbox.visible.size
      @hub.diagnostics.detail(:inbox_rows, searched: !@inbox.search.empty?, filtered: !!@inbox.filter, rows: count)
      alert(Language.text("Conversations found. %{count}") % { count: count }) unless @inbox.search.empty?
    end

    def filter(step)
      generation = @hub.check_session
      choices = [nil, :unread] + @inbox.enabled + (Inbox::FILTERS - [:unread]) + @inbox.lists.named + @inbox.account_filters
      choices.delete(:network_pins) unless @inbox.filter == :network_pins || @inbox.chats.values.any? { |chat| !chat.network_pin.nil? }
      labels = choices.map { |key| filter_name(key) }
      index = choose_index(labels, header: Language.text("Conversation filter"),
        start_index: choices.index(@inbox.filter) || 0)
      return stop_action(step, :cancelled) if index < 0
      return stop_action(step, :session_changed) if generation != @hub.check_session
      selected = choices[index]
      if selected.is_a?(Account) && !@inbox.account_filters.include?(selected)
        raise Failure.new(:unavailable)
      end
      @inbox.selection = nil if @inbox.filter != selected
      @inbox.filter = selected
      @hub.diagnostics.detail(:inbox_rows, filtered: !!selected, searched: !@inbox.search.empty?, rows: @inbox.visible.size)
      true
    end

    def diagnostics
      version = @hub.check_session
      loop do
        choices = diagnostic_options
        status = connection_status
        index = choose_index(choices.values, header: Language.text("Diagnostics. %{status}") % { status: status })
        break if index < 0 || version != @hub.check_session
        dispatch(choices.keys[index], surface: :home, trigger: :select)
      end
    end

    def diagnostic_action(key, step)
      case key
      when :report
        DiagnosticReport.new(@host).run
      when :messenger_test
        @hub.check_messenger
        alert(Language.text("Messenger module and key signature checked offline."))
      when :td_test
        @hub.check_telegram
        alert(Language.text("Checked the Telegram module, TDLib and the ability to write and delete temporary files."))
      when :bridge_test
        @hub.check_whatsapp
        alert(Language.text("The whatsmeow module is working. The file and the connection to Elten were checked without signing in."))
      when :environment
        @hub.check_environment
        alert(Language.text("Checked PKCE and verified that a local port could be opened. No connection to Beeper was made."))
      when :probe
        @hub.probe
        alert(Language.text("Beeper Desktop provides the required OAuth settings. No accounts were retrieved."))
      when :clear
        alert(@hub.diagnostics.clear ? Language.text("Logs cleared.") : Language.text("Could not remove all entries."))
      end
    end

    def connect
      auth_flow("beeper") { connect_beeper }
    end

    def connect_beeper
      if @hub.beeper? || @hub.beeper_networks.empty?
        return auth_event("beeper", :session, :auth_flow, :skipped, connected: @hub.beeper?)
      end
      version = @hub.check_session
      choices = [Language.text("Sign in through your browser and approve access in Beeper Desktop"),
        Language.text("Enter a token manually for this session"), Language.text("Connection diagnostics")]
      method = choose_index(choices, header: Language.text("Connection to Beeper Desktop"))
      return auth_event("beeper", :method, :auth_dialog, :cancelled) if method < 0
      return unless auth_current?("beeper", :method, version)
      if method == 2
        auth_event("beeper", :method, :auth_dialog, :skipped, action: :diagnostics)
        return diagnostics
      end
      auth_event("beeper", method == 0 ? :browser : :token, :auth_dialog, :confirmed, phase: :before)
      warning = [Communicator.beeper_limits, Communicator.use_at_own_risk]
      warning << Communicator.meta_warning if (@hub.beeper_networks & %w[whatsapp messenger]).any?
      warning << Language.text("Granting permission may give EGK access to all your Beeper accounts. EGK will only show the selected networks with a local connection. Continue?")
      return unless auth_confirm("beeper", :consent, warning.join(" "), version)
      if method == 0
        @hub.login do |url|
          opened = platform_open_url(url)
          auth_event("beeper", :browser, :auth_browser, opened ? :ok : :open_failed)
          opened
        end
      else
        return unless manual_login(version)
      end
      auth_event("beeper", :session, :auth_flow, :ready)
      alert(Language.text("Connected to Beeper Desktop."))
    end

    def manual_login(version)
      secret = auth_secret("beeper", :token, version, Language.text("Beeper Desktop local API token for this session"), max_length: 4096)
      return unless secret
      return auth_event("beeper", :token, :auth_validation, :credentials, issue: :empty) if secret.empty?
      auth_event("beeper", :token, :auth_submit, :start)
      @hub.manual(secret)
    ensure
      Secrets.erase(secret)
    end
  end
end
