module Communicator
  class Diagnostics
    include DiagnosticTrace
    include DiagnosticSession
    LIMIT = 120
    TRACE_LIMIT = 800
    STORAGE_RETRY_MS = 5_000
    RETAINED_LIMIT = 24
    BACKGROUND = %i[poll wa_sync ms_sync].freeze
    ACTIONS = %i[reply edit react delete_message delete_message_scopes forward document album download save_attachment video_playback audio_playback record_voice prepare_voice send_voice send_poll presence
      first_message mute pin wa_older wa_recover_unread wa_recovery wa_cache wa_closing ms_closing td_closing session].freeze
    PROGRESS = %i[start ok ready ms_fresh ms_local incoming_voice incoming_video waiting_invitation preparing_offer sending_join
      join_sent joined media_connected peer_ringing].freeze
    MESSAGE_STAGES = %i[ms_text ms_visible ms_recent].freeze
    # Keep recent failures available in memory when the profile cannot be written.
    CALL_STAGES = %i[wa_dial wa_answer wa_call_audio wa_call_text wa_call_end
      ms_incoming ms_dial ms_answer ms_setup ms_call_audio ms_call_end].freeze
    STAGES = %i[action detail probe authorization manual discovery listener registration browser consent presence schedule_target
      callback exchange accounts selection chats chat history message_info mute pin wa_bridge wa_save wa_forget wa_restore wa_code wa_wait wa_sync wa_logout contacts first_message voice document reply edit react receipt refresh poll
      record_voice prepare_voice send_voice send_poll album download save_attachment video_playback audio_playback calls ringtone reject_call forward delete_message delete_message_scopes
      wa_paired wa_reconnect wa_checkpoint wa_recovery wa_older wa_recover_unread wa_cache session credentials internal environment pkce
      ms_bridge ms_keys ms_login ms_resume ms_confirm ms_sync ms_restore ms_forget ms_closing wa_closing
      td_bridge td_workspace td_start td_initial td_profile td_parameters td_phone td_email td_email_code
      td_code td_password td_other_device td_ready td_closing td_closed td_logout td_unsupported].concat(CALL_STAGES, MESSAGE_STAGES).freeze
    RESULTS = %i[storage secret_tool binary macos_version start ok interrupted timeout offline credentials expired busy send_wait service format message_too_long join_unavailable schedule_storage schedule_full schedule_time
      unavailable readonly uncertain unsupported unsafe denied browser listener invalid_callback invalid_code rate_limited encryption history_pin browser_required
      account_suspended sms_unavailable
      history_missing history_unavailable history_exhausted history_failed
      state rejected disconnected ready changed error empty partial cache_error unread_missing elten_login td_storage td_state td_account td_chats
      td_voice_denied td_audio_denied td_document_denied td_poll_denied td_sim td_photo_denied td_video_denied td_photo_limits td_video_format
      call_failed call_declined call_missed group_changed group_unavailable control_lost frames_lost capture_changed cleanup_failed cleanup_slow filter_unavailable
      connection_cleanup_failed
      ms_cached ms_pin ms_local ms_fresh
      ms_read_changed ms_read_activity ms_read_sender ms_read_system ms_read_failed
      incoming_voice incoming_video waiting_invitation preparing_offer sending_join join_sent joined media_connected peer_ringing
      recording recording_empty recording_format recording_read recording_encode voice_output voice_call voice_encryption
      audio video_no_audio video_start_failed
      media_host media_network media_response media_missing media_phone media_request media_mismatch media_storage media_kind_unsupported mention_edit
      album_partial album_limit caption_unsupported caption_omitted caption_unconfirmed
      wa_pair_offline wa_unconfirmed wa_replaced wa_outdated wa_ban wa_refused].concat(EXTRA_RESULTS).freeze
    Entry = Data.define(:number, :attempt, :timestamp, :stage, :result, :ms, :http, :line)
    Step = Struct.new(:http, :result, :substep)
    Context = Data.define(:log, :operation, :stage, :network, :source, :epoch, :trace, :parent, :background, :input_at, :origin) do
      def inspect = "#<Diagnostics::Context>"
    end
    SOURCES = %i[manual manual_takeover autoplay prefetch].freeze
    IDENTIFIERS = { "wa" => "whatsapp", "ms" => "messenger", "td" => "telegram" }.freeze
    BEEPER = %i[authorization manual discovery listener registration browser consent callback exchange accounts
      probe credentials environment pkce].freeze
    LOGIN = %i[wa_bridge wa_restore wa_code wa_wait wa_paired wa_save ms_bridge ms_keys
      ms_login ms_resume ms_confirm td_bridge td_workspace td_start
      td_initial td_profile td_parameters td_phone td_email td_email_code td_code td_password td_other_device td_ready].freeze
    attr_reader :level, :storage_failed, :incomplete_read, :epoch

    def initialize(host = nil)
      @lock = Mutex.new
      @storage_lock = Mutex.new
      @attempt = @number = @operation = @epoch = 0
      @prefix = SecureRandom.hex(4)
      @runtime = TechnicalLog.runtime
      @started = monotonic_ms
      @trace_entries = []
      @pending_lines = []
      @pending_bytes = 0
      @level = "INFO"
      @level_changes = 0
      build = host.build_id if host.respond_to?(:build_id)
      @version = build.is_a?(Integer) && build.between?(1, 2_147_483_647) ? "#{VERSION}.#{build}" : VERSION
      @task_attempts = {}
      @entries, @last_login, @call_steps, @message_steps = [], [], [], []
      @last_issues, @last_actions = {}, {}
      if host && host.respond_to?(:data_path)
        store = TechnicalLog.new(host)
        @store = store if store.available?
      end
    rescue SystemCallError, IOError, ArgumentError, Failure => e
      storage_problem(:open, e)
      @storage_failed = true
    end

    def level=(value)
      level = TechnicalLog::LEVELS.find { |name| name == value }
      return unless level
      @lock.synchronize do
        @level_changes += 1 unless @level == level
        @level = level
      end
    end

    def self.current = Thread.current[:egk_operation]

    def self.size_bucket(bytes)
      return :unknown unless bytes.is_a?(Integer) && bytes.positive?
      return :small if bytes <= 1024 * 1024
      return :medium if bytes <= Document::MAX_BYTES
      bytes <= 100 * 1024 * 1024 ? :large : :huge
    end

    def begin_attempt
      @lock.synchronize { @attempt += 1 }
    end

    def with_attempt(attempt, context: Diagnostics.current)
      worker = Thread.current
      previous = @lock.synchronize { @task_attempts[worker].tap { @task_attempts[worker] = attempt } }
      with_context(context) { yield }
    ensure
      @lock.synchronize { previous ? @task_attempts[worker] = previous : @task_attempts.delete(worker) }
    end

    def preserve_login(attempt = nil)
      @lock.synchronize do
        records = @entries.select { |entry| entry.attempt == (attempt || @attempt) }
        records = (@last_login + records).uniq(&:number) if attempt
        @last_login = records.last(40)
      end
    end

    # A timer can fire while a form or a confirmation is open. Its poll must
    # not appear as a child of the foreground action that happened to be active.
    def poll_context(network: nil)
      @lock.synchronize { context_for(:poll, network, nil, parent: nil) }
    end

    def track(stage, network: nil, source: nil, context: nil)
      previous = Diagnostics.current
      context ||= @lock.synchronize { context_for(stage, network, source) }
      Thread.current[:egk_operation] = context
      step = Step.new
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      location = caller_locations(1, 1).first
      record(stage, :start, context: context, location: location)
      result = :error
      begin
        value = yield step
        result = step.result || :ok
        value
      rescue Failure => e
        error = e
        result = e.reason
        raise
      rescue EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Busy => e
        result = trace_error(e)
        error = e
        raise
      rescue StandardError => e
        error = e
        raise
      ensure
        elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        record(stage, result, ms: elapsed.round, http: step.http, context: context, location: location, error: error)
      end
    ensure
      Thread.current[:egk_operation] = previous
    end

    def record(stage, result, ms: nil, http: nil, attempt: nil, context: nil, location: nil, error: nil, network: nil)
      stage = :internal unless stage.is_a?(Symbol) && STAGES.include?(stage)
      result = :error unless result.is_a?(Symbol) && RESULTS.include?(result)
      http = nil unless http.is_a?(Integer) && http.between?(100, 599)
      ms = nil unless ms.is_a?(Integer) && ms.between?(0, 7_200_000)
      error ||= $! if result == :error
      location ||= caller_locations(1, 1).first
      @lock.synchronize do
        return if @closed || (context && !context.log.equal?(self))
        context ||= context_for(stage, network, nil)
        return if context.epoch != @epoch
        attempt ||= @task_attempts[Thread.current] || @attempt
        attempt = 0 unless attempt.is_a?(Integer) && attempt.between?(0, @attempt)
        level = severity(stage, result, error)
        fields = ["stage=#{stage}", "result=#{result}"]
        fields << "source=#{context.source}" if context.source
        fields << "login=#{attempt}" if attempt.positive? && (LOGIN.include?(stage) || BEEPER.include?(stage))
        site = TechnicalLog.frame(location)
        fields << "at=#{site}" if site
        fields.concat(TechnicalLog.exception_fields(error))
        fields << "http=#{http}" if http
        fields << "duration_ms=#{ms}" if ms
        fields << "timeout_ms=10000" if result == :send_wait
        entry = append(context, stage, result, ms, http, attempt, level, fields)
        return unless entry
        remember(@last_issues, [stage, result], entry) unless PROGRESS.include?(result)
        remember(@last_actions, stage, entry) if ACTIONS.include?(stage) && result != :start
        steps = @message_steps if MESSAGE_STAGES.include?(stage)
        steps = @call_steps if CALL_STAGES.include?(stage)
        if steps
          steps << entry
          steps.shift if steps.size > 20
        end
      end
      flush
      nil
    end

    def bridge(context, network, queue_ms:, run_ms:, trace: nil, abandoned: false, error: nil, result: nil, **values)
      entry = @lock.synchronize do
        return if @closed || context.epoch != @epoch || !context.log.equal?(self)
        network = TechnicalLog::NETWORKS.find { |name| name == network }
        return unless network
        result ||= error ? trace_error(error) : :ok
        result = :error unless result.is_a?(Symbol) && RESULTS.include?(result)
        fields = ["stage=#{context.stage}", "bridge=#{network}", "result=#{result}"]
        fields << "queue_ms=#{queue_ms}" if queue_ms.is_a?(Integer) && queue_ms.between?(0, 7_200_000)
        fields << "run_ms=#{run_ms}" if run_ms.is_a?(Integer) && run_ms.between?(0, 7_200_000)
        fields.concat(DiagnosticTrace.fields(values))
        fields << "discarded=true" if abandoned
        fields.concat(TechnicalLog.media_fields(trace))
        fields.concat(TechnicalLog.exception_fields(error))
        level = severity(context.stage, result, error)
        if result == :ok
          level = abandoned || trace || queue_ms.to_i > 500 || !context.background ? "INFO" : "DEBUG"
        end
        return if level == "DEBUG" && @level != "DEBUG"
        append(context.with(network: network), context.stage, result, nil, nil, 0, level, fields, extra: true)
      end
      flush if entry
      entry
    end

    def entries
      @lock.synchronize { @entries.dup }
    end

    # Keep timestamps, thread and sequence numbers on the producer. No file
    # operation, including a report on another thread, holds the event lock.
    def defer_writes
      previous = Thread.current[:egk_defer_log_writes]
      Thread.current[:egk_defer_log_writes] = true
      yield
    ensure
      Thread.current[:egk_defer_log_writes] = previous
    end

    def flush(wait: true)
      return if Thread.current[:egk_defer_log_writes] || @pending_lines.empty?
      return @storage_lock.synchronize { persist unless @closed } if wait
      return unless @storage_lock.try_lock
      begin
        persist unless @closed
      ensure
        @storage_lock.unlock
      end
    end

    def close
      @storage_lock.synchronize do
        return if @closed
        @lock.synchronize { @closed = true }
        persist(final: true)
      end
    end

    def clear
      @storage_lock.synchronize do
        # A late callback on a retired logger must not erase the next
        # session's files when it happens to use the same profile.
        return false if @closed
        @lock.synchronize do
          @epoch += 1
          @marker = @workers = nil
          [@entries, @trace_entries, @last_login, @call_steps, @message_steps, @last_issues, @last_actions].each(&:clear)
          @pending_lines.clear
          @pending_bytes = 0
          @incomplete_read = @dropped_lines = @clear_failed = false
        end
        @retry_at = nil
        @write_issue = @recovered_at = @read_issues = nil
        @failed_writes = 0
        @store&.clear
        @storage_failed = false if @store
        true
      rescue StandardError => e
        # A failed erase must not put records from before clear back in the report.
        @lock.synchronize { @clear_failed = @storage_failed = true }
        storage_problem(:clear, e)
        raise if e.is_a?(EltenAPI::Tasks::Cancelled) || e.is_a?(EltenAPI::Tasks::TimedOut)
        false
      end
    end

    def operation(id)
      return [] unless id.is_a?(String) && id.match?(/\A[a-f0-9]{8}-\d+\z/)
      lines = trace_lines
      linked_lines(lines, lines.find { |line| line.include?(" op=#{id} ") })
    end

    def last_problem(network: nil)
      lines = trace_lines
      last = lines.reverse_each.find do |line|
        (!network || line.include?(" module=#{network} ")) && line.match?(/\A\S+ (?:WARNING|ERROR|CRITICAL) /)
      end
      linked_lines(lines, last)
    end

    def report(previous: false, network: nil, minimum: nil, overview: false)
      lines = @storage_lock.synchronize do
        return "" if @closed
        persist
        @incomplete_read = !!@dropped_lines
        @read_issues = []
        read_lines(previous, summarise_polls: !overview).reverse
      end
      lines.select! { |line| line.include?(" module=#{network} ") } if network
      if (minimum_index = TechnicalLog::LEVELS.index(minimum))
        allowed = TechnicalLog::LEVELS.drop(minimum_index)
        lines.select! { |line| allowed.include?(line[/\A\S+ (\w+) /, 1]) }
      end
      lines = issue_overview(lines) if overview
      lines.unshift(previous ? "EGK | #{Communicator.binary_target}" : "EGK #{VERSION} | #{Communicator.binary_target} | #{@level}")
      lines << Language.text("No events.") if lines.length == 1
      lines.join("\r\n")
    end

    private

    # A bad archive must neither hide the active log nor disable future writes.
    def read_lines(previous, summarise_polls: false)
      return previous ? [] : memory_lines(summarise_polls).reverse unless @store && !@clear_failed
      lines = @store.lines(previous) do
        storage_problem(previous ? :archive : :read)
        @incomplete_read = true
      end
      # A write can be interrupted after the OS accepted the bytes. A retry
      # then has the same full line, including session, operation and sequence.
      return lines.uniq if previous
      pending = @lock.synchronize do
        @incomplete_read ||= !!@dropped_lines
        @pending_lines.dup
      end
      (lines + pending).uniq
    rescue EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut
      raise
    rescue StandardError => e
      @incomplete_read = true
      storage_problem(previous ? :archive : :read, e)
      return [] if previous
      pending = @lock.synchronize { @pending_lines.dup }
      (memory_lines(summarise_polls).reverse + pending).uniq.sort_by { |row| row[/ seq=(\d+) /, 1].to_i }
    end

    def trace_lines
      @storage_lock.synchronize do
        return [] if @closed
        persist
        @incomplete_read = !!@dropped_lines
        @read_issues = []
        (read_lines(true) + read_lines(false)).uniq
      end
    end

    def linked_lines(lines, row)
      return [] unless row
      trace = row[/ trace=([a-f0-9]{8}-\d+) /, 1]
      return lines.select { |line| line.include?(" trace=#{trace} ") } if trace
      id = row[/ op=([a-f0-9]{8}-\d+) /, 1]
      id ? lines.select { |line| line.include?(" op=#{id} ") } : []
    end

    def context_for(stage, network, source, parent: Diagnostics.current, trigger: nil, origin: nil)
      stage = :internal unless STAGES.include?(stage)
      parent = nil unless parent.is_a?(Context) && parent.log.equal?(self)
      key = network.to_s
      network = TechnicalLog::NETWORKS.find { |name| name == key }
      unless network
        network = IDENTIFIERS[stage.to_s.split("_", 2).first] || (BEEPER.include?(stage) ? "beeper" : parent&.network || "egk")
      end
      source = nil unless SOURCES.include?(source)
      @operation += 1
      op = "#{@prefix}-#{@operation}".freeze
      # Measure from receipt of this command inside EGK, never from a global
      # keyboard event. Independent timers and automatic actions start afresh.
      input_at = parent&.input_at unless trigger
      input_at = monotonic_ms if %i[space enter menu shortcut button menu_or_shortcut select click submit].include?(trigger)
      Context.new(self, op, stage, network, source, parent&.epoch || @epoch, parent&.trace || op, parent&.operation,
        parent ? parent.background : BACKGROUND.include?(stage), input_at, origin || parent&.origin)
    end

    def severity(stage, result, error)
      return "CRITICAL" if result == :connection_cleanup_failed || (result == :error && error && !error.is_a?(Failure))
      return "WARNING" if WARNINGS.include?(result) || %i[busy partial cache_error unread_missing cleanup_slow media_missing ms_cached].include?(result)
      return "INFO" if NORMAL.include?(result) || %i[interrupted disconnected changed call_missed call_declined].include?(result)
      return "ERROR" unless PROGRESS.include?(result)
      BACKGROUND.include?(stage) ? "DEBUG" : "INFO"
    end

    def append(context, stage, result, ms, http, attempt, level, fields, extra: false)
      return if TechnicalLog::LEVELS.index(level) < TechnicalLog::LEVELS.index(@level)
      time = timestamp
      @number += 1
      trace_execution(fields)
      elapsed = monotonic_ms
      fields << "trace=#{context.trace}" << "seq=#{@number}" << "rel_ms=#{elapsed - @started}"
      fields << "input_ms=#{elapsed - context.input_at}" if context.input_at
      fields << "parent=#{context.parent}" if context.parent
      # High thresholds and rotation can remove the initial INFO row.
      # Keep the originating command on the failure, even in a later callback.
      if context.origin && %w[WARNING ERROR CRITICAL].include?(level)
        fields << context.origin
      end
      if !context.parent && (result == :start || stage == :session || %w[WARNING ERROR CRITICAL].include?(level))
        fields << @runtime << "threshold=#{@level}"
      end
      line = "#{time} #{level} op=#{context.operation} module=#{context.network} egk=#{@version} #{fields.join(' ')}".freeze
      entry = Entry.new(@number, attempt, time.freeze, stage, result, ms, http, line)
      buffer, limit = extra ? [@trace_entries, TRACE_LIMIT] : [@entries, LIMIT]
      buffer << entry
      buffer.shift if buffer.size > limit
      queue_line(line)
      entry
    end

    # Keep only accepted, already sanitised lines. After a temporary failure
    # retry in a single bounded write, never once for each queued event.
    def queue_line(line)
      return unless @store && !@clear_failed
      @pending_lines << line
      @pending_bytes += line.bytesize + 1
      trim_pending
    end

    def trim_pending
      while @pending_lines.size > TRACE_LIMIT || @pending_bytes > TechnicalLog::MAX_BYTES
        @pending_bytes -= @pending_lines.shift.bytesize + 1
        @dropped_lines = true
      end
    end

    # Hand the current batch to the writer. New entries have their own
    # bounded queue and cannot evict lines that are already being written.
    def persist(final: false)
      return unless @store && !@clear_failed
      return if !final && @retry_at && monotonic_ms < @retry_at
      batch, bytes = @lock.synchronize do
        return if @pending_lines.empty?
        current = [@pending_lines, @pending_bytes]
        @pending_lines = []
        @pending_bytes = 0
        current
      end
      begin
        @store.append(batch.one? ? batch.first : batch.join("\n"))
        written = true
      ensure
        unless written
          @lock.synchronize do
            @pending_lines = batch.concat(@pending_lines)
            @pending_bytes += bytes
            trim_pending
          end
        end
      end
      @retry_at = nil
      @recovered_at = monotonic_ms - @started if @storage_failed
      @storage_failed = false
    rescue EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut
      raise
    rescue StandardError => e
      @storage_failed = true
      storage_problem(:write, e)
      @retry_at = monotonic_ms + STORAGE_RETRY_MS
    end

    def memory_lines(summarise_polls)
      snapshot, pending = @lock.synchronize do
        rows = @last_login + @call_steps + @message_steps + @last_issues.values + @last_actions.values + @entries + @trace_entries
        [rows, @pending_lines.dup]
      end
      polls = {}
      rows = snapshot.uniq(&:number).sort_by(&:number).reverse_each.filter_map do |item|
        if summarise_polls && BACKGROUND.include?(item.stage)
          key = [item.attempt, item.stage, item.result, item.http, item.line.include?(" bridge="), item.line[/ module=(\w+)/, 1]]
          next if polls[key]
          polls[key] = true
        end
        item.line
      end
      return rows if pending.empty?
      # On failed erase the queue ends at the failure, but the memory
      # buffers keep accepting events. The queue is no longer a suffix.
      return (rows | pending).sort_by { |row| -row[/ seq=(\d+) /, 1].to_i } if @clear_failed
      pending.reverse + (rows - pending)
    end

    # A repeating failure must not evict other kinds of problems. Keep only
    # the most recent occurrence per key outside the ordinary event ring.
    def remember(history, key, entry)
      history.delete(key)
      history[key] = entry
      history.shift if history.length > RETAINED_LIMIT
    end

  end
end
