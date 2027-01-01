# frozen_string_literal: true

class DiagnosticReportTest
  # Pause the first physical operation, not the event mutex. The timeout
  # only prevents a deadlock from hanging the suite. No sleeps or devices.
  def during_log_io(log, method, operation, fail_io: false)
    entered, resume = Queue.new, Queue.new
    first, released = true, false
    store = log.instance_variable_get(:@store)
    store.define_singleton_method(method) do |*args, &block|
      if first
        first = false
        entered << true
        released = resume.pop(timeout: 10)
        raise IOError if fail_io
      end
      super(*args, &block)
    end
    writer = Thread.new { log.public_send(operation) }
    begin
      assert entered.pop(timeout: 5)
      yield
    ensure
      resume << true
      result = writer.value
    end
    assert released, "Producers waited for storage instead of the event mutex"
    result
  end

  def concurrent_audio_rows(log, workers, per_worker)
    start = Queue.new
    threads = workers.times.map do |index|
      Thread.new do
        start.pop
        log.defer_writes { per_worker.times { log.detail(:audio_exchange, total: index) } }
        log.flush(wait: false)
      end
    end
    workers.times { start << true }
    threads.each(&:value)
  end

  def log_sequence(rows)
    rows.map { |row| Integer(row[/ seq=(\d+) /, 1]) }
  end

  def test_concurrent_log_successful_batch_does_not_count_as_overflow
    local_logs do |log, host, _|
      log.mark_fragment
      log.defer_writes { 400.times { log.detail(:audio_buffer, input_waits: 1) } }
      during_log_io(log, :append, :flush) { concurrent_audio_rows(log, 4, 175) }
      fragment = log.fragment
      assert_equal (1..1100).to_a, log_sequence(fragment.rows)
      assert_equal 0, fragment.missing
      refute log.incomplete_read
      counts = fragment.rows.drop(400).map { |line| line[/ thread=(worker-\d+)/, 1] }.tally
      assert_equal [175] * 4, counts.values
      log.close
      assert_equal fragment.rows.reverse, Diagnostics.new(host).report.lines(chomp: true).drop(1)
    end
  end

  def test_concurrent_log_failed_batch_rejoins_newer_rows_in_order_with_one_limit
    # First overflow only after reinstating the failed batch. Then overflow
    # the waiting queue itself while that batch is still in flight.
    [175, 230].each do |per_worker|
      local_logs do |log, host, _|
        clock = log.send(:monotonic_ms)
        log.define_singleton_method(:monotonic_ms) { clock }
        log.mark_fragment
        log.defer_writes { 400.times { log.detail(:audio_buffer) } }
        during_log_io(log, :append, :flush, fail_io: true) { concurrent_audio_rows(log, 4, per_worker) }
        total = 400 + 4 * per_worker
        loss = total - Diagnostics::TRACE_LIMIT
        fragment = log.fragment
        assert log.storage_failed
        assert log.incomplete_read
        assert_equal (loss + 1..total).to_a, log_sequence(fragment.rows)
        assert_equal loss, fragment.missing
        clock += Diagnostics::STORAGE_RETRY_MS
        recovered = log.fragment
        assert_equal fragment.rows, recovered.rows
        assert_equal fragment.missing, recovered.missing
        refute log.storage_failed
        assert log.incomplete_read
        log.close
        assert_equal fragment.rows.reverse, Diagnostics.new(host).report.lines(chomp: true).drop(1)
      end
    end
  end

  def test_concurrent_log_report_marks_overflow_during_that_same_read
    local_logs do |log, _, _|
      log.mark_fragment
      text = during_log_io(log, :lines, :report) { concurrent_audio_rows(log, 8, 115) }
      assert log.incomplete_read
      loss = 920 - Diagnostics::TRACE_LIMIT
      assert_equal (loss + 1..920).to_a.reverse, log_sequence(text.lines.drop(1))
      assert_equal loss, log.fragment.missing
    end
  end

  def test_concurrent_log_fragment_snapshot_crosses_rotation_but_excludes_later_rows
    local_logs do |log, _, root|
      log.record(:session, :ready)
      file = File.join(root, Dir.children(root).fetch(0), "egk.log")
      # Pad one valid pre-marker fixture row. Leave space for the first
      # marked event but not the batch handed to storage by fragment.
      File.binwrite(file, File.binread(file).chomp.ljust(TechnicalLog::MAX_BYTES - 2049) + "\n")
      log.mark_fragment
      log.record(:voice, :media_phone)
      log.defer_writes { 20.times { log.detail(:audio_buffer) } }
      snapshot = during_log_io(log, :lines, :fragment) { concurrent_audio_rows(log, 8, 8) }
      assert File.file?(File.join(File.dirname(file), "egk.old.log"))
      assert_equal (2..22).to_a, log_sequence(snapshot.rows)
      assert_equal 0, snapshot.missing
      assert_equal (2..86).to_a, log_sequence(log.fragment.rows)
      refute log.incomplete_read
    end
  end

  def test_concurrent_log_retired_instance_cannot_clear_the_next_session
    local_logs do |log, host, _|
      log.record(:voice, :media_phone)
      log.close
      current = Diagnostics.new(host)
      current.record(:session, :changed)
      refute Thread.new { log.clear }.value
      assert_includes current.report, "result=changed"
      assert_includes current.report(previous: true), "result=media_phone"
    end
  end

  def test_concurrent_log_failed_clear_keeps_new_memory_rows_in_sequence
    local_logs do |log, _, _|
      log.record(:session, :ready)
      cleared = during_log_io(log, :clear, :clear, fail_io: true) do
        log.mark_fragment
        log.defer_writes { log.record(:voice, :media_phone) }
      end
      refute cleared
      log.record(:ms_sync, :offline)
      assert_equal [3, 2], log_sequence(log.report.lines.drop(1))
      assert_equal [2, 3], log_sequence(log.fragment.rows)
      assert_equal [3], log_sequence(log.last_problem)
    end
  end

  def test_concurrent_log_clear_while_classifying_callback_cannot_restart_a_trace
    local_logs do |log, _, _|
      entered, resume = Queue.new, Queue.new
      log.define_singleton_method(:trace_error) do |error|
        entered << true
        resume.pop(timeout: 10)
        super(error)
      end
      fault = IOError.new
      worker = Thread.new do
        log.guard(:widget_tick) { raise fault }
      rescue IOError => original
        original
      end
      begin
        assert entered.pop(timeout: 5)
        assert log.clear
        assert log.mark_fragment
      ensure
        resume << true
        original = worker.value
      end
      assert_same fault, original
      assert_empty log.fragment.rows
      refute_includes log.report, "callback_failure"
    end
  end

  def test_concurrent_log_cancelled_clear_does_not_resurface_pre_clear_rows
    [EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Cancelled].each do |failure|
      local_logs do |log, _, _|
        log.record(:voice, :media_phone)
        store = log.instance_variable_get(:@store)
        store.define_singleton_method(:clear) { raise failure }
        assert_raises(failure) { log.clear }
        assert log.storage_failed
        log.record(:session, :changed)
        assert_includes log.report, "result=changed"
        refute_includes log.report, "result=media_phone"
        refute_includes log.last_problem.join, "result=media_phone"
      end
    end
  end

  def test_concurrent_log_cancellation_after_write_retries_without_duplicate_rows
    local_logs do |log, host, _|
      log.mark_fragment
      store = log.instance_variable_get(:@store)
      interrupt = true
      store.define_singleton_method(:append) do |line|
        super(line)
        if interrupt
          interrupt = false
          raise EltenAPI::Tasks::Cancelled
        end
      end
      assert_raises(EltenAPI::Tasks::Cancelled) { log.record(:voice, :media_phone) }
      log.record(:session, :changed)
      assert_equal [2, 1], log_sequence(log.report.lines.drop(1))
      assert_equal [1, 2], log_sequence(log.fragment.rows)
      log.close
      current = Diagnostics.new(host)
      current.record(:session, :ready)
      assert_equal [2, 1], log_sequence(current.report(previous: true).lines.drop(1))
    end
  end
end
