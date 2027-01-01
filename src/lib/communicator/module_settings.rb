module Communicator
  class ModuleSettings
    include MediaStorageSettings

    def initialize(host, view)
      @host, @view = host, view
      @hub = host.hub
      @log = @hub.diagnostics
      @inbox = @hub.inbox
      @category_index = 0
    end

    def run
      loop do
        wait_for_settings
        break unless @action && current?
        @view.dispatch(@action) unless @action == :redraw
        break if @close_after_action
      end
    end

    private

    def wait_for_settings
      # Only bind the form's own callbacks. Timers may run unrelated work during wait.
      @log.detail(:settings_form, :start, trigger: :open) { |context| @form_trace = context }
      form = build_form
      refresh_media_usage
      log_page(:open)
      bindings = EltenAPI::Controls::FormBindings.new
      heading = Sounds.mute_status
      bindings.timer(form, 0.5, repeat: true) do
        # Form#replace_fields can speak a new focus even without an explicit
        # call to #focus. Leave the old state pending until Elten is active.
        next unless Communicator.foreground? && current?
        update_media_usage
        state = @hub.connection_state
        current_heading = Sounds.mute_status
        next if @connections == state && heading == current_heading
        @log.detail(:settings_form, :changed, context: @form_trace, trigger: :timer, changed: @connections != state,
          muted: !current_heading.nil?)
        form.fields.first.header = category_header
        @refresh_fields.call if @connections != state
        heading = current_heading
      end
      Communicator.foreground? ? form.wait : form.wait_without_announcement
      @log.detail(:settings_form, :completed, context: @form_trace, action: @action, current: @session_revision == @hub.session_revision)
    rescue StandardError => e
      @log.detail(:settings_form, @log.trace_error(e), context: @form_trace, error: e)
      raise
    ensure
      close_usage_task
      bindings&.close
    end

    def category_header
      [ Language.text("Settings. %{status}. Category") % { status: @view.connection_summary }, Sounds.mute_status ].compact.join(". ")
    end

    def log_page(trigger)
      # The module pages occupy the slots between General and Connection.
      network = NETWORKS.keys[@category_index - 1] if @category_index.positive?
      section = if @category_index.zero?
        :general
      elsif network
        :module
      else
        %i[connection audio transcription media_storage diagnostics developer][@category_index - NETWORKS.size - 1]
      end
      @log.detail(:settings_page, context: @form_trace, trigger: trigger, section: section, network: network,
        count: @form.fields.size)
    end

    def watch(control, setting, network = nil, refresh: false)
      return unless control
      control.on(control.is_a?(CheckBox) ? :change : :move) do
        @log.detail(:settings_change, :changed, context: @form_trace, setting: setting, network: network)
        @refresh_fields.call if refresh
      end
    end

    def watch_changes
      watch(@widget, :widget, refresh: true)
      { hide_empty_widget: @hide_empty_widget, newest_first: @message_order, thread_updates: @thread_updates,
        interface_language: @interface_language, previews: @privacy, show_changes: @show_changes, unread_sound: @unread_sound, voice_autoplay: @voice_autoplay,
        custom_without_theme: @sound_settings.custom_option,
        engine: @engine, model: @model, language: @language, enter_transcript: @enter_transcript,
        inline_transcript: @inline_transcript, media_limit: @media_limit,
        media_days: @media_days }.each { |setting, control| watch(control, setting) }
      watch(@wa_auto, :wa_auto, "whatsapp")
      watch(@wa_prefetch, :whatsapp_voice_prefetch, "whatsapp")
      watch(@wa_typing, :wa_typing, "whatsapp")
      watch(@wa_muted_mentions, :wa_muted_mentions, "whatsapp")
      watch(@ms_auto, :ms_auto, "messenger")
      @modules.each do |network, page|
        watch(page[:enabled], :enabled, network, refresh: true)
        watch(page[:notify], :notify, network, refresh: true)
        watch(page[:route], :routes, network, refresh: true)
        %i[foreground group_calls unread].each { |setting| watch(page[setting], setting, network) }
      end
    end

    def build_form
      @session_revision = @hub.session_revision
      @connections = @hub.connection_state
      @action = nil
      @close_after_action = false
      @buttons = {}
      @widget = CheckBox.new(Language.text("Conversations widget on the home screen"), checked: @hub.visible?)
      @hide_empty_widget = CheckBox.new(Language.text("Hide the widget when there are no unread messages in the loaded conversations"),
        checked: @hub.hide_empty_widget)
      @message_order = choice(Language.text("Message order in conversations"), @hub.newest_first? ? 0 : 1,
        [Language.text("Newest first"), Language.text("Oldest first")])
      @thread_updates = choice(Language.text("Announcements in an open conversation"), NotificationPreferences::THREAD_UPDATES.index(@hub.thread_updates),
        [Language.text("No announcements"), Language.text("New messages only"), Language.text("New messages, reactions, typing and voice recording indicators")])
      @privacy = choice(Language.text("Notification content for all messaging services"), @hub.previews.empty?,
        [Language.text("Read out the full notification, for example WhatsApp, Justyna, I'll pop round on Saturday"),
          Language.text("Keep notification details private, for example WhatsApp, new message")])
      @interface_language = choice(Language.text("EGK language"), Language::OPTIONS.index(@hub.interface_language),
        [Language.text("Use Elten’s language"), "English", "Polski"])
      @show_changes = CheckBox.new(Language.text("Show the change log after an update"), checked: @hub.show_changes?)
      @unread_sound = CheckBox.new(Language.text("Play the new content sound for unread conversations"), checked: @hub.unread_sound?)
      @voice_autoplay = choice(Language.text("Automatically download and play voice messages in WhatsApp, Messenger and Telegram"),
        Hub::VOICE_MODES.index(@hub.voice_autoplay), [Language.text("Use Elten's settings"), Language.text("Never"),
          Language.text("When no transcript is available"), Language.text("Always")])
      @wa_auto = CheckBox.new(Language.text("Resume the WhatsApp session when Elten starts and after a connection loss"), checked: @hub.wa_auto)
      @ms_auto = CheckBox.new(Language.text("Resume the Messenger session when Elten starts and after a connection loss"), checked: @hub.ms_auto)
      @wa_typing = CheckBox.new(Language.text("Let others know when I am typing or recording a voice message in WhatsApp"), checked: @hub.wa_typing)
      @wa_muted_mentions = CheckBox.new(Language.text("Notify me when someone mentions me in a muted WhatsApp group"), checked: @hub.wa_muted_mentions)
      @wa_prefetch = CheckBox.new(Language.text("Download new WhatsApp voice messages into memory in the background without playing them"), checked: @hub.whatsapp_voice_prefetch)
      @sound_settings = SoundSettings.new(@host, @hub.sounds, context: @form_trace) { @form.focus if Communicator.foreground? }
      @modules = NETWORKS.to_h { |key, name| [key, network_fields(key, name)] }
      channel = EditBox.new(Language.text("Release channel"), text: Language.text("Beta"), type: EditBox::Flags::ReadOnly, detect_text_links: false)
      @general = [@unread_sound, @interface_language, @show_changes, channel, @voice_autoplay,
        @privacy, @message_order, @thread_updates, @sound_settings.custom_option]
      @pages = {}
      refresh_pages
      @audio = AudioDevices.new(@hub, context: @form_trace) { @form.focus if Communicator.foreground? }
      @pages[Language.text("Audio devices")] = @audio
      @pages[Language.text("Transcription")] = transcription_fields
      @pages[Language.text("Media storage")] = media_storage_fields
      @pages[Language.text("Connection diagnostics")] = @view.diagnostic_options.map { |key, label| action_button(key, label) }
      @pages[Language.text("Developer settings")] = DeveloperSettings.new(@host, context: @form_trace) { current? }.fields
      @original = values
      category = ListBox.new(@pages.keys, header: category_header, index: @category_index, quiet: true)
      apply = Button.new(Language.text("Apply"))
      ok = Button.new(Language.text("OK"))
      cancel = Button.new(Language.text("Cancel"))
      fields = proc do
        page = @pages.values.fetch(category.index)
        [category] + (page.equal?(@audio) ? @audio.fields : page) + [apply, ok, cancel]
      end
      @form = Form.new(fields.call, quiet: true)
      @form.cancel_button = cancel
      @form.accept_button = ok
      @refresh_fields = proc do
        @connections = @hub.connection_state
        refresh_pages
        updated = fields.call
        current = @form.fields[@form.index]
        # If the focused field disappears, land on the module switch, never on a new action.
        reset = @modules.values.any? { |page| updated[1].equal?(page[:enabled]) } &&
          updated.none? { |control| control.equal?(current) }
        @form.index = updated[1] if reset
        @form.replace_fields(updated, fallback: :first)
        @form.focus if reset
      end
      watch_changes
      category.on(:move) do
        @category_index = category.index
        @form.replace_fields(fields.call)
        refresh_media_usage
        log_page(:select)
      end
      apply.on(:press) { save_settings(close: false) }
      # Elten fires :select on the list, then presses the form's accept
      # button in the same update. Do not move focus before that second step.
      enter_category = false
      category.on(:select) { enter_category = true }
      ok.on(:press) do
        if enter_category
          enter_category = false
          @form.index = @form.fields[1]
          @form.focus
        else
          save_settings(close: true)
        end
      end
      cancel.on(:press) do
        next unless current?
        changed = values != @original
        discard = !changed || confirm_change(:discard, Language.text("Discard unsaved changes to settings?"))
        @log.detail(:settings_form, discard ? :cancelled : :resumed, context: @form_trace, changed: changed, phase: :cancel)
        @form.resume if discard
      end
      @form
    end

    def save_settings(close:)
      connected = [@hub.whatsapp?, @hub.beeper?, @hub.telegram?, @hub.messenger?]
      enabled = @hub.configured
      previous_routes = @hub.routes
      previous_language = @hub.interface_language
      return unless save(trigger: close ? :submit : :button)
      added = @hub.configured - enabled
      action = if added.size == 1 && @hub.direct?(added.first)
        case added.first
        when "whatsapp" then :pair_whatsapp unless @hub.whatsapp? || @hub.resuming_whatsapp? || (@hub.wa_auto && @hub.saved_whatsapp?)
        when "telegram" then :connect_telegram unless @hub.telegram?
        when "messenger" then :connect_messenger unless @hub.messenger? || @hub.resuming_messenger? || (@hub.ms_auto && @hub.saved_messenger?)
        end
      end
      if action
        @close_after_action = close
        finish(action)
      elsif close
        @form.resume
      else
        refresh_media_usage
        alert(Language.text("Settings saved."))
        finish(:redraw) if previous_language != @hub.interface_language || previous_routes != @hub.routes || enabled != @hub.configured ||
          connected != [@hub.whatsapp?, @hub.beeper?, @hub.telegram?, @hub.messenger?]
      end
    end

    def refresh_pages
      general = [@widget]
      general << @hide_empty_widget if @widget.checked
      @pages[Language.text("General")] = general.concat(@general)
      NETWORKS.each do |key, name|
        page = @modules.fetch(key)
        fields = [page[:enabled]]
        if page[:enabled].checked
          fields << page[:route] if page[:route]
          fields.concat(module_actions(key))
          fields << page[:notify]
          fields.concat(notification_fields(key, page)) if page[:notify].checked
          fields << page[:unread]
          unless via_beeper?(key)
            fields.push(@wa_auto, @wa_typing, @wa_prefetch) if key == "whatsapp"
            fields << @ms_auto if key == "messenger"
          end
        end
        @pages[name] = fields
      end
      @pages[Language.text("Connections")] = connection_fields
    end

    def notification_fields(key, page)
      kinds = NotificationPreferences.available(key, beeper: via_beeper?(key))
      if page[:kinds] != kinds
        page[:kinds] = kinds
        list = ListBox.new(kinds.map { |kind| NotificationPreferences.label(kind, network: key) },
          header: Language.text("Notification types"), keys: kinds, index: 0, flags: ListBox::Flags::MultiSelection, quiet: true)
        list.select_multiselection_indices(kinds.each_index.select { |index| page[:selected].include?(kinds[index]) })
        list.on(:multiselection_changed) do
          page[:selected] = (page[:selected] - kinds) + kinds.values_at(*list.multiselections)
          @log.detail(:settings_change, :changed, context: @form_trace, network: key, setting: :types,
            selected: list.multiselections.size)
          @refresh_fields.call
        end
        list.on(:move) { @refresh_fields.call }
        page[:types] = list
      end
      list = page[:types]
      fields = [list]
      kind = kinds[list.index]
      fields.concat(@sound_settings.for_kind(key, kind)) if page[:selected].include?(kind)
      selected = kinds & page[:selected]
      fields << @wa_muted_mentions if key == "whatsapp" && !via_beeper?(key) && selected.include?("mention")
      if selected.include?("ring")
        fields << page[:group_calls] if %w[whatsapp messenger].include?(key)
        fields << page[:foreground]
      end
      fields
    end

    def module_actions(key)
      if via_beeper?(key)
        return [beeper_action(key), download_action]
      end
      case key
      when "telegram"
        actions = [telegram_action]
        if TelegramVoiceLibrary.optional?(Communicator.binary_target)
          actions << action_button(:telegram_voice, Language.text("Telegram voice call library"))
        end
        actions
      when "messenger"
        actions = [messenger_action]
        if @hub.messenger? && @hub.messenger_needs_pin?
          actions << action_button(:restore_messenger_history, Language.text("Restore Messenger history using the backup PIN"))
        elsif !@hub.messenger? && !@hub.resuming_messenger? && @hub.saved_messenger?
          actions << action_button(:forget_messenger, Language.text("Remove Messenger keys and history from this computer"))
        end
        actions
      when "whatsapp"
        actions = [whatsapp_action]
        if !@hub.whatsapp? && !@hub.resuming_whatsapp? && @hub.saved_whatsapp?
          actions << action_button(:forget_whatsapp, Language.text("Remove WhatsApp keys and history from this computer"))
        end
        actions
      end
    end

    def via_beeper?(key)
      !@modules[key][:route] || @modules[key][:route].index == 1
    end

    def transcription_fields
      options = @hub.transcription
      @engine = choice(Language.text("Local speech recognition"), Whisper::ENGINES.index(options["engine"]),
        [Language.text("Automatic"), "whisper.cpp", "faster-whisper"])
      @model = choice(Language.text("Model"), Whisper::SIZES.index(options["size"]),
        [Language.text("Base"), Language.text("Tiny, fastest"), Language.text("Small, more accurate")])
      @language = choice(Language.text("Recording language"), Whisper::LANGUAGES.index(options["language"]),
        [Language.text("Detect automatically"), Language.text("Polish"), Language.text("English"), Language.text("German"), Language.text("Ukrainian"),
          Language.text("Spanish"), Language.text("French"), Language.text("Italian"), Language.text("Russian"), Language.text("Czech"), Language.text("Portuguese")])
      @enter_transcript = CheckBox.new(Language.text("Enter opens the voice message transcript. Space still plays the message."), checked: options["enter"])
      @inline_transcript = CheckBox.new(Language.text("Show available transcripts in the message list"), checked: options["inline"])
      python = Button.new(Language.text("Select a local Python installation with faster-whisper 1.2.1"))
      python.on(:press) do
        @log.with_context(@form_trace) do
          @engine.index = Whisper::ENGINES.index("faster") if current? && FasterWhisper.select(self, @host)
        end
        @form.focus if Communicator.foreground?
      end
      revoke = Button.new(Language.text("Withdraw consent to use Python and remove the saved path"))
      revoke.on(:press) { @log.with_context(@form_trace) { FasterWhisper.revoke(self, @host) if current? } }
      [@engine, @model, @language, @enter_transcript, @inline_transcript, python, revoke]
    end

    def choice(label, initial, options)
      initial = initial ? 1 : 0 unless initial.is_a?(Integer)
      ListBox.new(options, header: label, index: initial, quiet: true)
    end

    def network_fields(key, name)
      fields = {}
      fields[:enabled] = CheckBox.new(Language.text("Enable %{name}") % { name: name }, checked: @hub.configured.include?(key))
      fields[:notify] = CheckBox.new(Language.text("Enable notifications"), checked: @hub.notifications.enabled.include?(key))
      fields[:selected] = @hub.notifications.types.fetch(key)
      fields[:foreground] = choice(Language.text("Restore the Elten window on an incoming call"), NotificationPreferences::CALL_WINDOWS.index(@hub.window_modes[key]),
        [Language.text("Same as in Elten", :preference), Language.text("Yes"), Language.text("No")])
      fields[:group_calls] = choice(Language.text("Group calls"), NotificationPreferences::GROUP_CALLS.index(@hub.group_calls[key]),
        [Language.text("Same as in Elten", :preference), Language.text("Notification only"), Language.text("Ringtone and window")])
      fields[:unread] = choice(Language.text("Conversations to display"), @inbox.unread_networks.include?(key),
        [Language.text("All"), Language.text("Unread only")])
      if @hub.direct_available?(key)
        direct = case key
        when "whatsapp" then Language.text("Directly via whatsmeow")
        when "telegram" then Language.text("Directly via TDLib")
        when "messenger" then Language.text("Directly via Messagix (experimental)")
        end
        fields[:route] = choice(Language.text("Connection method"), @hub.routes[key] == "beeper",
          [direct, Language.text("Via Beeper Desktop")])
      end
      fields
    end

    def whatsapp_action
      return action_button(:cancel_wa_resume, Language.text("Cancel resuming the WhatsApp session")) if @hub.resuming_whatsapp?
      return action_button(:leave_whatsapp, Language.text("Unlink this device from WhatsApp")) if @hub.whatsapp?
      action_button(:pair_whatsapp, @hub.saved_whatsapp? ? Language.text("Resume the saved WhatsApp connection") : Language.text("Pair WhatsApp using a phone number"), "whatsapp")
    end

    def telegram_action
      return action_button(:leave_telegram, Language.text("Sign out of Telegram")) if @hub.telegram?
      action_button(:connect_telegram, Language.text("Connect to Telegram via TDLib"), "telegram")
    end

    def messenger_action
      return action_button(:cancel_ms_resume, Language.text("Cancel resuming the Messenger session")) if @hub.resuming_messenger?
      return action_button(:leave_messenger, Language.text("Disconnect Messenger")) if @hub.messenger?
      label = @hub.saved_messenger? ? Language.text("Resume the saved Messenger connection") : Language.text("Connect to Messenger via Messagix")
      action_button(:connect_messenger, label, "messenger")
    end

    def download_action
      action_button(:download_beeper, Language.text("Download Beeper Desktop from the official website"))
    end

    def connected_via_beeper?(network)
      @hub.beeper? && @hub.connected_network?(network) && @hub.routes[network] == "beeper"
    end

    def beeper_action(network)
      if connected_via_beeper?(network)
        action_button(:leave_beeper, Language.text("Disconnect all Beeper Desktop accounts"))
      else
        label = Language.text("Connect to %{service} via Beeper Desktop") % { service: NETWORKS.fetch(network) }
        action_button(:connect, label, network)
      end
    end

    def connection_fields
      fields = []
      fields << whatsapp_action unless via_beeper?("whatsapp")
      fields << telegram_action unless via_beeper?("telegram")
      fields << messenger_action unless via_beeper?("messenger")
      if @hub.beeper?
        fields << action_button(:leave_beeper, Language.text("Disconnect all Beeper Desktop accounts"))
        pending = @modules.any? { |key, page| page[:enabled].checked && via_beeper?(key) && !connected_via_beeper?(key) }
        fields << action_button(:connect, Language.text("Add selected Beeper Desktop accounts")) if pending
      else
        fields << action_button(:connect, Language.text("Connect selected messaging services via Beeper Desktop"))
      end
      fields << download_action
      fields
    end

    def action_button(key, label, network = nil)
      # Form#replace_fields retains focus by control identity across background updates.
      id = [key, label, network]
      return @buttons[id] if @buttons.key?(id)
      button = Button.new(label)
      button.on(:press) do
        next unless current?
        @log.detail(:settings_form, :start, context: @form_trace, trigger: :button, action: key, network: network)
        if @connections != @hub.connection_state
          @refresh_fields.call
          unless @form.fields.include?(button)
            @log.detail(:settings_form, :stale, context: @form_trace, action: key, network: network)
            next
          end
        end
        if network && !@modules[network][:enabled].checked
          next unless confirm_change(:settings_apply, Language.text("Enable %{service} and save settings before connecting?") %
            { service: NETWORKS.fetch(network) }, network)
          @modules[network][:enabled].checked = true
          unless save
            @modules[network][:enabled].checked = false
            @log.detail(:settings_change, :cancelled, context: @form_trace, setting: :enabled, network: network, restored: true)
            next
          end
        elsif values != @original
          prompt = network ? Language.text("Save changes and connect to %{service}?") % { service: NETWORKS.fetch(network) } :
            Language.text("Apply changes to settings before proceeding?")
          next unless confirm_change(:settings_apply, prompt, network) && save
        end
        if key == :connect && @hub.beeper_networks.empty?
          @log.detail(:settings_form, :not_ready, context: @form_trace, action: key, route: :beeper, networks: 0)
          alert(Language.text("First enable at least one messaging service for Beeper Desktop accounts."))
          @category_index = 1
          finish(:redraw)
        elsif key == :connect && @hub.beeper?
          finish(:extend_beeper)
        else
          finish(key)
        end
      end
      @buttons[id] = button
    end

    def finish(action)
      @action = action
      @form.resume
    end

    def current?
      return true if @session_revision == @hub.session_revision
      @log.detail(:settings_form, :session_changed, context: @form_trace)
      @action = nil
      alert(Language.text("The session has changed. Reopen settings."))
      @form.resume
      false
    end

    def values
      routes = NETWORKS.keys.to_h { |key| [key, via_beeper?(key) ? "beeper" : "direct"] }
      state = { interface_language: Language::OPTIONS.fetch(@interface_language.index), routes: routes, wa_auto: @wa_auto.checked, ms_auto: @ms_auto.checked, wa_typing: @wa_typing.checked,
        widget: @widget.checked, unread_sound: @unread_sound.checked, show_changes: @show_changes.checked, sounds: @sound_settings.values }
      state[:enabled] = @modules.keys.select { |key| @modules[key][:enabled].checked }
      state[:audio] = @audio.value
      state[:call_preferences] = @audio.call_preferences
      state[:hide_empty_widget] = @hide_empty_widget.checked
      state[:newest_first] = @message_order.index.zero?
      state[:thread_updates] = NotificationPreferences::THREAD_UPDATES.fetch(@thread_updates.index)
      state[:custom_without_theme] = @sound_settings.custom_option.checked
      state[:voice_autoplay] = Hub::VOICE_MODES.fetch(@voice_autoplay.index)
      state[:whatsapp_voice_prefetch] = @wa_prefetch.checked
      state[:wa_muted_mentions] = @wa_muted_mentions.checked
      state[:media_storage] = media_storage_values
      state[:transcription] = { "engine" => Whisper::ENGINES.fetch(@engine.index), "size" => Whisper::SIZES.fetch(@model.index),
        "language" => Whisper::LANGUAGES.fetch(@language.index), "enter" => @enter_transcript.checked, "inline" => @inline_transcript.checked }
      state[:notify] = @modules.keys.select { |key| @modules[key][:notify].checked }
      state[:types] = @modules.to_h { |key, page| [key, NotificationPreferences.all(key) & page[:selected]] }
      state[:previews] = @privacy.index.zero? ? NETWORKS.keys : []
      state[:foreground] = @modules.to_h { |key, page| [key, NotificationPreferences::CALL_WINDOWS.fetch(page[:foreground].index)] }
      state[:group_calls] = @modules.to_h { |key, page| [key, NotificationPreferences::GROUP_CALLS.fetch(page[:group_calls].index)] }
      state[:unread] = @modules.keys.select { |key| @modules[key][:unread].index == 1 }
      state
    end

    def confirm_change(reason, prompt, network = nil)
      context = Diagnostics.current || @form_trace
      @log.detail(:settings_confirm, :start, context: context, reason: reason, network: network)
      accepted = confirm(prompt)
      @log.detail(:settings_confirm, accepted ? :confirmed : :declined, context: context, reason: reason, network: network)
      accepted
    end

    def save(trigger: :dispatch)
      @log.with_context(@form_trace) do
        @log.action(:settings, surface: :settings, trigger: trigger) do |step|
          result = apply_changes
          step.result = result
          @log.detail(:settings_save, result, applied: result == :ok)
          %i[ok skipped].include?(result)
        end
      end
    rescue Failure => e
      alert(@view.error_text(e.reason))
      false
    rescue IOError, SystemCallError
      alert(Language.text("Could not save settings."))
      false
    end

    def apply_changes
      return :session_changed unless current?
      state = values
      changed_keys = state.keys.select { |key| state[key] != @original[key] }
      @log.detail(:settings_save, :start, changes: changed_keys.size, networks: state[:enabled].size)
      return :skipped if changed_keys.empty?
      changed_keys.each do |key|
        @log.detail(:settings_change, :pending, setting: key == :audio ? :voice_output : key)
      end
      changed = @hub.configured.select { |key| state[:routes][key] != @hub.routes[key] }
      removed = (@hub.configured - state[:enabled]) | changed
      if @hub.whatsapp? && removed.include?("whatsapp")
        other_drafts = (removed - ["whatsapp"]) & @hub.draft_networks
        prompt = if other_drafts.empty?
          Language.text("Disconnect WhatsApp and delete its drafts? The keys and history will remain on this computer.")
        else
          names = ["whatsapp", *other_drafts].map { |key| NETWORKS.fetch(key) }
          Language.text("Disconnect the selected modules (%{names}) and delete their unsent drafts? WhatsApp keys and history will remain on this computer.") %
            { names: names.join(", ") }
        end
        return :declined unless confirm_change(:disconnect, prompt, "whatsapp")
      elsif !removed.empty?
        if @hub.connected? && state[:enabled].empty?
          return :declined unless confirm_change(:last_module, Language.text("Disable the last module, disconnect and delete drafts from this session?"))
        elsif removed.intersect?(@hub.draft_networks)
          return :declined unless confirm_change(:drafts, Language.text("Disconnect the modules being changed and delete their unsent drafts?"))
        end
      end
      return :session_changed unless current?
      preferences = NotificationPreferences.new(state[:notify], state[:types])
      active_sounds = (state[:enabled] & state[:notify]).flat_map do |network|
        (state[:types][network] & NotificationPreferences.available(network, beeper: via_beeper?(network))).map do |kind|
          Sounds.key(network, kind)
        end
      end
      saved_sounds = @sound_settings.save(active_sounds)
      return :missing unless saved_sounds
      refresh = changed_keys.include?(:interface_language) || state[:widget] != @hub.visible? || state[:hide_empty_widget] != @hub.hide_empty_widget
      @audio.apply do |output|
        @hub.configure(state[:enabled], state[:widget], state[:notify], unread_only: state[:unread],
          interface_language: state[:interface_language],
          group_calls: state[:group_calls], hide_empty_widget: state[:hide_empty_widget], call_preferences: state[:call_preferences],
          newest_first: state[:newest_first], thread_updates: state[:thread_updates], custom_without_theme: state[:custom_without_theme],
          routes: state[:routes], preferences: preferences, foreground_calls: state[:foreground], previews: state[:previews],
          wa_auto: state[:wa_auto], ms_auto: state[:ms_auto], wa_typing: state[:wa_typing], sounds: saved_sounds,
          voice_autoplay: state[:voice_autoplay],
          whatsapp_voice_prefetch: state[:whatsapp_voice_prefetch],
          wa_muted_mentions: state[:wa_muted_mentions],
          transcription: state[:transcription], media_storage: state[:media_storage],
          unread_sound: state[:unread_sound], show_changes: state[:show_changes], voice_output: output)
      end
      @original = values
      @log.detail(:settings_apply, :ok, applied: true, phase: :apply)
      @host.registration.refresh_ui! if refresh
      @log.detail(:settings_apply, refresh ? :ok : :skipped, setting: :widget, phase: :finish)
      :ok
    end
  end
end
