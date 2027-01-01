# frozen_string_literal: true

module Communicator
  # EltenAPI::Tasks.start returns a handle. A timeout ends the wait, while
  # the worker may continue and return a value that the handle will discard.
  # Observe that handoff without reading the payload or joining the thread.
  class DiagnosticWorker
    def self.start(job, context:, timeout:, &work)
      return EltenAPI::Tasks.start(timeout: timeout, &work) unless context
      new(job, context, timeout, caller_locations(1, 1).first, &work)
    end

    def initialize(job, context, timeout, location, &work)
      @log, @context, @job, @location = context.log, context, job, location
      @limit = (timeout * 1000).round
      @lock = Mutex.new
      @result = :not_started
      @queued = now
      @task = EltenAPI::Tasks.start(timeout: timeout) { |token| execute(token, &work) }
    end

    def inspect = "#<DiagnosticWorker>"
    def done? = @task.done?
    def cancel = @task.cancel

    def take
      outcome = @task.take
      error = outcome&.error
      result = if !outcome then :missing
      elsif error then @log.trace_error(error)
      else :ok
      end
      finish(result, :take, error)
      outcome
    end

    def close
      # Some consumers (e.g. typing indicators) never use the return value.
      # Do not consume it or change the cancellation policy for diagnostics.
      begin
        state = @task.state if !@observed && @task.respond_to?(:state)
        result = case state
        when :timed_out then :timeout
        when :failed then :service
        when :cancelled then :interrupted
        else :superseded
        end
        finish(result, state == :cancelled ? :cancel : :close) unless @observed
      rescue StandardError
        # State inspection is optional. Close the underlying handle even
        # when it has already been released by its owner.
      end
      @task.close
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

    def execute(token)
      @lock.synchronize do
        @worker = Thread.current
        @started = now
        @result = :running
      end
      result = :interrupted
      value = @log.with_context(@context) { yield token }
      result = :completed
      value
    rescue EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Cancelled
      raise
    rescue StandardError, LoadError => error
      result = :error
      raise
    ensure
      ended = now
      failure = capture_failure(error) if error
      late = @lock.synchronize do
        @worker = nil
        @result = result
        @ended = ended
        @failure = failure unless @observed
        @observed
      end
      if late
        event(error ? @log.trace_error(error) : :superseded, :finish, result,
          elapsed_ms: @ended - @queued, work_ms: @ended - @started, discarded: true, error: error)
      end
    end

    def capture_failure(error)
      code = @log.trace_error(error)
      code = :error unless Symbol === code && Diagnostics::RESULTS.include?(code)
      [code, TechnicalLog.snapshot_exception(error)].freeze
    rescue StandardError
      nil
    end

    def finish(result, phase, error = nil)
      worker, status, started, ended, tick, failure = @lock.synchronize do
        return if @observed
        @observed = true
        saved, @failure = @failure, nil
        [@worker, @result, @started, @ended, now, saved]
      end
      # Handle#refresh may have discarded the worker's exception. Report
      # the actual failure once, before the separate decision by Elten.
      if failure && (phase != :take || !error || EltenAPI::Tasks::TimedOut === error || EltenAPI::Tasks::Cancelled === error)
        event(failure.first, :execute, status, elapsed_ms: ended - @queued, work_ms: ended - started,
          discarded: true, error: failure.last)
      end
      return if result == :ok && @log.level != "DEBUG"
      return if result == :superseded && status == :completed && @log.level != "DEBUG"
      # Capture the stack at the decision point, never after thread reuse.
      sample = worker&.backtrace_locations(0, 12) if result == :timeout
      event(result, phase, status, elapsed_ms: tick - @queued, wait_ms: started && started - @queued,
        work_ms: ended && ended - started, handoff_ms: ended && tick - ended,
        discarded: phase != :take || %i[timeout interrupted missing].include?(result), worker_stack: sample, error: error)
    rescue StandardError
      # A sampling problem must never replace a receipt or a task exception.
      nil
    end

    def event(result, phase, status, **fields)
      @log.detail(:task_handoff, result, job: @job, phase: phase, worker_result: status,
        timeout_ms: @limit, location: @location, context: @context, **fields)
    rescue StandardError
      nil
    end
  end
end
