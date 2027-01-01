module Communicator
  class Hub
    include ConnectionRoutes
    include ConnectionProblems
    include SessionResume
    include DirectConnection
    include MessageReads
    include MessageNotices
    include TelegramConnection
    include MessengerDiagnostics
    include MessengerConnection
    include NewConversation
    include GroupManagement
    include Forwarding
    include MessageDeletion
    include ScheduledMessages
    include PhoneCalls
    include LiveCalls


    attr_reader :sounds, :voice_output, :voice_autoplay, :release_history, :notifications, :whatsapp_voice_prefetch
    include InterruptedDrafts

    attr_reader :inbox, :drafts, :generation, :diagnostics
    attr_reader :active, :transcription, :call_preferences, :thread_updates, :hide_empty_widget
    attr_reader :media_storage, :media_cache

    def transcriber
      Whisper.new(@host, @transcription)
    end

    def active=(key)
      @typing_skip = nil
      @typing_task&.cancel
      @typing_task&.close
      @typing_task = nil
      @active = key
      @active_reaction = nil
      @background_preview = nil
      @reaction_notices.delete(key)&.revoke if key
      @watch = @live_page = nil
    end

    def typing?(chat)
      return false unless chat.key == @active && connected?
      client = @source.for_network(chat.account.network)
      client.respond_to?(:typing?) && client.typing?(chat)
    end

    def recording_voice?(chat)
      return false unless chat.key == @active && direct_network(chat) == "whatsapp"
      client = thread_source(chat.key)
      client.respond_to?(:recording_voice?) && client.recording_voice?(chat)
    end

    def typing(chat, cancel: false, recording: false)
      check_session
      return unless connected? && @active == chat.key
      log = @diagnostics
      network = direct_network(chat)
      wa = network == "whatsapp" && @wa_typing
      reason = if chat.readonly then :readonly
      elsif !@inbox.chats[chat.key]&.same_thread?(chat) then :wrong_thread
      elsif network == "whatsapp" && !wa then :disabled
      elsif !wa && !(network == "telegram" && !cancel && !recording) then :unsupported
      elsif !recording && @typing_task && !@typing_task.done? then :worker_busy
      end
      if reason
        unless @typing_skip == [reason, cancel]
          log.detail(:typing_state, :skipped, network: chat.account.network, reason: reason, cancelled: cancel)
          @typing_skip = [reason, cancel]
        end
        return
      end
      @typing_skip = nil
      @typing_task&.cancel if recording
      @typing_task&.close
      client = @source.for_network(network)
      parent = nil
      log.detail(:typing_state, :queued, network: network, cancelled: cancel, timeout_ms: 5000) { |context| parent = context }
      @typing_task = DiagnosticWorker.start(:typing, context: parent, timeout: 5) do |token|
        log.with_context(parent) do
          log.observe(:typing_state, network: network, phase: :execute, cancelled: cancel) do
            wa ? client.typing(chat, token, cancel: cancel, recording: recording) : client.typing(chat, token)
          end
        end
      end
      true
    rescue StandardError => e
      log&.detail(:typing_state, log.trace_error(e), network: network, phase: :enqueue, error: e, context: parent)
      raise
    end

    def watch_history(chat, items, cursor)
      return unless connected? && @active == chat.key
      client = thread_source(chat.key)
      client.watch_history(chat, items) if client.is_a?(Telegram)
      @next_poll = 0 unless @watch
      @watch = LiveHistory.new(chat, items, cursor)
      @live_page = nil
    end

    def take_live_page(key)
      return unless key == @active
      page = @live_page
      @live_page = nil
      page
    end

    def initialize(host)
      @host = host
      VoiceRecorder.cleanup(host) if host.respond_to?(:cache_path)
      @transfer_cleanup = AttachmentTransfer.setup_cleanup(host)
      @diagnostics = Diagnostics.new(host)
      @interrupted_drafts = {}
      @missing_draft_accounts = []
      @draft_revisions = Hash.new(0)
      @voice_drafts = {}
      @inbox = Inbox.new { |key| @drafts.key?(key) || @voice_drafts.key?(key) }
      @notices = {}
      @reaction_notices = {}
      @resume_markers = {}
      @notice_polls = {}
      @calls = CallHistory.new
      @call_alerts = CallAlerts.new(@host)
      @read_queue = {}
      @drafts = {}
      @generation = 0
      @session_revision = 0
      @session = session_key
      load_profile_settings
    end

    def profile_values(path, migration: false)
      settings = @host.read_json(path, default: nil)
      # Ignore the retired consent flag, including when copying a legacy
      # profile, without modifying the stored source settings.
      settings = settings.except("full_media_text") if settings.is_a?(Hash) && settings.key?("full_media_text")
      result, reason = if settings.nil?
        # read_json also returns its default on parse and I/O errors.
        present = File.exist?(@host.data_path(path)) if @host.respond_to?(:data_path)
        if present.nil? then [:skipped, :unavailable]
        elsif present then [:unconfirmed, :unreadable]
        else [:empty, :empty_profile]
        end
      elsif !settings.is_a?(Hash) then [:format, :wrong_type]
      elsif settings.empty? then [:empty, :empty_profile]
      else [:ok, nil]
      end
      @diagnostics.detail(:settings_profile, result, phase: :check, reason: reason, restored: migration)
      settings
    end

    def write_profile_settings(values, **fields)
      @diagnostics.observe(:settings_write, **fields) do |step|
        written = @host.write_json(@settings_path, values)
        step.result = :storage if written == false
        written
      end
    end

    def read_profile_settings
      settings = profile_values(@settings_path)
      if settings.nil? && @session && SessionFiles.upgrading?(@host, @settings_path)
        # A legacy shared configuration must not enable previews or automatic
        # connections on an unrelated Elten account.
        settings = profile_values("settings.json", migration: true)
        if settings.is_a?(Hash) && !settings.empty?
          write_profile_settings(settings, reason: :profile_migration)
        end
      end
      settings.is_a?(Hash) ? settings : {}
    rescue StandardError => e
      # A failed legacy import must not leave the previous profile active.
      @diagnostics.record(:session, :storage, error: e)
      {}
    end
    private :read_profile_settings, :profile_values, :write_profile_settings

    def load_profile_settings
      @diagnostics.with_context(nil) do
        @diagnostics.observe(:settings_profile, phase: :apply) { apply_profile_settings }
      end
    end

    attr_reader :interface_language

    def apply_profile_settings
      @settings_path = SessionFiles.settings_path
      load_schedule
      settings = read_profile_settings
      @interface_language = Language.select(settings["interface_language"])
      @legacy_settings = !settings.empty? && !settings.key?("show_changes")
      @show_changes = settings["show_changes"] != false
      @release_history = ReleaseHistory.new(@host)
      @connection_failures = {}
      @routes = initial_routes(settings)
      @wa_auto = settings["wa_auto"] != false
      @ms_auto = settings["ms_auto"] != false
      init_resumes
      @visible = settings["widget"] == true
      @hide_empty_widget = settings["hide_empty_widget"] == true
      @newest_first = settings["newest_first"] != false
      @thread_updates = NotificationPreferences.thread_updates(settings["thread_updates"])
      @wa_typing = settings["wa_typing"] == true
      @wa_muted_mentions = settings["wa_muted_mentions"] == true
      @whatsapp_voice_prefetch = settings["whatsapp_voice_prefetch"] == true
      @unread_sound = settings["unread_sound"] != false
      @transcription = Whisper.settings(settings["transcription"])
      @media_storage = MediaStorageSettings.settings(settings["media_storage"])
      reset_media_cache
      @voice_autoplay = autoplay_mode(settings["voice_autoplay"])
      @sounds = Sounds.new(@host, settings["sounds"], custom_without_theme: settings["custom_without_theme"])
      @voice_output = AudioDevices.output_key(settings["voice_output"])
      @call_preferences = CallPreferences.settings(settings["call_preferences"])
      @configured = (NETWORKS.keys & Array(settings["enabled"])).freeze
      @notifying = if settings.key?("notifying")
        (NETWORKS.keys & Array(settings["notifying"])).freeze
      else
        settings["notifications"] == true ? @configured : []
      end
      @call_notifications = (NETWORKS.keys & Array(settings.fetch("call_notifications", @notifying))).freeze
      @notifications = if settings.key?("notification_types")
        NotificationPreferences.new(Array(settings["notification_modules"]), settings["notification_types"])
      else
        NotificationPreferences.legacy(@notifying, @call_notifications)
      end
      @notifying = @notifications.networks_for(calls: false)
      @call_notifications = @notifications.networks_for(calls: true)
      @previews = NotificationPreferences.preview_networks(settings.fetch("previews", NETWORKS.keys))
      @window_modes = NotificationPreferences.call_modes(settings["foreground_calls"], NotificationPreferences::CALL_WINDOWS)
      @group_calls = NotificationPreferences.call_modes(settings["group_calls"], NotificationPreferences::GROUP_CALLS)
      @inbox.unread_networks = Array(settings["unread_only"])
      @inbox.enable(@configured)
      load_connection_problems
    end
    private :load_profile_settings, :apply_profile_settings

    VOICE_MODES = %w[elten never without_transcription always].freeze

    def autoplay_mode(mode)
      VOICE_MODES.include?(mode) ? mode : "never"
    end
    private :autoplay_mode

    def effective_voice_autoplay
      @voice_autoplay == "elten" ? Configuration.autoplay.to_s : @voice_autoplay
    end

    attr_reader :configured, :notifying, :wa_typing, :wa_muted_mentions

    def visible?
      @visible
    end

    def unread_sound?
      @unread_sound
    end

    def show_changes? = @show_changes
    def newest_first? = @newest_first
    def legacy_settings? = @legacy_settings

    def connected? = ready?

    def ready?
      !@source.nil?
    end

    def thread_source(key)
      @source&.for_network(key.first)
    end

    # A configured route alone does not mean the direct client is connected.
    def direct_network(chat)
      return unless connected?
      network = chat.account.network
      network if @source.direct_client(network)
    end

    def configure(networks, visible, notifications, unread_only: @inbox.unread_networks,
      wa_muted_mentions: @wa_muted_mentions,
      sounds: @sounds.choices, unread_sound: @unread_sound, wa_typing: @wa_typing, wa_auto: @wa_auto, ms_auto: @ms_auto, routes: @routes,
      voice_output: @voice_output, call_notifications: @call_notifications, foreground_calls: @window_modes,
      group_calls: @group_calls, call_preferences: @call_preferences, thread_updates: @thread_updates,
      hide_empty_widget: @hide_empty_widget, newest_first: @newest_first, custom_without_theme: @sounds.custom_without_theme,
      previews: @previews, show_changes: @show_changes, preferences: nil, voice_autoplay: @voice_autoplay,
      transcription: @transcription, media_storage: @media_storage,
      whatsapp_voice_prefetch: @whatsapp_voice_prefetch, interface_language: @interface_language)
      transcription = Whisper.settings(transcription)
      media_storage = MediaStorageSettings.settings(media_storage)
      networks = NETWORKS.keys & networks
      notifying = case notifications
      when true then networks
      when false then []
      else NETWORKS.keys & notifications
      end
      unread_only = NETWORKS.keys & unread_only
      routes = normalise_routes(routes)
      removed = @configured.select { |key| !networks.include?(key) || @routes[key] != routes[key] }
      previous_auto = NETWORKS_TO_RESUME.select { |key| auto_resume?(key) }
      selected_sounds = Sounds.new(@host, sounds, custom_without_theme: custom_without_theme)
      voice_output = AudioDevices.output_key(voice_output)
      call_preferences = CallPreferences.settings(call_preferences)
      thread_updates = NotificationPreferences.thread_updates(thread_updates)
      voice_autoplay = autoplay_mode(voice_autoplay)
      call_notifications = (NETWORKS.keys & call_notifications).freeze
      preferences ||= if notifying == @notifying && call_notifications == @call_notifications
        @notifications
      else
        NotificationPreferences.legacy(notifying, call_notifications)
      end
      notifying = preferences.networks_for(calls: false)
      call_notifications = preferences.networks_for(calls: true)
      foreground_calls = NotificationPreferences.call_modes(foreground_calls, NotificationPreferences::CALL_WINDOWS)
      group_calls = NotificationPreferences.call_modes(group_calls, NotificationPreferences::GROUP_CALLS)
      previews = NotificationPreferences.preview_networks(previews)
      unless @settings_path == SessionFiles.settings_path
        @diagnostics.detail(:settings_write, :session_changed)
        raise Failure.new(:interrupted)
      end
      interface_language = Language.normalise(interface_language)
      values = { "interface_language" => interface_language, "enabled" => networks, "widget" => visible,
        "hide_empty_widget" => hide_empty_widget == true, "newest_first" => newest_first == true, "thread_updates" => thread_updates,
        "group_calls" => group_calls, "call_preferences" => call_preferences,
        "custom_without_theme" => selected_sounds.custom_without_theme,
        "notification_modules" => preferences.enabled, "notification_types" => preferences.types,
        "call_notifications" => call_notifications, "foreground_calls" => foreground_calls, "previews" => previews,
        "routes" => routes, "wa_auto" => wa_auto == true, "ms_auto" => ms_auto == true, "show_changes" => show_changes == true,
        "wa_typing" => wa_typing == true, "sounds" => selected_sounds.choices, "unread_sound" => unread_sound,
        "wa_muted_mentions" => wa_muted_mentions == true,
        "voice_autoplay" => voice_autoplay,
        "whatsapp_voice_prefetch" => whatsapp_voice_prefetch == true,
        "transcription" => transcription,
        "media_storage" => media_storage,
        "notifying" => notifying, "unread_only" => unread_only, "voice_output" => voice_output }.compact
      written = write_profile_settings(values, networks: networks.size)
      applying = true
      @diagnostics.detail(:settings_runtime, :start, networks: networks.size, changes: removed.size)
      @voice_output = voice_output
      @call_preferences = call_preferences
      @thread_updates = thread_updates
      @newest_first = newest_first == true
      @hide_empty_widget = hide_empty_widget == true
      @voice_autoplay = voice_autoplay
      @transcription = transcription
      @media_storage = media_storage
      @next_media_expiry = 0 if @media_cache.configure(media_storage)
      @routes = routes
      @wa_auto = wa_auto == true
      @ms_auto = ms_auto == true
      @interface_language = Language.select(interface_language)
      @show_changes = show_changes == true
      @visible = visible
      @wa_typing = wa_typing == true
      if @wa_muted_mentions && wa_muted_mentions != true
        @notices.keys.each do |key|
          withdraw_notice(key, reason: :muted) if key.first == "whatsapp" && @inbox.chats[key]&.muted
        end
      end
      @wa_muted_mentions = wa_muted_mentions == true
      @whatsapp_voice_prefetch = whatsapp_voice_prefetch == true
      @source.whatsapp.clear_prefetched_voice if whatsapp? && !@whatsapp_voice_prefetch && @source.whatsapp.respond_to?(:clear_prefetched_voice)
      @sounds = selected_sounds
      @unread_sound = unread_sound == true
      @configured = networks.freeze
      removed.each { |key| clear_connection_problem(key) }
      clear_retained_drafts(removed) unless removed.empty?
      changes = NETWORKS.keys.select do |key|
        preferences.types[key] != @notifications.types[key] || preferences.enabled.include?(key) != @notifications.enabled.include?(key)
      end
      @notifications = preferences
      @notifying = notifying.freeze
      @call_notifications = call_notifications
      @window_modes = foreground_calls
      @group_calls = group_calls
      @inbox.unread_networks = unread_only
      hidden = @previews - previews
      @previews = previews
      clear_calls(removed)
      revoked = changes | removed | hidden
      notice_keys.each { |key| revoke(key) if revoked.include?(key.first) }
      @active_reaction = nil
      configure_resumes(previous_auto)
      changed = @inbox.enabled != networks || !removed.empty?
      result = change_routes(removed) if changed
      @diagnostics.detail(:settings_runtime, :ok, applied: true, changed: changed, networks: networks.size,
        changes: changes.size, storage_error: written == false)
      result
    rescue StandardError => e
      @diagnostics.detail(:settings_runtime, @diagnostics.trace_error(e), error: e, phase: :apply) if applying
      raise
    end

    def probe
      check_session
      raise Failure.new(:busy) if @operation
      log = @diagnostics
      log.begin_attempt
      log.track(:probe) do
        perform(Language.text("Local Beeper Desktop API test")) { |token| OAuth.new(log).discover(token) }
      end
      true
    end

    def check_environment
      check_session
      raise Failure.new(:busy) if @operation
      log = @diagnostics
      log.begin_attempt
      log.track(:environment) do
        log.track(:pkce) { OAuth.new(log).check_pkce }
        log.track(:listener) { OAuthCallback.new(log).close }
      end
      true
    rescue Failure
      raise
    rescue StandardError
      raise Failure.new(:service)
    end

    def login(&open_browser)
      log = @diagnostics
      connect(nil, oauth: true) do |token, progress|
        OAuth.new(log).authorize(token) do |url|
          progress.ui do
            check_session
            token.raise_if_cancelled!
            open_browser.call(url)
          end
        end
      end
    end

    def manual(secret)
      log = @diagnostics
      connect { |_token, _progress| log.track(:credentials) { LocalAPI.new(secret, log) } }
    end

    def connect(source = nil, oauth: false, &authorize)
      check_session
      AuthenticationTrace.reject_start(@diagnostics, "beeper", :busy) if @operation
      enabled = beeper_networks
      if enabled.empty? || beeper? || @pairing || !@session
        AuthenticationTrace.reject_start(@diagnostics, "beeper", :unavailable, @session ? :unavailable : :no_session)
      end
      log = @diagnostics
      log.begin_attempt
      limit = @inbox.limit
      title = oauth ? Language.text("Authorise access in your browser or in Beeper. Press Escape in Elten to cancel sign-in.") :
        Language.text("Checking the connection to Beeper Desktop")
      result = log.track(oauth ? :authorization : :manual) do
        perform(title, timeout: oauth ? 160 : 20) do |token, progress|
          source ||= Beeper.new(authorize.call(token, progress))
          token.raise_if_cancelled!
          snapshot = source.snapshot(enabled, limit, token)
          log.track(:selection) do
            missing = snapshot.errors.map(&:first)
            if snapshot.chats.empty? && (enabled - missing).empty?
              raise Failure.new(snapshot.errors.first.last)
            end
            snapshot
          end
        end
      end
      attach_beeper(source, result, enabled)
      log.record(:session, :ready)
      true
    rescue Failure => e
      record_failure(enabled, e.reason) if log.equal?(@diagnostics)
      raise
    ensure
      log&.preserve_login
      source&.close unless beeper? && @source.beeper.equal?(source)
    end

    def disconnect(reason = nil)
      cancel_schedule_work
      failures = @configured.select { |key| connected_network?(key) } if reason && connected?
      close_connection_notices
      @resume_markers.clear
      @notice_polls.clear
      finish_live_call(@live_session, failure: reason) if live_call?
      NETWORKS_TO_RESUME.each { |key| cancel_resume(key) }
      @connection_failures.clear unless reason
      if reason && connected?
        record_failure(@configured.select { |key| connected_network?(key) }, reason)
      end
      @diagnostics.record(:session, reason || :disconnected) if connected?
      cancel_poll
      cancel_reads
      @operation&.cancel
      clear_recipients
      pairing, @pairing = @pairing, nil
      clients = @source if connected?
      @source = nil
      self.active = nil
      clear_calls
      @generation += 1
      @drafts.clear
      clear_retained_drafts
      @inbox.reset_session
      @inbox.enable(@configured)
      revoke_all
      Connections.close_client(pairing, @diagnostics)
      clients&.close(@diagnostics)
      failures&.each { |key| connection_stopped(key, reason) }
    end

    # A transport reconnect invalidates chat commands, but not a settings
    # form owned by the same Elten login.
    def session_revision
      check_session
      @session_revision
    end

    def check_session
      current = session_key
      if @session != current
        @session_revision += 1
        change_profile = @session&.first != current&.first
        @session = current
        disconnect
        @diagnostics.close
        @diagnostics = Diagnostics.new(@host)
        if change_profile
          @calls = CallHistory.new
          load_profile_settings
        else
          reset_media_cache
          init_resumes
          load_connection_problems
        end
        @diagnostics.record(:session, :changed)
      end
      @generation
    end

    def reset_media_cache
      @media_cache&.retire
      profile = Digest::SHA256.hexdigest(@settings_path)[0, 32] if @session
      @media_cache = MediaCache.new(@host, profile, @media_storage, @diagnostics)
      @next_media_expiry = 0
    end

    def maintain_media_cache
      cache = @media_cache
      if @media_expiry
        return unless @media_expiry.done?
        @media_expiry.take
        @media_expiry.close
        @media_expiry = nil
      end
      return if @live_session&.waiting_for_poll_slot?
      if @transfer_cleanup&.schedule?
        cleanup = @transfer_cleanup
        @media_expiry = DiagnosticWorker.start(:media_expire, context: Diagnostics.current, timeout: 60) { cleanup.sweep }
        return
      end
      return unless cache.available?
      now = monotonic
      return if now < @next_media_expiry
      @next_media_expiry = now + 3600
      return unless cache.stored?
      @media_expiry = DiagnosticWorker.start(:media_expire, context: Diagnostics.current, timeout: 60) { cache.expire }
    rescue EltenAPI::Tasks::Busy => e
      @next_media_expiry = monotonic + 5
      @diagnostics.detail(:media_evict, :busy, error: e, retry: true, delay_ms: 5000)
    rescue StandardError => e
      @next_media_expiry = monotonic + 60
      @diagnostics.detail(:media_evict, :storage, error: e, handled: true)
    end
    private :reset_media_cache, :maintain_media_cache

    def tick
      clock_log = @diagnostics
      timing = clock_log.begin_tick
      check_session
      clock_log.tick_phase(timing, :calls)
      # A child form (volume, device choice, confirmation) pauses its parent's
      # timer. The extension still owns the same active call in that interval.
      @closing_calls&.select!(&:cleanup_pending?)
      @live_session&.poll(background: true)
      clock_log.tick_phase(timing, :log_flush)
      @diagnostics.flush(wait: false)
      clock_log.tick_phase(timing, :notices)
      expire_notices
      clock_log.tick_phase(timing, :resume)
      tick_resumes
      check_connection_delays
      tick_schedule
      maintain_media_cache
      clock_log.tick_phase(timing, :invitations)
      tick_calls if connected?
      return unless connected? && !@operation && !@pairing
      clock_log.tick_phase(timing, :reads)
      return if process_reads
      if @poll
        clock_log.tick_phase(timing, :poll_take)
        return unless @poll.done?
        done = @poll
        @poll = nil
        poll_context = @poll_context
        @poll_context = nil
        outcome = done.take
        done.close
        raise outcome.error if outcome.error
        snapshot, watch, page, held_beeper = outcome.value
        clock_log.tick_phase(timing, :poll_apply)
        @diagnostics.with_context(poll_context) { apply(snapshot, held_beeper: held_beeper, fresh: true) }
        @live_page = page if page && watch.equal?(@watch)
      elsif monotonic >= @next_poll
        clock_log.tick_phase(timing, :poll_start)
        source, enabled, limit = @source, @inbox.enabled, @inbox.limit
        log = @diagnostics
        direct = whatsapp? && !beeper? && !telegram? && !messenger?
        watch = @watch
        held = held_beeper_page
        wait_for_history = watch && direct_messenger?(watch.chat)
        poll_context = log.poll_context(network: direct ? :whatsapp : nil)
        @poll = DiagnosticWorker.start(:poll, context: poll_context, timeout: wait_for_history ? 70 : 20) do |token|
          log.track(:poll, context: poll_context) do
            begin
              snapshot = source.snapshot(enabled, limit, token, active: watch&.chat&.key, held_beeper: held)
            rescue Failure => e
              log.record(:wa_sync, e.reason, error: e) if direct
              raise
            end
            begin
              page = watch&.fetch(source, snapshot, token) unless held && watch && source.via_beeper.include?(watch.chat.account.network)
            rescue Failure => e
              log.record(:history, e.reason, error: e, network: watch&.chat&.account&.network)
            end
            [snapshot, watch, page, !held.nil?]
          end
        end
        @poll_context = poll_context
      end
    rescue Failure, EltenAPI::Tasks::TimedOut => e
      failure_step = timing.step
      clock_log.tick_phase(timing, :recovery)
      reason = e.is_a?(Failure) ? e.reason : :timeout
      @diagnostics.with_context(poll_context) { handle_poll_failure(reason, error: e) }
    rescue EltenAPI::Tasks::Busy => e
      failure_step = timing.step
      clock_log.tick_phase(timing, :recovery)
      @diagnostics.detail(:poll_result, :busy, context: poll_context, retry: true, delay_ms: 1000, error: e)
      @next_poll = monotonic + 1
    rescue StandardError => e
      tick_error = e
      failure_step = timing&.step
      clock_log.tick_phase(timing, :recovery) if timing
      @diagnostics.record(:poll, :error, context: poll_context, error: e)
      disconnect(:service)
    ensure
      clock_log.finish_tick(timing, tick_error, failure_step) if timing && clock_log.equal?(@diagnostics)
    end

    def refresh(quiet: false, active: @active)
      return unless ready?
      @diagnostics.track(:refresh) { apply(fetch(@source, quiet: quiet, active: active), fresh: true) }
    rescue Failure => e
      detach_failed_connections(e.reason) if e.reason == :format || DISCONNECTS.include?(e.reason) ||
        (messenger? && AUTH_FAILURES.include?(e.reason))
      raise
    end

    def history(chat, cursor = nil, quiet: false)
      with_chat(chat, quiet ? nil : Language.text("Retrieving messages")) { |source, token| source.history(chat, cursor, token) }
    end

    def recent_messenger_history(chat, opening:, quiet:)
      with_chat(chat, quiet ? nil : Language.text("Retrieving messages")) do |source, token|
        raise Failure.new(:unavailable) unless source.is_a?(Messenger)
        source.recent_history(chat, token, opening: opening)
      end
    end

    def stored_before(chat, cursor)
      with_chat(chat, Language.text("Searching local history")) do |source, token|
        raise Failure.new(:unsupported) unless source.is_a?(WhatsApp)
        source.stored_before(chat, cursor, token)
      end
    end

    def whatsapp_recovery
      @source.whatsapp.recovery if whatsapp?
    end

    def recover_unread(chat)
      with_chat(chat, Language.text("Retrieving the unread message"), timeout: 30) do |source, token|
        raise Failure.new(:unsupported) unless source.is_a?(WhatsApp)
        source.recover_unread(chat, token)
      end
      @next_poll = 0
    end

    def request_older(chat)
      raise Failure.new(:unsupported) unless direct_network(chat) == "whatsapp"
      with_chat(chat, nil) { |source, token| source.request_older(chat, token) }
      @next_poll = 0
    end

    def message_info(chat, id)
      with_chat(chat, Language.text("Retrieving message information")) { |source, token| source.message_info(chat, id, token) }
    end

    def save_draft(key, text)
      if !text.empty? || @drafts.key?(key)
        @diagnostics.detail(:draft_state, :ok, network: key.first, phase: :apply, has_draft: !text.empty?,
          changed: @drafts[key] != text, storage: :memory)
      end
      text.empty? ? @drafts.delete(key) : @drafts[key] = text.dup
      @inbox.invalidate
    end

    def media_upload_supported?(chat, reply_to: nil)
      case direct_network(chat)
      when "whatsapp", "telegram" then true
      when "messenger" then reply_to.nil?
      else false
      end
    end

    def document_supported?(chat, reply_to: nil)
      media_upload_supported?(chat, reply_to: reply_to)
    end

    def poll_supported?(chat)
      return false unless chat.writable?
      case direct_network(chat)
      when "whatsapp" then true
      when "telegram" then chat.group || chat.id == chat.account.id
      when "messenger" then chat.group && @source.direct_client("messenger").poll_supported?(chat)
      else false
      end
    end

    def send_poll(chat, poll)
      raise Failure.new(:unsupported) unless poll_supported?(chat)
      unless poll.is_a?(Poll) && Poll.valid?(direct_network(chat), poll.question, poll.options, poll.multiple)
        raise Failure.new(:format)
      end
      with_chat(chat, nil, true, timeout: 55) do |source, token|
        source.send_poll(chat, poll.question, poll.options, token, multiple: poll.multiple)
      end
      after_send(chat)
    end

    def caption_supported?(chat, kind)
      return true unless kind == :document && direct_network(chat) == "messenger"
      client = thread_source(chat.key)
      !client.respond_to?(:end_to_end) || client.end_to_end(chat) != true
    end

    def validate_caption!(chat, kind, caption)
      return if caption.nil? || caption == ""
      raise Failure.new(:caption_unsupported) unless caption_supported?(chat, kind)
      MessageLimits.validate_caption!(chat.account.network, caption, client: thread_source(chat.key))
    end

    def send_document(chat, document, caption: nil)
      raise Failure.new(:readonly) unless chat.writable?
      raise Failure.new(:unsupported) unless document_supported?(chat)
      raise Failure.new(:format) unless document.is_a?(Document) && document.valid?
      validate_caption!(chat, document.media_kind, caption)
      send_files(chat, Language.text("Sending the file. Press Escape to stop waiting.")) do |source, token|
        document.with_snapshot(token) do |prepared|
          @diagnostics.observe(:media_send, network: chat.account.network, kind: prepared.media_kind,
              storage: prepared.bytes.is_a?(AttachmentTransfer) ? :disk : :memory,
              size_bucket: Diagnostics.size_bucket(prepared.size), has_caption: !caption.to_s.empty?) do
            source.send_document(chat, prepared, token, caption: caption)
          end
        end
      end
    end

    def send_album(chat, files, caption: nil)
      raise Failure.new(:unsupported) unless document_supported?(chat)
      kind = MediaAlbum.validate(chat, files)
      validate_caption!(chat, kind, caption)
      send_files(chat, Language.text("Sending the album. Press Escape to stop waiting.")) do |source, token|
        raise Failure.new(:unsupported) unless source.respond_to?(:send_album)
        MediaAlbum.with_files(files, token) do |prepared|
          @diagnostics.observe(:album_send, network: chat.account.network, kind: kind, total: files.size,
              has_caption: !caption.to_s.empty?) do
            source.send_album(chat, prepared, token, caption: caption)
          end
        end
      end
    rescue AlbumFailure => e
      @diagnostics.detail(:album_send, :album_partial, network: chat.account.network, kind: kind,
        completed: e.completed, total: e.total, unconfirmed: true, retry: false)
      after_send(chat) if chat.same_thread?(@inbox.chats[chat.key])
      raise
    end

    private def send_files(chat, title)
      result = with_chat(chat, title, true, timeout: AttachmentTransfer::TASK_TIMEOUT) do |source, token|
        Thread.handle_interrupt(EltenAPI::Tasks::Cancelled => :never, EltenAPI::Tasks::TimedOut => :never) do
          yield source, token
        end
      end
      after_send(chat)
      if %i[caption_omitted caption_unconfirmed].include?(result)
        @diagnostics.detail(:media_send, result, network: chat.account.network, accepted: true, retry: false)
        return result
      end
      :ok
    end

    def validate_message_text!(chat, text)
      MessageLimits.validate!(chat.account.network, text, client: thread_source(chat.key))
    end

    def send_text(chat, text, reply_to: nil, keep_draft: false)
      log = @diagnostics
      network = chat.account.network
      log.observe(:send_check, network: network, kind: :text, reply_to: !!reply_to, writable: chat.writable?) do
        raise Failure.new(:readonly) unless chat.writable?
        validate_message_text!(chat, text)
      end
      result = log.observe(:send_result, network: network, kind: :text, reply_to: !!reply_to) do
        with_chat(chat, nil, true) do |source, token|
          source.send_text(chat, text, token, reply_to: reply_to)
        end
      end
      @drafts.delete(chat.key) unless keep_draft
      log.detail(:send_result, :confirmed, network: network, kind: :text, phase: :response, accepted: true,
        boundary: result.is_a?(String), has_draft: @drafts.key?(chat.key))
      after_send(chat)
      result if direct_messenger?(chat)
    end

    def recording_path
      VoiceRecorder.path(@host)
    end

    def voice_draft_target?(chat, reply_to)
      network = chat.account.network
      return false unless @session && direct?(network) && chat.writable?
      client = thread_source(chat.key)
      return interrupted_connection?(network) unless client
      return false unless client.account == chat.account && media_upload_supported?(chat, reply_to: reply_to)
      current = @inbox.chats[chat.key]
      !current || DraftTarget.for(chat).matches?(current)
    end

    def retain_voice_draft(chat, recording, reply_to, revision:, session:)
      return false unless session == session_revision && revision == draft_revision(chat.account.network)
      return false unless voice_draft_target?(chat, reply_to)
      @voice_drafts.delete(chat.key)&.first&.close
      @voice_drafts[chat.key] = [recording, reply_to, DraftTarget.for(chat)]
      @inbox.invalidate
      true
    end

    def take_voice_draft(chat)
      check_session
      return unless @voice_drafts.key?(chat.key) && @active == chat.key && direct_network(chat)
      recording, reply_to, target = @voice_drafts.delete(chat.key)
      @inbox.invalidate
      if !target.matches?(chat) || !voice_draft_target?(chat, reply_to)
        recording.close
        return
      end
      [recording, reply_to]
    end

    def send_voice(chat, note, reply_to: nil)
      raise Failure.new(:readonly) unless chat.writable?
      raise Failure.new(:unsupported) unless media_upload_supported?(chat, reply_to: reply_to)
      timeout = note.is_a?(VoiceNote) && note.bytes.is_a?(AttachmentTransfer) ? AttachmentTransfer::TASK_TIMEOUT : 55
      result = with_chat(chat, Language.text("Sending the recording. Press Escape to stop waiting."), true, timeout: timeout, show_after: 2) do |source, token|
        source.send_voice(chat, note, token, reply_to: reply_to)
      end
      after_send(chat)
      result if direct_messenger?(chat)
    end

    def download(chat, message, part: nil, playback: false)
      if part
        unless direct_messenger?(chat) && message.attachment.is_a?(MediaGroup) &&
            message.attachment.parts.include?(part) && part.media.is_a?(DownloadableMedia)
          raise Failure.new(:unsupported)
        end
      elsif !direct_network(chat) || !message.attachment.is_a?(DownloadableMedia)
        raise Failure.new(:unsupported)
      end
      cache = @media_cache
      file = nil
      accepted = with_chat(chat, Language.text("Downloading the attachment"), timeout: AttachmentTransfer::TASK_TIMEOUT, playback: playback) do |source, token|
        @diagnostics.track(:download, network: direct_network(chat), source: :manual) do
          # Keep ownership of any finished file until the task result is accepted.
          # The network and copy loops use the cancellation token directly.
          Thread.handle_interrupt(EltenAPI::Tasks::Cancelled => :never, EltenAPI::Tasks::TimedOut => :never) do
            file = cache.fetch(source, chat, message, token, part: part) do
              part ? source.download(chat, message, token, part: part) : source.download(chat, message, token)
            end
          end
        end
      end
    ensure
      file&.close unless accepted
    end

    # Check the current attachment and its permissions without requesting
    # the payload again. Telegram has separate rights for saving and copying.
    def verify_download(chat, message)
      raise Failure.new(:unsupported) unless direct_network(chat)
      with_chat(chat, nil) do |source, token|
        @media_cache.verify(source, chat, message, token)
      end
    end

    def copyable_message(chat, id, forwarding: false)
      with_chat(chat, nil) do |source, token|
        if source.respond_to?(:copyable_message)
          source.copyable_message(chat, id, token, forwarding: forwarding)
        else
          source.message_info(chat, id, token).message
        end
      end
    end

    def voice(chat, message, pending: nil, playback: false)
      raise Failure.new(:unavailable) unless message.voice_seconds && direct_network(chat)
      log = @diagnostics
      cache = @media_cache
      data = nil
      timeout = AttachmentTransfer.voice_file?(message) ? AttachmentTransfer::TASK_TIMEOUT : 55
      accepted = with_chat(chat, Language.text("Downloading the voice message"), timeout: timeout, playback: playback) do |source, token|
        log.track(:voice, network: direct_network(chat), source: pending ? :manual_takeover : :manual) do
          Thread.handle_interrupt(EltenAPI::Tasks::Cancelled => :never, EltenAPI::Tasks::TimedOut => :never) do
            data = pending ? pending.wait(token) : cache.fetch(source, chat, message, token, voice: true) { source.voice(chat, message, token) }
          end
        end
      end
    ensure
      AttachmentTransfer.release(data) unless accepted
    end

    def voice_played(chat, message)
      return if message.mine || message.deleted || !message.voice_seconds
      network = direct_network(chat)
      return queue_played(chat, message) if network == "whatsapp"
      return unless network == "telegram"
      with_chat(chat, Language.text("Sending a playback receipt to Telegram")) do |source, token|
        source.voice_played(chat, message, token)
      end
    rescue Failure => e
      @diagnostics.record(:receipt, e.reason, network: network, error: e)
    end

    def edit_message(chat, message, text)
      @diagnostics.observe(:send_check, network: chat.account.network, action: :message_edit) do
        raise Failure.new(:readonly) if chat.readonly || !message.mine || !message.actions&.editable || message.attachment
        validate_message_text!(chat, text)
      end
      @diagnostics.observe(:send_result, network: chat.account.network, action: :message_edit) do
        with_chat(chat, Language.text("Saving changes to the message"), true) do |source, token|
          source.edit_message(chat, message, text, token)
        end
      end
      after_change
    end

    def available_reactions(chat, message)
      return [] if chat.readonly || !message.actions&.reactable
      source = thread_source(chat.key)
      return Reactions::DEFAULTS.fetch(chat.account.network) unless source.respond_to?(:available_reactions)
      allowed = with_chat(chat, nil) { |client, token| client.available_reactions(chat, message, token) }
      allowed.map { |emoji| Reactions.normalise(emoji) }.uniq
    end

    def message_reactions(chat, message)
      with_chat(chat, nil) do |source, token|
        if source.respond_to?(:message_reactions)
          source.message_reactions(chat, message, token)
        else
          fresh = source.message_info(chat, message.id, token).message
          raise Failure.new(:unavailable) unless fresh.id == message.id && fresh.mine == message.mine && fresh.time == message.time
          Reactions.entries(fresh.actions)
        end
      end
    end

    def react(chat, message, emoji)
      raise Failure.new(:readonly) if chat.readonly || !message.actions&.reactable
      raise Failure.new(:format) unless emoji == "" || Reactions.emoji?(emoji)
      if !emoji.empty? && !thread_source(chat.key).respond_to?(:available_reactions) &&
          !Reactions::DEFAULTS.fetch(chat.account.network).include?(emoji)
        raise Failure.new(:unsupported)
      end
      raise Failure.new(:unavailable) if emoji.empty? && !message.actions.reaction
      with_chat(chat, Language.text("Changing the reaction"), true) { |source, token| source.react(chat, message, emoji, token) }
      after_change
    end

    def mark_read(chat, id, empty: nil)
      before = @inbox.chats[chat.key]
      changed = lambda do |phase, reason|
        @diagnostics.detail(:read_check, :stale, phase: phase, reason: reason, network: chat.account.network,
          expected_unread: chat.unread, actual_unread: @inbox.chats[chat.key]&.unread)
        :changed
      end
      if empty
        return changed.call(:before, :empty_changed) unless id.nil? && current_empty_read?(chat, empty)
      else
        return changed.call(:before, :wrong_thread) unless chat.same_thread?(before)
        return changed.call(:before, :boundary_changed) unless (before.read_boundary ? before.read_boundary == id : chat.same_read_target?(before))
      end
      supersede_reads(chat)
      result = with_chat(chat, Language.text("Marking as read")) do |source, token|
        empty ? source.read_empty(chat, empty, token) : source.read(chat, id, token)
      end
      after_change
      current = @inbox.chats[chat.key]
      return changed.call(:after, :empty_changed) if empty && !current_empty_read?(chat, empty)
      return changed.call(:after, :target_changed) unless before.same_read_target?(current)
      unless result.is_a?(Hash)
        @diagnostics.detail(:read_response, :unconfirmed, reason: :missing_result, network: chat.account.network)
        return :unconfirmed
      end
      return changed.call(:response, :bridge_changed) if result["changed"] == true
      return changed.call(:response, :unexpected_id) if result.key?("id") && result["id"] != id
      if empty && result["unread"] != 0
        @diagnostics.detail(:read_response, :unconfirmed, reason: :unexpected_count, network: chat.account.network,
          actual_unread: result["unread"])
        return :unconfirmed
      end
      if result["sync_failed"] == true
        @diagnostics.record(:receipt, :service, network: chat.account.network)
        remaining = result["unread"]
        if remaining.is_a?(Integer) && remaining.positive? && remaining != before.unread
          @inbox.set_unread(chat.key, remaining)
        end
        return :sync_failed
      end
      unless result.key?("unread")
        @diagnostics.detail(:read_response, :unconfirmed, network: chat.account.network, reason: :missing_count)
        return :unconfirmed
      end
      count = result["unread"]
      raise Failure.new(:format) unless count.is_a?(Integer) && count >= 0
      revoke(chat.key) if count.zero?
      @inbox.set_unread(chat.key, count)
      @diagnostics.detail(:read_apply, count.zero? ? :ok : :partial, network: chat.account.network,
        expected_unread: before.unread, actual_unread: count, empty: !!empty, applied: true) do |context|
        follow_read(chat, count, context)
      end
      count
    rescue Failure => e
      raise unless e.reason == :uncertain
      after_change
      :unconfirmed
    end

    def mark_unread(chat)
      raise Failure.new(:unsupported) if direct_messenger?(chat)
      supersede_reads(chat)
      updated = with_chat(chat, Language.text("Marking as unread")) { |source, token| source.unread(chat, token) }
      update_unread(chat, updated)
      after_change
    end

    def remove(chat)
      check_session
      raise Failure.new(:unavailable) unless connected? && @inbox.chats[chat.key] == chat
      @inbox.hide(chat.key, true)
      revoke_chat_alerts(chat)
    end

    def set_network_pin(chat, value)
      check_session
      unless connected? && @inbox.chats[chat.key] == chat && !chat.title.empty? &&
          [true, false].include?(value) && chat.network_pin == !value
        raise Failure.new(:unavailable)
      end
      updated = with_chat(chat, Language.text("Changing whether the conversation is pinned on the account")) do |source, token|
        raise Failure.new(:unavailable) unless source.respond_to?(:set_network_pin)
        source.set_network_pin(chat, value, token)
      end
      @inbox.set_network_pin(chat.key, updated.network_pin)
      after_change
    end

    def set_muted(chat, value, seconds: nil)
      raise Failure.new(:unavailable) unless connected? && @inbox.chats[chat.key] == chat
      NetworkMute.validate!(direct_network(chat), value, seconds)
      updated = with_chat(chat, Language.text("Changing whether the conversation is muted")) do |source, token|
        seconds ? source.set_muted(chat, value, token, seconds: seconds) : source.set_muted(chat, value, token)
      end
      @inbox.set_muted(chat.key, updated.muted)
      revoke_chat_alerts(chat) if updated.muted
      after_change
    end

    private

    def current_empty_read?(chat, expected)
      source = thread_source(chat.key)
      source.is_a?(WhatsApp) && @inbox.chats[chat.key] == chat && !@inbox.hidden?(chat.key) &&
        source.current_empty_read?(chat, expected)
    end

    def revoke_chat_alerts(chat)
      revoke(chat.key)
      update_call_alerts unless @calls.for_chat(chat).empty?
    end

    def update_unread(chat, updated)
      current = @inbox.chats[chat.key]
      return unless chat.same_read_boundary?(current) && current.same_read_boundary?(updated)
      return if current.unread.positive? && current.unread != chat.unread
      reminder = updated.reminder && (current.unread.zero? || current.reminder)
      @inbox.set_unread(chat.key, updated.unread, reminder: reminder)
    end

    def session_key
      Session.logged? ? [Session.name.to_s.dup, Session.token.to_s.hash] : nil
    end

    def after_send(chat)
      @inbox.sent(chat)
      after_change
    end

    def after_change
      @next_poll = 0
    end

    def with_chat(chat, title, sending = false, timeout: 20, show_after: 0.5, writing: sending, playback: false)
      check_session
      network = chat.account.network
      route = direct_network(chat) ? :direct : :beeper
      @diagnostics.action(:chat_request, network: network, route: route, writing: writing, sending: sending,
        group: chat.group, expected_unread: chat.unread) do
        run_chat_request(chat, title, sending, timeout, show_after, writing, playback: playback) { |client, token| yield client, token }
      end
    end

    def run_chat_request(chat, title, sending, timeout, show_after, writing, playback:)
      current = @inbox.chats[chat.key]
      @diagnostics.detail(:chat_check, :ok, ready: ready?, current: !!chat.same_thread?(current), writable: current&.writable?,
        actual_unread: current&.unread, boundary: !!current&.read_boundary)
      raise Failure.new(:unavailable) unless ready? && chat.same_thread?(current) && current.title == chat.title
      raise Failure.new(:readonly) if writing && !current.writable?
      source = @source.for_network(chat.account.network)
      raise Failure.new(:unavailable) unless source
      timeout = [timeout, 55].max if direct_messenger?(chat)
      perform(title, sending, timeout: timeout, show_after: show_after, playback: playback) { |token| yield source, token }
    rescue Failure => e
      if source && source.equal?(thread_source(chat.key)) && DISCONNECTS.include?(e.reason)
        detach(chat.account.network, e.reason)
      end
      raise
    end

    def fetch(source, quiet: false, active: nil)
      enabled, limit = @inbox.enabled, @inbox.limit
      perform(quiet ? nil : Language.text("Refreshing conversations")) { |token| source.snapshot(enabled, limit, token, active: active) }
    end

    def perform(title, sending = false, timeout: 20, show_after: 0.5, playback: false, &work)
      log = @diagnostics
      log.action(:task, surface: :task, timeout_ms: (timeout * 1000).round, sending: sending, quiet: playback || !title) do
        run_task(log, title, sending, timeout, show_after, playback: playback, &work)
      end
    end

    def run_task(log, title, sending, timeout, show_after, playback:, &work)
      if @operation
        log.detail(:task_queue, :busy, reason: :already_running)
        raise Failure.new(:busy)
      end
      cancel_poll
      version = @generation
      @operation = EltenAPI::Tasks::CancellationToken.new
      begin
        feedback = PlaybackWait.new(@operation) if playback
        result = DiagnosticTask.run(:request, title: title.to_s, ui: feedback || (title ? :automatic : :none), show_after: show_after,
          timeout: timeout, cancellation_token: @operation) do |progress, token|
          work.call(token, progress)
        end
        if version != check_session
          log.detail(:task_result, :session_changed)
          raise Failure.new(:unavailable)
        end
        result
      rescue EltenAPI::Tasks::TimedOut
        raise Failure.new(sending ? :uncertain : :timeout), cause: nil
      rescue EltenAPI::Tasks::Cancelled
        raise Failure.new(sending ? :uncertain : :interrupted), cause: nil
      rescue Failure
        raise
      rescue StandardError
        raise Failure.new(sending ? :uncertain : :service), cause: nil
      ensure
        @operation = nil
        feedback&.close
      end
    end

    def cancel_poll
      @poll&.cancel
      @poll&.close
      @poll = nil
      @poll_context = nil
    end

    def handle_poll_failure(reason, error: nil)
      retryable = connected? && Inbox::TRANSIENT_ERRORS.include?(reason)
      @diagnostics.detail(:poll_result, reason, retry: retryable, delay_ms: retryable ? 10_000 : nil,
        error: error, connected: connected?)
      return detach_failed_connections(reason) unless retryable
      networks = @configured.select { |key| connected_network?(key) }
      @inbox.poll_failed(networks, reason)
      networks.each { |key| track_connection_delay(key, reason) }
      @next_poll = monotonic + 10
    end

    def detach_failed_connections(reason)
      return unless connected?
      @configured.each { |key| detach(key, reason) if connected_network?(key) }
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # A local bridge can be polled cheaply. Beeper enumerates all accounts
    # over HTTP. Reuse only the current UI rows, never old reaction events.
    def held_beeper_page
      return unless beeper? && @next_poll.positive? && monotonic < @next_beeper_poll.to_f
      networks = @source.via_beeper
      rows = @inbox.chats.values.select { |chat| networks.include?(chat.account.network) }
      errors = @inbox.errors.select { |network, _| networks.include?(network) }
      Snapshot.new(rows, errors, !!@source.beeper.more)
    end

    def apply(result, held_beeper: false, fresh: false)
      previous_errors = @inbox.errors
      (result.errors - previous_errors).each do |network, reason|
        @diagnostics.detail(:poll_result, reason, network: network, phase: :apply, held_beeper: held_beeper,
          retry: Inbox::TRANSIENT_ERRORS.include?(reason))
      end
      (previous_errors.map(&:first) - result.errors.map(&:first)).uniq.each do |network|
        next unless connected? && connected_network?(network)
        @diagnostics.detail(:poll_result, :ok, network: network, phase: :apply, restored: true)
      end
      if connected? && result.errors.any?
        terminal = result.errors.select do |key, reason|
          DISCONNECTS.include?(reason) ||
            (key == "messenger" && direct?(key) && AUTH_FAILURES.include?(reason))
        end
        unless terminal.empty?
          terminal.each { |network, reason| detach(network, reason) }
          terminal.each { |network, reason| record_failure([network], reason) }
          return unless connected?
          result = result.with(chats: result.chats.select { |chat| connected_network?(chat.account.network) },
            errors: result.errors.reject { |network, _| !connected_network?(network) })
        end
      end
      if connected?
        result.errors.each { |key, reason| track_connection_delay(key, reason) }
        missing = result.missing_accounts.group_by(&:network)
        missing.each do |key, accounts|
          next unless @source.via_beeper.include?(key) && !result.errors.include?([key, :unavailable])
          show_connection_problem(key, :unavailable, :account, missing_ids: accounts.map(&:id).sort.freeze)
        end
        if fresh
          @configured.each do |key|
            next unless connected_network?(key) && !result.errors.assoc(key) && !missing.key?(key)
            next if held_beeper && @source.via_beeper.include?(key)
            resume_network_recovered(key) if previous_errors.assoc(key)
            clear_connection_problem(key) if @connection_delays.key?(key) || @connection_problems.key?(key)
          end
        end
      end
      now = monotonic
      @next_poll = now + 3
      if beeper?
        viewing_beeper = @watch && @source.via_beeper.include?(@watch.chat.account.network)
        @next_beeper_poll = now + (viewing_beeper ? 5 : 30) unless held_beeper
        @next_poll = whatsapp? || telegram? || messenger? ? [@next_poll, @next_beeper_poll].min : @next_beeper_poll
      end
      previous = @inbox.known_chats
      interrupted = @inbox.errors.map(&:first)
      changes = @inbox.replace(result) { |muted| notify_chat?(muted) }
      compare_reads(previous, held_beeper) if fresh
      if !changes.empty? || previous_errors != result.errors || (Diagnostics.current && !Diagnostics.current.background)
        @diagnostics.detail(:snapshot_apply, result.errors.empty? ? :ok : :partial, rows: result.chats.size,
          changes: changes.size, errors: result.errors.size, more: result.more, held_beeper: held_beeper)
      end
      @source.whatsapp.prefetch_voice(live_call? ? [] : changes) if @whatsapp_voice_prefetch && whatsapp?
      reconcile_drafts(previous, result)
      resumed = resumed_notices(changes, interrupted, result, held_beeper)
      update_notices(changes, result.reaction_events, previous, resumed)
    end
  end
end
