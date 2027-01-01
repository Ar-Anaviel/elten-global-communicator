# frozen_string_literal: true

class DiagnosticReportTest
  # Keep the real per-profile store and substitute only the clock and a
  # temporary write failure. No timeouts or live profile files are needed.
  WriteFault = Struct.new(:blocked, :writes, :time)

  def block_log_writes(log)
    fault = WriteFault.new(true, 0, log.send(:monotonic_ms))
    log.define_singleton_method(:monotonic_ms) { fault.time }
    store = log.instance_variable_get(:@store)
    store.define_singleton_method(:append) do |line|
      fault.writes += 1
      raise IOError, "private-failure" if fault.blocked
      super(line)
    end
    fault
  end

  def test_log_recovery_retries_one_batch_and_preserves_sequence
    local_logs do |log, host, _|
      fault = nil
      log.action(:video, network: :whatsapp, trigger: :space) do |step|
        fault = block_log_writes(log)
        log.detail(:media_download, :media_missing)
        log.record(:voice, :media_phone)
        step.result = :media_missing
      end
      assert log.storage_failed
      rows = log.last_problem
      assert_equal %w[1 2 3 4], rows.map { |row| row[/ seq=(\d+)/, 1] }
      assert_equal rows.reverse, log.report.lines(chomp: true).drop(1)
      refute_includes log.report, "private-failure"
      fault.blocked = false
      fault.time += Diagnostics::STORAGE_RETRY_MS - 1
      assert_equal rows, log.last_problem
      assert_equal 1, fault.writes
      fault.time += 1
      assert_equal rows, log.last_problem
      refute log.storage_failed
      assert_equal 2, fault.writes
      assert_equal rows, Diagnostics.new(host).last_problem
    end
  end

  def test_log_recovery_deduplicates_an_archive_and_unreadable_current_file
    local_logs do |log, _, root|
      log.action(:video) do |step|
        folder = File.join(root, Dir.children(root).fetch(0))
        current = File.join(folder, "egk.log")
        File.rename(current, File.join(folder, "egk.old.log"))
        Dir.mkdir(current)
        step.result = :media_phone
      end
      assert log.storage_failed
      assert_equal %w[1 2], log.last_problem.map { |row| row[/ seq=(\d+)/, 1] }
      assert log.incomplete_read
    end
  end

  def test_log_recovery_flushes_only_the_original_profile_on_close
    local_logs do |log, host, _|
      fault = block_log_writes(log)
      log.record(:voice, :media_phone)
      previous_name = Session.method(:name)
      begin
        Session.define_singleton_method(:name) { "second-profile" }
        other = Diagnostics.new(host)
        other.record(:ms_sync, :offline)
        fault.blocked = false
        log.close
        log.close
        assert_equal 2, fault.writes
        assert_includes other.report, "result=offline"
        refute_includes other.report, "media_phone"
        refute_includes other.report(previous: true), "media_phone"
      ensure
        Session.define_singleton_method(:name, previous_name)
      end
      restored = Diagnostics.new(host).report
      assert_includes restored, "media_phone"
      refute_includes restored, "offline"
    end
  end

  def test_log_recovery_drops_pending_rows_and_stale_callbacks_on_clear
    local_logs do |log, host, _|
      fault = block_log_writes(log)
      epoch = log.epoch
      log.track(:voice) do
        assert log.storage_failed
        assert log.clear
        assert_equal epoch + 1, log.epoch
        log.detail(:media_download, :media_missing)
      end
      fault.blocked = false
      log.record(:session, :ready)
      assert_equal 2, fault.writes
      refute log.storage_failed
      restored = Diagnostics.new(host).report
      assert_includes restored, "stage=session"
      refute_match(/stage=voice|media_missing/, restored)
    end
  end

  def test_log_recovery_failed_clear_cannot_reveal_or_replay_old_rows
    local_logs do |log, host, _|
      log.record(:voice, :media_phone)
      store = log.instance_variable_get(:@store)
      blocked = true
      store.define_singleton_method(:clear) do
        raise IOError if blocked
        super()
      end
      refute log.clear
      assert log.storage_failed
      log.record(:ms_sync, :offline)
      assert_includes log.report, "offline"
      refute_includes log.report, "media_phone"
      refute_includes log.last_problem.join, "media_phone"
      blocked = false
      assert log.clear
      log.record(:session, :ready)
      refute_match(/media_phone|offline/, Diagnostics.new(host).report)
    end
  end

  def test_log_recovery_keeps_valid_rows_and_marks_torn_or_corrupt_input
    local_logs do |log, _, root|
      log.record(:voice, :media_phone)
      log.record(:ms_sync, :offline)
      path = File.join(root, Dir.children(root).fetch(0), "egk.log")
      first, last = File.binread(path).lines
      broken = "private-junk\n\xff\n".b + first.split("module=").first + "private-header\n"
      broken += first.chomp + "\x00private-null\n" + first.chomp + "\rprivate-newline\n"
      File.binwrite(path, first + broken + last + first.chomp + " private-tail")
      assert_equal [last.chomp, first.chomp], log.report.lines(chomp: true).drop(1)
      assert log.incomplete_read
      refute log.storage_failed
      log.record(:session, :ready)
      assert_includes log.report, "result=ready"
      refute_includes log.report, "private"
      refute_includes log.report(previous: true), "private"
      assert log.incomplete_read
    end
  end

  def test_log_recovery_limits_pending_rows_and_reports_loss_until_clear
    local_logs do |log, host, _|
      fault = block_log_writes(log)
      (Diagnostics::TRACE_LIMIT + 2).times { log.record(:session, :ready) }
      assert_equal Diagnostics::TRACE_LIMIT, log.report.scan(/stage=session /).size
      assert log.incomplete_read
      assert_equal 1, fault.writes
      fault.blocked = false
      fault.time += Diagnostics::STORAGE_RETRY_MS
      log.report
      assert log.incomplete_read
      assert_equal Diagnostics::TRACE_LIMIT, Diagnostics.new(host).report.scan(/stage=session /).size
      assert log.clear
      log.report
      refute log.incomplete_read
    end
  end

  def test_log_recovery_filters_memory_before_retention
    log = Diagnostics.new
    log.level = "ERROR"
    log.record(:session, :ready)
    log.record(:voice, :media_phone)
    log.level = "INFO"
    log.record(:chats, :ok)
    (Diagnostics::LIMIT + 1).times { log.record(:poll, :ok) }
    log.level = "DEBUG"
    assert_equal %i[voice chats], log.entries.map(&:stage)
    refute_match(/stage=session|stage=poll/, log.report)
    assert_includes log.report, "stage=chats"
  end

  def test_audio_reports_do_not_wait_for_busy_log_storage
    local_logs do |log, host, _|
      store = log.instance_variable_get(:@store)
      started, resume = Queue.new, Queue.new
      writes = []
      blocked = nil
      released = nil
      store.define_singleton_method(:append) do |line|
        writes << line
        if blocked == :append
          started << true
          released = resume.pop(timeout: 3)
        end
        super(line)
      end
      store.define_singleton_method(:lines) do |previous, &block|
        if blocked == :read
          started << true
          released = resume.pop(timeout: 3)
        end
        super(previous, &block)
      end
      log.mark_fragment
      %i[append read].each do |operation|
        blocked = operation
        released = nil
        worker = Thread.new { operation == :append ? log.record(:session, :ready) : log.report }
        begin
          assert started.pop(timeout: 3)
          before = writes.size
          %i[audio_exchange audio_buffer].each do |point|
            stats = CallAudio::Counters.new(log, point, "telegram", 0)
            stats.disruption(point == :audio_buffer ? :input_waits : :busy_frames)
            stats.report(30.0)
          end
          log.flush(wait: false)
          assert_equal before, writes.size
        ensure
          resume << true
          worker.value
        end
        assert released, "Audio was blocked until the simulated storage timeout"
        blocked = nil
        log.flush
        assert_equal before + 1, writes.size
        assert_equal 2, writes.last.lines.size
      end
      rows = log.fragment.rows
      assert_equal %w[1 2 3 4 5], rows.map { |row| row[/ seq=(\d+)/, 1] }
      assert_equal 0, log.fragment.missing
      assert_equal rows, Diagnostics.new(host).report.lines(chomp: true).drop(1).reverse
    end
  end

  def test_audio_deferred_writes_respect_markers_clear_and_close
    local_logs do |log, host, _|
      fault = block_log_writes(log)
      fault.blocked = false
      log.defer_writes do
        log.record(:ms_setup, :media_connected)
        log.mark_fragment
        log.defer_writes { log.detail(:audio_exchange, total: 15) }
        log.record(:calls, :filter_unavailable)
      end
      assert_equal 0, fault.writes
      assert_equal %w[2 3], log.fragment.rows.map { |row| row[/ seq=(\d+)/, 1] }
      assert_equal 1, fault.writes
      log.defer_writes { log.detail(:audio_buffer, input_waits: 18) }
      assert log.clear
      log.flush
      assert_equal 1, fault.writes
      log.defer_writes { log.detail(:audio_exchange, total: 26) }
      log.close
      assert_equal 2, fault.writes
      rows = Diagnostics.new(host).report.lines(chomp: true).drop(1)
      assert_equal 1, rows.size
      assert_includes rows.first, "total=26"
    end
  end

  def test_log_recovery_keeps_each_poll_in_fragments_and_issue_counts
    log = Diagnostics.new
    log.mark_fragment
    3.times { log.record(:ms_sync, :offline) }
    assert_equal 1, log.report.scan(/stage=ms_sync /).size
    assert_includes log.report(overview: true), "occurrences=3"
    assert_equal 3, log.fragment.rows.size
    assert_equal 0, log.fragment.missing
  end

  def test_log_recovery_after_short_writes_across_three_rotations
    local_logs do |log, host, root|
      now = log.send(:monotonic_ms)
      log.define_singleton_method(:monotonic_ms) { now }
      store = log.instance_variable_get(:@store)
      short_write = false
      store.define_singleton_method(:open_checked) do |path, flags, &block|
        super(path, flags) do |io|
          if short_write && (flags & File::WRONLY).positive?
            short_write = false
            io.define_singleton_method(:write) { |bytes| super(bytes.split(" thread=", 2).first) }
          end
          block.call(io)
        end
      end

      3.times do |round|
        log.record(:session, :ready)
        folder = File.join(root, Dir.children(root).fetch(0))
        current = File.join(folder, "egk.log")
        # Leave room for both writes. Only detection of the short write
        # forces a rotation, not the file size or a read before the retry.
        padding = TechnicalLog::MAX_BYTES - File.size(current) - 4096
        store.append(log.entries.last.line.ljust(padding - 1, " "))
        short_write = true
        log.record(:voice, :media_phone)
        assert log.storage_failed
        now += Diagnostics::STORAGE_RETRY_MS
        log.record(:download, :ok)
        refute log.storage_failed
        assert_operator File.size(File.join(folder, "egk.old.log")), :>, TechnicalLog::MAX_BYTES - 4096
        assert_operator File.size(current), :<, 4096
        fresh = Diagnostics.new(host)
        rows = fresh.report.lines(chomp: true).drop(1).reverse
        assert_equal %w[voice download], rows.map { |row| row[/ stage=(\w+)/, 1] }
        assert_equal [round * 3 + 2, round * 3 + 3], rows.map { |row| row[/ seq=(\d+)/, 1].to_i }
        refute fresh.incomplete_read
        archive = fresh.report(previous: true)
        assert archive.include?("stage=session")
        assert fresh.incomplete_read
        assert_equal %w[egk.log egk.old.log], Dir.children(folder).sort
      end
    end
  end
end
