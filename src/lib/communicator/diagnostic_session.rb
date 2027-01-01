# frozen_string_literal: true

module Communicator
  # A marker belongs to a single in-memory log, not to the report window.
  # It holds no events. Rotation, retention and deletion still apply.
  module DiagnosticSession
    Marker = Data.define(:epoch, :number, :threshold, :changes, :time, :tick)
    Fragment = Data.define(:rows, :missing, :threshold, :runtime, :start_time, :end_time, :elapsed_ms, :end_level, :changes)

    # Measure work inside EGK, never time between host callbacks (menus,
    # sleep and foreground changes can legitimately suspend those).
    TICK_LIMIT_MS = 500
    Tick = Struct.new(:epoch, :start, :since, :step, :longest, :longest_ms)
    private_constant :Tick

    def begin_tick
      now = monotonic_ms
      Tick.new(@epoch, now, now, :session, :session, 0)
    end

    def tick_phase(tick, step)
      now = monotonic_ms
      elapsed = now - tick.since
      if elapsed > tick.longest_ms
        tick.longest_ms = elapsed
        tick.longest = tick.step
      end
      tick.step = step
      tick.since = now
    end

    def finish_tick(tick, error, failure_step)
      tick_phase(tick, nil)
      elapsed = tick.since - tick.start
      # Writing the warning must not double the stall or keep generating
      # more warnings when it is the only item left to write next tick.
      slow_write = !error && tick.longest == :log_flush && tick.longest_ms >= TICK_LIMIT_MS
      repeated = slow_write && @slow_write_epoch == tick.epoch
      @slow_write_epoch = slow_write ? tick.epoch : nil
      return if repeated
      return if elapsed < TICK_LIMIT_MS && !error
      # On an early return Ruby may show both the ensure block and tick.
      sites = caller_locations(1, 5)
      entry = sites.find { |site| site.path != sites.first.path || site.base_label != sites.first.base_label }
      defer_writes do
        detail(:hub_tick, error ? trace_error(error) : :stalled, context: nil, expected_epoch: tick.epoch,
          location: entry || sites.first, elapsed_ms: elapsed, threshold_ms: TICK_LIMIT_MS,
          tick_step: failure_step, longest_step: tick.longest, work_ms: tick.longest_ms, error: error)
      end
    rescue StandardError
      # Timing must not turn a successful update into a disconnect.
      nil
    end

    def mark_fragment
      @lock.synchronize do
        return false if @closed
        @marker = Marker.new(@epoch, @number, @level, @level_changes, timestamp, monotonic_ms)
        true
      end
    end

    def fragment
      # Take the end time, threshold and sequence at the same instant.
      # Neither slow file reads nor concurrent appends extend this window.
      marker, limit, ending, elapsed, level, changes = @lock.synchronize do
        return if @closed || @marker&.epoch != @epoch
        [@marker, @number, timestamp, monotonic_ms - @marker.tick, @level, @level_changes - @marker.changes]
      end
      rows = trace_lines.select do |row|
        row.include?(" op=#{@prefix}-") && (seq = row[/ seq=(\d+) /, 1]) &&
          seq.to_i.between?(marker.number + 1, limit)
      end
      @lock.synchronize do
        return if @closed || @epoch != marker.epoch || !marker.equal?(@marker)
        Fragment.new(rows, [limit - marker.number - rows.size, 0].max, marker.threshold, @runtime,
          marker.time, ending, elapsed, level, changes)
      end
    end

    # Elten controls the main loop and its error handler. Do not intercept
    # other programmes' exceptions or turn a successful tick into a log row.
    def guard(callback)
      epoch = @epoch
      yield
    rescue StandardError => error
      begin
        if @epoch == epoch && !@closed
          detail(:callback_failure, trace_error(error), callback: callback, expected_epoch: epoch,
            location: caller_locations(1, 1).first, error: error)
        end
      rescue StandardError
        # A diagnostic failure must never replace the original exception.
      end
      raise
    end

    def storage_notes
      @storage_lock.synchronize do
        return [] if @closed
        notes = Array(@read_issues).dup
        if @write_issue
          status = "#{@write_issue} failures=#{@failed_writes}"
          status << " recovered_rel_ms=#{@recovered_at}" if @recovered_at
          notes << status
        end
        notes
      end
    end

    private

    def timestamp = Time.now.strftime("%Y-%m-%dT%H:%M:%S.%L%z").freeze

    # Never attempt to put the logger's own failure back through the
    # failing writer. Keep only the latest sanitised diagnosis in memory.
    def storage_problem(phase, error = nil)
      fields = ["log_io=#{phase}", "rel_ms=#{monotonic_ms - @started}"]
      if error
        fields.concat(TechnicalLog.exception_fields(error).first(3))
      else
        fields << "result=damaged"
      end
      if phase == :read || phase == :archive
        (@read_issues ||= []) << fields.join(" ")
      else
        @write_issue = fields.join(" ")
        @failed_writes = @failed_writes.to_i + 1
        @recovered_at = nil
      end
    end

    # Called only by append, under @lock. Anonymous numbers do not retain
    # finished workers, system thread IDs, names or account identifiers.
    def trace_execution(fields)
      if Thread.current.equal?(Thread.main)
        fields << "thread=main"
      else
        @workers ||= ObjectSpace::WeakMap.new
        number = @workers[Thread.current] ||= (@worker_number = @worker_number.to_i + 1)
        fields << "thread=worker-#{number}"
      end
    end

    # Only the optional overview is grouped. Keep the latest full row so
    # selecting an operation always leads back to the original trace.
    # A measured wait varies across attempts. A configured deadline distinguishes them.
    VOLATILE = %r{\ (?:op|trace|parent|seq|thread|rel_ms|input_ms|duration_ms|elapsed_ms|queue_ms|run_ms|
      wait_ms|work_ms|handoff_ms|cancel_ms|ipc_launch_ms|ipc_write_ms|ipc_read_ms|ipc_first_ms|
      (?:go_)?(?:elapsed|wait|prepare|upload|send|ack|download|verify|http|generate|read|write|max_read|max_write)_ms)=\S+}x

    def issue_overview(lines)
      grouped = {}
      lines.each do |line|
        next unless line.match?(/\A\S+ (?:WARNING|ERROR|CRITICAL) /)
        key = line.sub(/\A\S+ /, "").gsub(VOLATILE, "")
        summary = grouped[key] ||= [line, 0, nil]
        summary[1] += 1
        summary[2] = line[/\A\S+/]
      end
      grouped.values.map { |line, count, first| "#{line} occurrences=#{count} first_at=#{first}" }
    end
  end
end
