module Communicator
  class VoiceFetch
    attr_reader :started

    def initialize(timeout:, &fetch)
      @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @lock = Mutex.new
      context = @context = Diagnostics.current
      context&.log&.detail(:task_queue, :queued, kind: :voice, timeout_ms: (timeout * 1000).round)
      @task = DiagnosticWorker.start(:voice_fetch, context: context, timeout: timeout) do |token|
        context&.log&.detail(:task_worker, :start, context: context, kind: :voice, wait_ms: elapsed_ms)
        bytes = context ? context.log.with_context(context) { fetch.call(token) } : fetch.call(token)
        @lock.synchronize do
          unless @closed
            @bytes = bytes
            bytes = nil
          end
        end
        nil
      ensure
        AttachmentTransfer.release(bytes)
      end
    rescue EltenAPI::Tasks::Busy => e
      context&.log&.detail(:task_queue, :busy, kind: :voice, reason: :worker_busy, error: e)
      raise
    end

    def inspect = "#<VoiceFetch>"
    def done? = @task.done?

    def wait(token)
      token.sleep(0.02) until done?
      token.raise_if_cancelled!
      take
    ensure
      close
    end

    def take
      outcome = @task.take
      unless outcome
        trace_result(:unavailable, reason: :missing_result)
        raise Failure.new(:unavailable)
      end
      if (error = outcome.error)
        trace_result(@context.log.trace_error(error), error: error) if @context
        raise error if error.is_a?(Failure) || error.is_a?(EltenAPI::Tasks::Cancelled) || error.is_a?(EltenAPI::Tasks::TimedOut)
        raise Failure.new(:service)
      end
      bytes = @lock.synchronize do
        next if @closed
        value, @bytes = @bytes, nil
        value
      end
      unless bytes
        trace_result(:unavailable, reason: :no_content)
        raise Failure.new(:unavailable)
      end
      trace_result(:ok)
      bytes
    end

    def close
      @lock.synchronize do
        return if @closed
        @closed = true
        AttachmentTransfer.release(@bytes)
        @bytes = nil
      end
      unless done?
        @task.cancel
        trace_result(:cancelled)
      end
      @task.close
    end

    private

    def elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started) * 1000).round

    def trace_result(result, **fields)
      @context&.log&.detail(:task_result, result, context: @context, kind: :voice, elapsed_ms: elapsed_ms, **fields)
    end
  end
end
