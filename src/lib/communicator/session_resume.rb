module Communicator
  module SessionResume
    include ResumeSignals

    NETWORKS_TO_RESUME = %w[whatsapp messenger].freeze
    RETRY_DELAYS = [5, 20, 60, 180, 300, 600, 900].freeze
    RETRYABLE_FAILURES = %i[offline timeout busy service].freeze
    Resume = Struct.new(:checked, :task, :client, :retry_at, :retries, :attempt, :context, :blocked, :revision,
      :queued_at, :started_at, :finished_at, :worker, :worker_result, :earliest_retry) do
      def pending? = !!(task || retry_at)

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

      def timings
        { worker_result: worker_result, elapsed_ms: queued_at && now - queued_at,
          wait_ms: started_at && started_at - queued_at, work_ms: finished_at && finished_at - started_at,
          handoff_ms: finished_at && now - finished_at }
      end
    end

    def saved_whatsapp? = WhatsApp.saved?(@host)
    def new_whatsapp_client = WhatsApp.new(WhatsAppPipe.new(@host), @diagnostics)
    def new_messenger_client = Messenger.new(MessengerPipe.new(@host), @diagnostics)
    def resuming_whatsapp? = @resumes.fetch("whatsapp").pending?
    def resuming_messenger? = @resumes.fetch("messenger").pending?
    def cancel_whatsapp_resume = cancel_resume("whatsapp", :cancelled)
    def cancel_messenger_resume = cancel_resume("messenger", :cancelled)
    def waiting_to_resume?(network) = !!@resumes[network]&.retry_at

    def saved_session_owner(key)
      revision = session_revision
      [revision, saved_session_profile(key)] if @session
    end

    private

    def init_resumes
      reset_resume_signals
      @resume_signal_after = {}
      @resumes = NETWORKS_TO_RESUME.to_h { |key| [key, Resume.new] }
    end

    def saved_session_profile(key)
      case key
      when "whatsapp" then WhatsApp.profile
      when "messenger" then Messenger.profile
      else raise Failure.new(:unsupported)
      end
    end

    def saved_session_client(key)
      [saved_session_profile(key), key == "whatsapp" ? new_whatsapp_client : new_messenger_client]
    end

    def forget_saved_session(key, title)
      check_session
      raise Failure.new(:busy) if @operation || @pairing || @resumes.fetch(key).pending? ||
        (connected? && @source.direct_client(key))
      cancel_resume(key)
      profile, client = saved_session_client(key)
      cache = @media_cache
      perform(title) { |token| client.forget(profile, token) }
      clear_connection_problem(key, direct_session: true)
      clear_retained_drafts([key])
      @connection_failures.delete(key) if direct?(key)
      @inbox.invalidate
      clear_session_media(cache, key)
    ensure
      Connections.close_client(client, @diagnostics)
    end

    def clear_session_media(cache, key)
      return true unless cache.available?
      perform(Language.text("Clearing the cache"), timeout: 60) { cache.clear(key) }
    rescue Failure => e
      @diagnostics.detail(:media_evict, :storage, error: e, handled: true)
      false
    end
    private :clear_session_media

    def auto_resume?(key)
      direct?(key) && (key == "whatsapp" ? @wa_auto : @ms_auto)
    end

    def configure_resumes(previous)
      @resumes.each do |key, state|
        if !auto_resume?(key)
          cancel_resume(key, direct?(key) ? :disabled : :bridge_changed) if state.pending?
        elsif !previous.include?(key)
          # A new series inherits neither the trace nor the retry count
          # of a previous login. Never detach an outstanding worker here.
          if state.pending?
            state.checked = false
          else
            @resumes[key] = Resume.new
          end
        end
      end
    end

    def cancel_resume(key, reason = :disconnect)
      state = @resumes.fetch(key)
      @resumes[key] = Resume.new(true)
      reset_resume_signals unless @resumes.any? { |_, entry| entry.retry_at }
      clear_retry_problem(key) if [:cancelled, :disabled].include?(reason)
      return unless state.pending? || state.client
      reason = :session_changed if state.revision && state.revision != @session_revision
      log = state.context&.log || @diagnostics
      log.with_context(state.context) do
        if reason
          log.detail(:session_state, :cancelled, network: key, phase: :cancel, reason: reason,
            retry: !!state.retry_at, active: !!state.task, **state.timings)
        end
        state.task&.cancel
        state.task&.close
        Connections.close_client(state.client, log)
      end
      @inbox.invalidate
    end

    def schedule_resume(key, reason, retries = 0, context: nil, transient: true)
      return false unless @resumes.key?(key)
      delay = RETRY_DELAYS.fetch(retries, RETRY_DELAYS.last)
      stop = if !auto_resume?(key) then :disabled
      elsif !@session then :no_session
      elsif !transient || !RETRYABLE_FAILURES.include?(reason) then :not_retryable
      elsif connection_blocked?(key) then :denied
      elsif !(key == "whatsapp" ? saved_whatsapp? : saved_messenger?) then :missing_file
      end
      if stop
        @diagnostics.detail(:session_state, :stopped, phase: :retry, network: key, reason: stop,
          context: context, attempts: retries, retry: false)
        return false
      end
      now = monotonic
      state = @resumes[key] = Resume.new(true, nil, nil, now + delay, retries + 1)
      state.earliest_retry = now + RETRY_DELAYS.first
      state.revision = @session_revision
      @resume_last_tick ||= resume_wall_time
      @diagnostics.detail(:session_state, :queued, phase: :retry, network: key, delay_ms: delay * 1000,
        attempts: retries + 1, context: context, reason: reason) { |queued| state.context = queued }
      connection_retrying(key, reason)
      @inbox.invalidate
      true
    end

    def tick_resumes
      tick_resume_signals
      blocked = if @operation then :operation_busy
      elsif @pairing then :pairing
      elsif !@session then :no_session
      end
      @resumes.each do |key, state|
        next if state.checked && !state.pending?
        next unless @configured.include?(key)
        if !state.task && connection_blocked?(key)
          cancel_resume(key, :denied)
          next
        end
        reason = if !auto_resume?(key) then :disabled
        elsif blocked then blocked
        elsif connected_network?(key) then :already_connected
        end
        if reason
          if state.blocked != reason
            @diagnostics.detail(:session_state, :skipped, network: key, context: state.context, phase: :check,
              reason: reason, direct: direct?(key))
            state.blocked = reason
          end
          next
        end
        state.blocked = nil
        next if state.retry_at && monotonic < state.retry_at
        # A timer can run inside an unrelated modal dialog. Only inherit the
        # queued retry for this service, never the active foreground command.
        state.context = nil if state.retry_at && !@diagnostics.active_context?(state.context)
        @diagnostics.with_context(state.context) { tick_resume(key, state) }
      end
    end

    def tick_resume(key, state)
      log = @diagnostics
      phase = :check
      if state.task
        return unless state.task.done?
        phase = :take
        outcome = state.task.take
        state.task.close
        state.task = nil
        unless outcome
          issue = :missing_result
          raise Failure.new(:interrupted)
        end
        raise outcome.error if outcome.error
        log.detail(:task_result, :ok, action: :resume, phase: phase, network: key, **state.timings)
        phase = :check
        unless session_key == @session
          issue = :session_changed
          raise Failure.new(:interrupted)
        end
        phase = :response
        page = outcome.value
        unless page
          issue = :missing_result
          raise Failure.new(:service)
        end
        failure = page.errors.assoc(key)
        raise Failure.new(failure.last) if failure
        phase = :apply
        log.detail(:session_state, :start, network: key, phase: phase)
        attach_direct(key, state.client, page)
        state.client = nil
        phase = :finish
        log.record(:session, :ready, network: key, attempt: state.attempt)
        log.detail(:session_state, :ready, network: key, phase: phase, rows: page.chats.size, more: page.more)
        log.preserve_login(state.attempt)
        return
      end

      state.checked = true
      whatsapp = key == "whatsapp"
      unless whatsapp ? saved_whatsapp? : saved_messenger?
        if state.retry_at
          cancel_resume(key, :missing_file)
          connection_stopped(key, :missing_file)
        else
          log.detail(:session_state, :skipped, network: key, phase: :check, reason: :missing_file)
        end
        return
      end
      retrying = !!state.retry_at
      state.retry_at = nil
      state.revision = @session_revision
      state.attempt = log.begin_attempt
      timeout = whatsapp ? 110 : 85
      log.action(:resume, network: key, surface: :background, trigger: retrying ? :retry : :automatic,
        attempts: retrying ? state.retries.to_i + 1 : 1, timeout_ms: timeout * 1000) do |step|
        state.context = Diagnostics.current
        phase = :before
        profile, client = saved_session_client(key)
        state.client = client
        limit = @inbox.limit
        phase = :enqueue
        state.queued_at = state.now
        state.worker_result = :not_started
        state.task = EltenAPI::Tasks.start(key: whatsapp ? :wa_resume : :ms_resume, timeout: timeout) do |token|
          resume_worker(log, key, state, client, profile, limit, token)
        end
        step.result = :queued
      end
      @inbox.invalidate
    rescue StandardError => error
      result = log.trace_error(error)
      reason = result == :error && !error.is_a?(Failure) ? :service : result
      log.with_context(state.context) do
        # A synchronous executor may already have reported this worker failure.
        unless phase == :enqueue && state.started_at
          point = phase == :take ? :task_result : (phase == :enqueue ? :task_queue : :session_state)
          log.detail(point, result, network: key, action: :resume, phase: phase, reason: issue, error: error,
            handled: result != :error,
            worker_stack: (state.worker if reason == :timeout), **state.timings)
        end
        return unless @resumes[key].equal?(state)
        cancel_resume(key, nil)
        log.record(key == "whatsapp" ? :wa_restore : :ms_resume, reason, attempt: state.attempt || 0, error: error)
        log.preserve_login(state.attempt) if state.attempt
        return unless @session && session_key == @session && (!state.revision || state.revision == @session_revision)
        record_failure([key], reason)
        # A transport reporting :service can recover. A programming error
        # or a missing task result is not a request to repeat that code.
        transient = result != :error && !issue
        unless schedule_resume(key, reason, state.retries.to_i, context: state.context, transient: transient)
          clear_retry_problem(key) if reason == :interrupted
          connection_stopped(key, reason)
        end
      end
    end

    def resume_worker(log, key, state, client, profile, limit, token)
      state.started_at = state.now
      state.worker = Thread.current
      state.worker_result = :running
      log.with_attempt(state.attempt, context: state.context) do
        log.detail(:task_worker, :start, network: key, action: :resume, phase: :execute,
          wait_ms: state.started_at - state.queued_at)
        token.raise_if_cancelled!
        if key == "whatsapp"
          client.restore(profile, token)
        else
          step = client.start(profile, true, token)
          raise Failure.new(:browser_required) if step["step"] == "browser"
          raise Failure.new(:unsupported) unless step["step"] == "ready"
        end
        token.raise_if_cancelled!
        page = key == "whatsapp" ? client.initial_snapshot(limit, token) : client.snapshot(["messenger"], limit, token)
        state.worker_result = :completed
        page
      end
    rescue StandardError => error
      result = log.trace_error(error)
      state.worker_result = [:timeout, :interrupted].include?(result) ? :interrupted : :error
      log.detail(:task_worker, result, context: state.context, network: key, action: :resume,
        phase: :execute, handled: result != :error, error: error)
      raise
    ensure
      state.finished_at = state.now
      state.worker = nil
    end
  end
end
