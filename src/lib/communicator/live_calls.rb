module Communicator
  # A single ticket owns the media engine for its whole lifetime. A delayed
  # reply from an old session must never change the microphone in a new one.
  class LiveSession
    # Allow for the bridge's 12 s heartbeat lease and Messenger's 65 s
    # setup deadline before treating an unresponsive attempt as failed.
    POLL_BUSY_LIMIT = 15
    MESSENGER_SETUP_LIMIT = 75
    VIEW_INTERVAL = 0.2

    # Transport shutdown may wait on the bridge. The hub reaps the handle
    # without joining a thread on the UI. A full task pool must not prevent
    # the final hangup, particularly when a helper owns the microphone.
    class Cleanup
      def initialize(transport, ticket, log, context)
        @log, @context = log, context
        @start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        finish = proc do
          @running = Thread.current
          # Even a cleared trace must follow the transport so its nested
          # diagnostics cannot restart a call the user has just erased.
          if @log && @context&.log.equal?(@log)
            @log.with_context(@context) do
              @log.defer_writes do
                @log.observe(:call_cleanup, surface: :call) { transport.end_live(ticket) }
              end
            end
          else
            transport.end_live(ticket)
          end
        rescue StandardError => e
          report(:cleanup_failed, e)
        ensure
          @running = nil
        end
        begin
          @task = EltenAPI::Tasks.start { finish.call }
        rescue EltenAPI::Tasks::Busy, RuntimeError
          @worker = Thread.new(&finish)
        end
      end

      def pending?
        if @task&.done?
          error = @task.take&.error
          report(:cleanup_failed, error) if error
          @task.close
          @task = nil
        end
        return false unless @task || @worker&.alive?
        if @start && (wait = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @start) >= 2
          report(:cleanup_slow)
          if @log&.active_context?(@context)
            @log.detail(:call_cleanup, :cleanup_slow, context: @context, surface: :call, timeout_ms: 2000,
              elapsed_ms: (wait * 1000).round, worker_stack: @running || @worker)
          end
          @start = nil
        end
        true
      end

      def report(result, error = nil)
        return unless @log&.active_context?(@context)
        @log.with_context(@context) { @log.record(:calls, result, error: error) }
      end
    end

    attr_reader :source, :status, :diagnostic_context
    attr_accessor :entry

    def self.elten_audio?(source)
      source.respond_to?(:voice_stream) && (!source.is_a?(Telegram) || source.elten_audio? == true)
    end

    def initialize(source, invitation, output = nil, diagnostics: nil, preferences: nil)
      @source, @invitation = source, invitation
      @log = diagnostics
      raise Failure.new(:unavailable) unless self.class.elten_audio?(source)
      @output = output
      @transport = source.voice_stream(output)
      @transport.configure_audio(preferences) if preferences
      @ticket = SecureRandom.hex(16)
    end

    def inspect = "#<LiveSession>"
    def ended? = @closed || %w[failed missed declined ended].include?(@status&.fetch("state"))

    def start(chat, token)
      network = @invitation&.network || chat&.account&.network
      @diagnostic_context = Diagnostics.current
      @diagnostic_network = network
      @started_at = monotonic
      @whatsapp = network == "whatsapp"
      initial = @transport.start_live(@ticket, chat, @invitation, token)
      @setup_deadline = monotonic + MESSENGER_SETUP_LIMIT if network == "messenger"
      update_status(initial)
      @transport.end_live(@ticket) if @closed
    end

    # Start on the UI thread after the bridge accepts the dial request.
    def start_ringback(diagnostics)
      return if @invitation || @ringback || @connected_at || ended?
      @ringback = CallRingback.new(diagnostics, @output)
      update_ringback
    end

    def duration
      return unless @connected_at
      reported = @status["duration"]
      if @status["state"] == "ended" && reported.is_a?(Integer) && reported.between?(1, 86_400)
        return reported
      end
      ((@finished_at || monotonic) - @connected_at).floor.clamp(0, Float::INFINITY)
    end

    def waiting_for_poll_slot? = !ended? && !@busy_since.nil?

    def poll(background: false)
      return if !@status || ended?
      # A child form or a task temporarily suspends the view timer. Leave
      # polling to that timer while it is actually running.
      if background
        return if @last_view_tick && monotonic - @last_view_tick < 2 * VIEW_INTERVAL
      else
        @last_view_tick = monotonic
      end
      if @task
        return unless @task.done?
        task, @task = @task, nil
        outcome = with_audio_context { task.take }
        task.close
        if (error = outcome&.error)
          raise error if error.is_a?(Failure) || error.is_a?(EltenAPI::Tasks::TimedOut) || error.is_a?(EltenAPI::Tasks::Cancelled)
          report(:call_control, :service, call_action: :poll, timeout_ms: 8000, error: error)
          return fail_call
        end
        raise Failure.new(:service) unless outcome&.value
        if @before_poll.equal?(@status)
          accept_update(outcome.value)
          # A delayed UI tick may collect a result sampled before the
          # deadline. Require a fresh poll and honour any final outcome.
          return fail_call(:timeout) if @check_setup && !@connected_at && !ended?
        end
      end
      return if ended?
      if @transport.respond_to?(:live_snapshot) && (cached = @transport.live_snapshot(@ticket))
        @busy_since = nil
        # A participant can leave and return between ticks. Use the current
        # menu snapshot even when its labels and slots look identical.
        accept_update(cached) unless cached["participants"].equal?(@status["participants"]) && cached == @status
        return
      end
      @before_poll = @status
      @check_setup = @setup_deadline && !@connected_at && monotonic >= @setup_deadline
      @task = DiagnosticWorker.start(:call_poll, context: @diagnostic_context, timeout: 8) do |token|
        with_audio_context { @transport.control_live(@ticket, "poll", token) }
      end
      @busy_since = nil
    rescue EltenAPI::Tasks::Busy
      return if ended?
      now = monotonic
      report(:call_control, :busy, call_action: :poll, retry: true, timeout_ms: POLL_BUSY_LIMIT * 1000) unless @busy_since
      @busy_since ||= now
      fail_call(:busy) if now - @busy_since >= POLL_BUSY_LIMIT
    rescue Failure => e
      report(:call_control, e.reason, call_action: :poll, error: e)
      fail_call(CallAudio::DEVICE_FAILURES.include?(e.reason) ? e.reason : nil)
    rescue EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut => e
      report(:call_control, @log&.trace_error(e), call_action: :poll, error: e, timeout_ms: 8000)
      fail_call
    ensure
      # The hub still polls while a child dialog suspends the call form.
      update_ringback
    end

    def control(action, options, token)
      raise Failure.new(:unavailable) if ended?
      # Let a concurrent TDLib read finish. poll will ignore status sampled
      # before this change without losing the chat event it might be reading.
      reply = @transport.control_live(@ticket, action, token, options)
      raise Failure.new(:unavailable) if ended?
      accept_update(reply, action, options)
    end

    def fail_call(reason = nil)
      if @status && !ended?
        failed = @status.merge("state" => "failed")
        failed["failure"] = reason if reason
        update_status(failed)
      end
      close
    end

    def close
      return if @closed
      @finished_at ||= monotonic
      @closed = true
      update_ringback
      begin
        with_audio_context { @transport.stop_capture(@ticket) } if @status && @transport.respond_to?(:stop_capture)
      ensure
        stop_poll
        @cleanup = Cleanup.new(@transport, @ticket, @log, @diagnostic_context) if @status
      end
    end

    def cleanup_pending?
      @cleanup&.pending?
    end

    def report(point, result, **fields)
      return unless @log
      site = caller_locations(1, 1).first
      elapsed = ((monotonic - @started_at) * 1000).round if @started_at
      @log.defer_writes do
        @log.detail(point, result, context: @diagnostic_context, network: @diagnostic_network,
          surface: :call, elapsed_ms: elapsed, location: site, **fields)
      end
    end

    private

    # A timer or a different window can end this call. Preserve its own
    # context and never wait for the journal before releasing capture.
    def with_audio_context(&work)
      return yield unless @log
      @log.with_context(@diagnostic_context) { @log.defer_writes(&work) }
    end

    def update_ringback
      return unless @ringback
      with_audio_context do
        if ended? || @connected_at
          @ringback.close
          @ringback = nil
        elsif %w[dialling ringing].include?(@status["state"])
          @ringback.update
        else
          @ringback.close
        end
      end
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def accept_update(reply, action = nil, options = nil)
      # A poll, reconnect or playback command must never enable capture.
      # Discarded pre-control polls are filtered by poll before this point.
      if %w[dialling ringing connecting connected].include?(reply["state"])
        mic_on = @status["muted"] && reply["muted"] != true
        if mic_on && !(action == "mute" && options["enabled"] == false)
          fail_call(:capture_changed)
          return @status
        end
      end
      update_status(reply)
    end

    def update_status(status)
      # On WhatsApp, a successful accept already answered the invitation.
      # A media timeout after that point is not a missed incoming call.
      if @whatsapp && status["state"] == "missed" && (@invitation || @connected_at)
        status = status.merge("state" => "failed")
      end
      if @log && (!@status || %w[state muted peer_muted listen_only hand_raised].any? { |key| @status[key] != status[key] })
        state = DiagnosticTrace::ENUMS[:call_state].find { |item| item.to_s == status["state"] } || :unknown
        result = case state
        when :failed then status["failure"] || :call_failed
        when :declined then :call_declined
        when :missed then :call_missed
        else :ok
        end
        report(:call_state, result, call_state: state, incoming: !!@invitation, muted: status["muted"],
          peer_muted: status["peer_muted"], listen_only: !!status["listen_only"], ptt: !!status["push_to_talk"],
          hand_raised: status["hand_raised"])
      end
      @status = status
      @connected_at ||= monotonic if status["state"] == "connected"
      @finished_at ||= monotonic if ended?
      status
    end

    def stop_poll
      @task&.cancel
      @task&.close
    rescue StandardError => e
      @log&.with_context(@diagnostic_context) { @log.record(:calls, :cleanup_failed, error: e) }
    ensure
      @task = nil
    end
  end

  module LiveCalls
    def live_call? = !@live_session.nil?

    def live_status_for(entry)
      @live_session.status["state"] if @live_session&.entry.equal?(entry)
    end

    def live_source(network)
      @source.for_network(network) if connected?
    end

    def live_available?(chat: nil, invitation: nil)
      !live_block(chat, invitation)
    end

    def live_block(chat, invitation)
      return :live_call if live_call?
      source = live_source(invitation&.network || chat&.account&.network)
      return :no_source unless source
      if invitation
        return :stale_invitation unless invitation.incoming? && @calls.find(invitation.key).equal?(invitation)
        return :wrong_account if invitation.chat_key && (!source.respond_to?(:account) || !invitation.belongs_to?(source.account))
      end
      if source.respond_to?(:voice_available?)
        if invitation
          invited = call_chat(invitation)
          return :wrong_thread if chat && (!chat.same_thread?(invited) || chat.title != invited.title)
          return (source.is_a?(Messenger) && source.voice_available?(nil, invitation) ? nil : :unsupported) unless invited
          chat = invited
        end
        current = @inbox.chats[chat.key] if chat
        return :wrong_thread unless current && current.group == chat.group && current.title == chat.title
        return :readonly if current.readonly
        return :unsupported if current.group && !source.is_a?(WhatsApp) && !source.is_a?(Messenger)
        return :group_changed if current.group && !invitation && current.group_call_ref != chat.group_call_ref
        return source.voice_available?(chat, invitation) ? nil : :unsupported
      end
      return :unsupported unless source.is_a?(Telegram) && source.live_audio? && source.call_target?(chat, invitation)
      return unless chat
      current = (invitation ? @inbox.known_chats : @inbox.chats)[chat.key]
      return :wrong_thread unless chat.same_thread?(current)
      :group_changed if current.group && (invitation || current.group_call_ref != chat.group_call_ref)
    end
    private :live_block

    def with_live_call(chat, invitation, preferences: nil)
      check_session
      network = invitation&.network || chat&.account&.network
      session = nil
      @diagnostics.with_context(invitation&.diagnostic_context || Diagnostics.current) do
        joining = network == "whatsapp" && chat&.group && chat.group_call_ref
        @diagnostics.action(:audio_call, network: network, surface: :call, call_action: invitation ? :answer : (joining ? :join : :dial),
          incoming: !!invitation, group: invitation ? invitation.group : chat&.group) do
          check_call_start(chat, invitation)
          preferences ||= CallPreferences.resolve(@call_preferences)
          @diagnostics.detail(:call_request, :ready, muted: preferences.muted, ptt: !!preferences.keys, volume: preferences.level)
          session = @live_session = LiveSession.new(live_source(network), invitation, @voice_output,
            diagnostics: @diagnostics, preferences: preferences)
          started = Time.now.to_i
          perform(nil) { |token| session.start(chat, token) }
          check_live_call(session)
          session.entry = invitation || @calls.outgoing(chat, at: started)
          session.entry&.leave_ringing("active")
          update_call_alerts if invitation
          session.start_ringback(@diagnostics)
        end
      end
      yield session
    ensure
      finish_live_call(session) if session
    end

    def check_live_call(session)
      check_session
      account = session.source.account
      unless @live_session.equal?(session) && account && session.source.equal?(live_source(account.network))
        raise Failure.new(:unavailable)
      end
    end

    def live_control(session, action, options)
      operation = DiagnosticTrace::ENUMS[:call_action].find { |item| item.to_s == action } || :unknown
      @diagnostics.with_context(session.diagnostic_context) do
        @diagnostics.action(:calls, call_action: operation, surface: :call, enabled: options["enabled"],
          volume: options["level"], timeout_ms: 7000) do
          check_live_call(session)
          perform(nil, timeout: 7) { |token| session.control(action, options, token) }
        end
      end
    end

    private

    def check_call_start(chat, invitation)
      busy = if $recording then :recording
      elsif Conference.opened? then :conference
      elsif @pairing then :pairing
      elsif @operation then :operation
      elsif live_call? then :live_call
      end
      tick_calls if invitation && !busy
      reason = busy || live_block(chat, invitation)
      return unless reason
      result = busy ? :busy : :unavailable
      @diagnostics.detail(:call_request, result, call_block: reason)
      raise Failure.new(result)
    end

    def finish_live_call(session, failure: nil)
      return unless @live_session.equal?(session)
      @live_session = nil
      begin
        return unless session.entry
        state = session.status["state"]
        state = "failed" if failure && !session.ended?
        session.entry.state = %w[failed missed declined].include?(state) ? state : "ended"
        session.entry.duration ||= session.duration
        outcome = { "failed" => :call_failed, "declined" => :call_declined, "missed" => :call_missed }
        reason = session.status["failure"]
        result = %i[busy timeout group_changed control_lost frames_lost capture_changed].include?(reason) ? reason : outcome.fetch(session.entry.state, :disconnected)
        session.report(:call_finish, result, call_state: session.entry.state.to_sym, connected: !!session.duration)
        if %w[whatsapp messenger].include?(session.entry.network)
          stage = session.entry.network == "whatsapp" ? :wa_call_end : :ms_call_end
          session.entry.failure = :group_changed if reason == :group_changed && session.entry.group
          if @diagnostics.active_context?(session.diagnostic_context)
            @diagnostics.defer_writes do
              @diagnostics.with_context(session.diagnostic_context) { @diagnostics.record(stage, result) }
            end
          end
        end
      ensure
        session.close
        (@closing_calls ||= []) << session if session.cleanup_pending?
      end
    end
  end
end
