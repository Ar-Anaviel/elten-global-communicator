# frozen_string_literal: true

module Communicator
  # Tasks.run updates this object on the UI thread. A spoken progress title
  # can outlive a download and mask the first words of the recording.
  class PlaybackWait
    def initialize(token)
      @token = token
      @due = now + 1.0
    end

    def update
      return if @cancelled || !Communicator.foreground?
      if key_pressed?(:key_escape)
        @cancelled = true
        play_sound("cancel") if @token.cancel
        return
      end
      return if @opened || now < @due
      modal_interaction_open
      @opened = true
      unless waiting_opened
        @owns_waiting = true
        waiting
      end
    end

    def close
      return unless @opened
      @opened = false
      begin
        waiting_end if @owns_waiting
      ensure
        modal_interaction_close
      end
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # Elten controls the worker and chooses the final outcome. A cancellation
  # may supersede success or a worker error. Measure both sides of the
  # handoff without inspecting the task title, payload or return value.
  class DiagnosticTask
    def self.run(job, context: Diagnostics.current, **options, &work)
      return EltenAPI::Tasks.run(**options, &work) unless context
      # Carry even an invalidated context to the new thread. Otherwise
      # nested records could restart an operation erased by the user.
      unless context.log.active_context?(context)
        return EltenAPI::Tasks.run(**options) do |progress, token|
          context.log.with_context(context) { work.call(progress, token) }
        end
      end
      new(job, context, caller_locations(1, 1).first).run(options, &work)
    end

    def initialize(job, context, location)
      @log, @context, @location = context.log, context, location
      @job = job
      @worker_result = :not_started
    end

    def run(options)
      timeout = options[:timeout]
      event(:task_queue, :queued, timeout_ms: timeout && (timeout * 1000).round)
      token = options[:cancellation_token]
      @queued_at = now
      registration = token.on_cancel { |reason| cancelled(reason) } if token.respond_to?(:on_cancel)
      result = :interrupted
      value = EltenAPI::Tasks.run(**options) do |progress, active_token|
        @log.with_context(@context) do
          @worker = Thread.current
          @worker_result = :running
          @started_at = now
          event(:task_worker, :start, wait_ms: @started_at - @queued_at)
          begin
            output = yield progress, active_token
            @worker_result = :completed
            output
          rescue EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Cancelled
            @worker_result = :interrupted
            raise
          rescue StandardError, LoadError => e
            @worker_result = :error
            @worker_error = e
            raise
          ensure
            @ended_at = now
            @worker = nil
          end
        end
      end
      result = :ok
      value
    rescue StandardError, LoadError => error
      result = classify(error)
      raise
    ensure
      registration&.close
      if @queued_at
        finished = now
        if @worker_error && !@worker_error.equal?(error)
          event(:task_worker, classify(@worker_error), error: @worker_error, phase: :finish)
        end
        event(:task_result, result, error: error, worker_result: @worker_result,
          elapsed_ms: finished - @queued_at, work_ms: @ended_at && @ended_at - @started_at,
          handoff_ms: @ended_at && finished - @ended_at, cancelled: !!@cancelled_at,
          cancel_ms: @cancelled_at && finished - @cancelled_at, worker_stack: @sample)
      end
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

    def classify(error)
      if @job == :telegram_library || @job == :source_download
        return :unsafe if defined?(VerifiedDownload::IntegrityError) && VerifiedDownload::IntegrityError === error
        return :timeout if defined?(Net::OpenTimeout) && Net::OpenTimeout === error
        return :timeout if defined?(Net::ReadTimeout) && Net::ReadTimeout === error
        return :unavailable if defined?(OpenSSL::SSL::SSLError) && OpenSSL::SSL::SSLError === error
        return :unavailable if LoadError === error || IOError === error || SystemCallError === error
      end
      @log.trace_error(error)
    end

    # Called synchronously before Elten interrupts the worker. No file I/O,
    # logging lock, other thread enumeration, or inspection of local variables.
    def cancelled(reason)
      @cancelled_at = now
      @sample = @worker&.backtrace_locations(0, 12) if reason.is_a?(EltenAPI::Tasks::TimedOut)
    rescue StandardError
      nil
    end

    def event(point, result, **fields)
      @log.detail(point, result, **fields, job: @job, context: @context, location: @location)
    end
  end
end
