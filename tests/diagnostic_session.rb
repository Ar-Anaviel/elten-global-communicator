# frozen_string_literal: true

class ClipboardError < StandardError; end unless defined?(ClipboardError)

class DiagnosticReportTest
  class ReportClipboard
    attr_reader :writes, :reads

    def initialize(mode)
      @mode = mode
      @writes = @reads = 0
    end

    def available? = @mode != :absent

    def text=(value)
      @writes += 1
      raise ClipboardError, "private-clipboard" if @mode == :busy
      @value = value
    end

    def text
      @reads += 1
      raise IOError, "private-clipboard" if @mode == :failure
      return "other-private-text" if @mode == :changed
      return "" if @mode == :empty
      @value
    end
  end

  def test_report_copy_confirms_only_matching_data_and_never_retries
    [:absent, :busy, :changed, :empty, :failure, :ok].each do |mode|
      clip = ReportClipboard.new(mode)
      @screen.define_singleton_method(:report_clipboard) { clip }
      @screen.instance_variable_set(:@log, @log)
      @log.mark_fragment
      message = @screen.send(:copy_to_clipboard, "private-report\r\nZażółć")
      assert_equal(mode == :absent ? 0 : 1, clip.writes)
      assert_equal([:absent, :busy].include?(mode) ? 0 : 1, clip.reads)
      rows = @log.fragment.rows
      if mode == :ok
        assert_equal "Skopiowano wpisy.", message
        assert_empty rows
      else
        refute_includes message, "Skopiowano"
        assert_equal 1, rows.size
        assert_includes rows.first, "point=log_export destination=clipboard"
        if [:changed, :empty].include?(mode)
          assert_includes rows.first, "reason=clipboard_mismatch"
          assert_includes rows.first, "result=unconfirmed"
        else
          assert_includes rows.first, "result=unavailable"
          assert_includes rows.first, "phase=" + { absent: "before", busy: "execute", failure: "check" }.fetch(mode)
        end
      end
    end
    refute_includes @log.report, "private-"
  end

  def test_trial_file_excludes_older_events_keeps_other_services_and_does_not_replace_a_file
    @log.record(:wa_wait, :ready)
    @log.mark_fragment
    @log.record(:download, :media_phone, network: :whatsapp)
    @log.record(:ms_sync, :offline)
    Dir.mktmpdir do |dir|
      original = File.join(dir, DiagnosticReport::TRIAL_NAME)
      File.binwrite(original, "untouched")
      @screen.choose = proc { dir }
      Form.steps = [proc do |form|
        form.fields[7].press
        refute_includes form.fields.first.text, "stage=ms_sync"
        form.fields[14].press
        assert_equal "untouched", File.binread(original)
        content = File.binread(File.join(dir, "EGK-proba (1).txt")).force_encoding(Encoding::UTF_8)
        assert content.valid_encoding?
        assert content.start_with?("Próba od znacznika.")
        assert_equal @log.fragment.rows, content.lines(chomp: true).grep(/ op=/)
        assert_equal %w[whatsapp messenger], content.scan(/ module=(\w+)/).flatten
        refute_includes content, "stage=wa_wait"
        assert_empty @screen.copies
        form.cancel_button.press
      end, proc { |form| form.fields.first.index = 1; form.enter }]
      @screen.run
    end
  end

  def test_trial_cannot_be_saved_after_clear_or_change_of_profile_in_the_chooser
    Dir.mktmpdir do |dir|
      @log.mark_fragment
      @log.record(:download, :media_phone)
      Form.steps = [proc do |form|
        @screen.choose = proc { @log.clear; dir }
        form.fields[14].press
        refute_includes form.fields.first.text, "media_phone"
        @log.mark_fragment
        @log.record(:download, :media_phone)
        @screen.choose = proc { @hub.generation += 1; dir }
        form.fields[14].press
        assert_empty form.fields.first.text
      end]
      @screen.run
      assert_empty Dir.children(dir)
    end
  end

  def test_profile_change_while_loading_a_trace_prevents_copy
    hub = @hub
    @log.define_singleton_method(:trace_lines) do
      rows = super()
      hub.generation += 1
      rows
    end
    @log.record(:download, :media_phone)
    [3, 9].each do |index|
      Form.steps = [proc do |form|
        form.fields[4].press
        form.fields[index].press
        assert_empty @screen.copies
        assert_empty form.fields.first.text
        assert_match(/Sesja/, @screen.notices.last)
      end]
      @screen.run
    end
  end

  def test_clear_while_formatting_does_not_authorise_old_rows_from_a_refreshed_preview
    armed = false
    @log.define_singleton_method(:storage_notes) do
      notes = super()
      if armed
        armed = false
        clear
      end
      notes
    end
    @screen.choose = proc { flunk "stale report reached the file picker" }
    [3, 9, 11, 14].each do |index|
      @log.mark_fragment
      @log.record(:download, :media_phone)
      Form.steps = [proc do |form|
        form.fields[4].press
        armed = true
        form.fields[index].press
        refute armed
        assert_empty @screen.copies
        refute_includes form.fields.first.text, "media_phone"
        assert_match(/Wyczyszczono dziennik/, @screen.notices.last)
        form.cancel_button.press
      end]
      @screen.run
    end
  end

  def test_profile_change_during_clipboard_check_does_not_write
    clip = ReportClipboard.new(:ok)
    hub = @hub
    clip.define_singleton_method(:available?) { hub.generation += 1; true }
    @screen.define_singleton_method(:report_clipboard) { clip }
    @log.mark_fragment
    @log.record(:download, :media_phone)
    Form.steps = [proc do |form|
      form.fields[11].press
      assert_equal 0, clip.writes
      assert_equal 0, clip.reads
      assert_empty form.fields.first.text
      assert_match(/Sesja/, @screen.notices.last)
    end]
    @screen.run
  end

  def test_incomplete_lookup_and_empty_trial_explain_missing_evidence
    @log.record(:download, :media_phone)
    @log.define_singleton_method(:trace_lines) do
      @incomplete_read = true
      []
    end
    Form.steps = [proc do |form|
      form.fields[4].press
      form.fields[3].press
      assert_includes @screen.notices.last, "Nie znaleziono operacji w dostępnych wpisach."
      assert_includes @screen.notices.last, "Nie udało się sprawdzić obu dzienników"
      @log.mark_fragment
      @log.level = "ERROR"
      @log.record(:download, :ok)
      form.fields[11].press
      assert_includes @screen.notices.last, "nie zapisano żadnych wpisów"
      assert_includes @screen.notices.last, "wynosi 1. Końcowy poziom ERROR."
      assert_includes @screen.notices.last, "Nie udało się potwierdzić kompletności"
      @log.record(:download, :media_phone)
      form.fields[11].press
      assert_includes @screen.notices.last, "Żaden wpis z próby nie jest dostępny."
      assert_includes @screen.notices.last, "niedostępnych wpisów z próby wynosi 1."
      assert_empty @screen.copies
      form.cancel_button.press
    end]
    @screen.run
  end

  def test_partial_trial_warns_in_the_clipboard_and_file_success_notices
    @log.mark_fragment
    @log.record(:download, :media_phone)
    @log.record(:voice, :audio)
    @log.define_singleton_method(:trace_lines) { super().drop(1) }
    Dir.mktmpdir do |dir|
      @screen.choose = proc { dir }
      Form.steps = [proc do |form|
        warning = "Liczba niedostępnych wpisów z próby wynosi 1."
        form.fields[11].press
        assert_equal "Skopiowano wpisy. #{warning}", @screen.notices.last
        assert_includes @screen.copies.first, warning
        form.fields[14].press
        assert_equal "Zapisano plik EGK-proba.txt. #{warning}", @screen.notices.last
        file = File.binread(File.join(dir, DiagnosticReport::TRIAL_NAME)).force_encoding(Encoding::UTF_8)
        assert_includes file, warning
        form.cancel_button.press
      end]
      @screen.run
    end
  end

  def test_incomplete_view_warning_follows_the_snapshot_until_refresh
    @log.instance_variable_set(:@dropped_lines, true)
    @log.record(:session, :ready)
    Form.steps = [proc do |form|
      form.fields[4].press
      assert_includes @screen.notices.last, "W dostępnych wpisach nie ma błędów. Widok może być niepełny."
      @log.instance_variable_set(:@dropped_lines, false)
      @log.last_problem
      form.fields[2].press
      assert_equal "Skopiowano wpisy. Widok może być niepełny.", @screen.notices.last
      form.fields[5].press
      form.fields[2].press
      assert_equal "Skopiowano wpisy.", @screen.notices.last
      form.cancel_button.press
    end]
    @screen.run
  end

  def test_delayed_error_keeps_only_the_safe_command_when_start_was_filtered
    @log.level = "WARNING"
    saved = @log.action(:video, surface: :messages, trigger: :enter) do
      @log.action(:task, trigger: :dispatch) { Diagnostics.current }
    end
    Thread.new { @log.detail(:playback_check, :video_start_failed, context: saved) }.value
    error = @log.report.lines.grep(/ op=/).fetch(0)
    assert_match(/started_by=video from_view=messages gesture=enter entry_at=diagnostic_session.rb:\d+:/, error)
    refute_includes @log.report, "result=start"
    @log.action(:video, surface: "private-view", trigger: :private_key) do
      @log.detail(:playback_check, :stalled)
    end
    refute_match(/private|from_view|gesture=/, @log.report.lines.grep(/point=playback_check/).first)
  end

  def test_profile_change_clears_the_preview_before_dispatching_edit_box_commands
    @log.record(:download, :media_phone)
    Form.steps = [proc do |form|
      preview = form.fields.first
      assert_includes preview.text, "media_phone"
      @hub.generation += 1
      form.update
      assert_empty preview.text
      form.fields[2].press
      assert_empty @screen.copies
      assert_equal 1, @screen.notices.length
      assert_match(/Sesja/, @screen.notices.first)
    end]
    @screen.run
  end

  def test_reconnecting_the_transport_keeps_the_view_but_replacing_the_log_closes_it
    @hub.define_singleton_method(:session_revision) { 1 }
    @log.record(:download, :media_phone)
    Form.steps = [proc do |form|
      @hub.generation += 1
      form.fields[2].press
      assert_includes @screen.copies.fetch(0), "media_phone"
      @hub.instance_variable_set(:@diagnostics, Diagnostics.new)
      form.update
      assert_empty form.fields.first.text
      assert_equal 2, @screen.notices.length
      assert_equal "Skopiowano wpisy.", @screen.notices.first
      assert_includes @screen.notices.last, "Sesja uległa zmianie."
    end]
    @screen.run
  end

  def test_copy_calls_out_uncertain_delivery_without_concluding_that_the_send_failed
    @log.action(:message_send, network: :messenger, trigger: :button) do |step|
      @log.detail(:task_result, :timeout, worker_result: :completed)
      step.result = :uncertain
    end
    Form.steps = [proc do |form|
      form.fields[9].press
      copied = @screen.copies.last
      assert_includes copied, "Etap task_result. Wynik timeout."
      assert_includes copied, "Przed ponowieniem sprawdź stan w komunikatorze."
      assert_includes copied, "Zadanie w tle zdążyło zakończyć pracę"
      assert_equal @log.last_problem, copied.lines(chomp: true).grep(/ op=/)
      form.cancel_button.press
    end]
    @screen.run
  end

  def test_input_time_is_local_to_a_gesture_and_its_workers
    clock = @log.send(:monotonic_ms)
    @log.define_singleton_method(:monotonic_ms) { clock }
    @log.action(:video, trigger: :space) do
      parent = Diagnostics.current
      clock += 35
      Thread.new { @log.with_context(parent) { @log.track(:download) { clock += 105 } } }.value
      @log.action(:refresh, trigger: :timer) { nil }
      @log.detail(:poll_result, :timeout, context: @log.poll_context)
      @log.action(:voice, trigger: :button) { nil }
    end
    report = @log.report
    assert_match(/stage=download result=start .*input_ms=35 /, report)
    assert_match(/stage=download result=ok .*input_ms=140 /, report)
    assert_match(/action=voice .*input_ms=0 /, report)
    refute_match(/(?:action=refresh|point=poll_result) .*input_ms=/, report)
  end

  def test_refresh_keeps_the_caret_on_the_same_event_after_newer_entries_arrive
    @log.record(:download, :media_phone)
    Form.steps = [proc do |form|
      preview = form.fields.first
      preview.index = preview.text.index("media_phone")
      @log.record(:session, :ready)
      form.fields[5].press
      assert_equal preview.text.index("media_phone"), preview.index
      assert_equal preview.check, preview.index
      form.fields[3].press
      assert_includes @screen.copies.last, "media_phone"
      refute_includes @screen.copies.last, "stage=session"
      @log.clear
      form.fields[5].press
      assert_equal 0, preview.index
      form.cancel_button.press
    end]
    @screen.run
  end

  def test_mark_survives_reopening_and_captures_other_workers_but_not_earlier_entries
    @log.record(:session, :ready)
    Form.steps = [proc do |form|
      form.fields[11].press
      assert_includes @screen.notices.last, "Najpierw"
      form.fields[10].press
      form.fields[11].press
      assert_includes @screen.notices.last, "nie zapisano"
      assert_empty @screen.copies
      form.cancel_button.press
    end]
    @screen.run
    @log.action(:video, network: :whatsapp) do
      parent = Diagnostics.current
      assert @log.active_context?(parent)
      refute Diagnostics.new.active_context?(parent)
      Thread.new do
        Thread.current.name = "private-user"
        @log.with_context(parent) do
          2.times { @log.detail(:media_download, :media_phone) }
        end
      end.value
      Thread.new { @log.record(:ms_sync, :offline) }.value
    end
    Form.steps = [proc do |form|
      form.fields[7].press
      refute_includes form.fields.first.text, "module=messenger"
      form.fields[11].press
      form.cancel_button.press
    end, proc { |form| form.fields.first.index = 1; form.enter }]
    @screen.run
    text = @screen.copies.fetch(0)
    assert_equal %w[main worker-1 worker-1 worker-2 main], text.scan(/ thread=(\S+)/).flatten
    assert_equal (2..6).to_a, text.scan(/ seq=(\d+)/).flatten.map(&:to_i)
    assert_includes text, "module=messenger"
    refute_match(/private-user|stage=session/, text)
    assert_equal 0, @log.fragment.missing
    @log.mark_fragment
    assert_empty @log.fragment.rows
    @log.clear
    assert_nil @log.fragment
    @log.close
    refute @log.mark_fragment
  end

  def test_fragment_tracks_an_archive_rotation_and_reports_lost_rows
    local_logs do |log, host, root|
      log.record(:session, :ready)
      log.mark_fragment
      log.detail(:playback_request)
      path = File.join(root, Dir.children(root).fetch(0), "egk.log")
      File.open(path, "ab") { |file| file.truncate(TechnicalLog::MAX_BYTES) }
      log.detail(:playback_end, :stalled)
      assert_equal %w[playback_request playback_end], log.fragment.rows.map { |s| s[/point=(\w+)/, 1] }
      assert_equal 0, log.fragment.missing
      File.open(path, "ab") { |file| file.truncate(TechnicalLog::MAX_BYTES) }
      log.detail(:playback_end, :resumed)
      assert_equal 1, log.fragment.missing
      assert_equal %w[stalled resumed], log.fragment.rows.map { |s| s[/result=(\w+)/, 1] }
      assert_nil Diagnostics.new(host).fragment
    end
  end

  def test_mark_does_not_count_suppressed_background_activity_as_missing
    @log.level = "ERROR"
    @log.mark_fragment
    @log.record(:poll, :ok)
    @log.record(:download, :ok)
    @log.record(:download, :media_phone)
    fragment = @log.fragment
    assert_equal "ERROR", fragment.threshold
    assert_equal 1, fragment.rows.length
    assert_equal 0, fragment.missing
    assert_includes fragment.rows.first, "media_phone"
  end

  def test_trial_reports_threshold_changes_even_when_their_entries_were_filtered
    clock = @log.send(:monotonic_ms)
    @log.define_singleton_method(:monotonic_ms) { clock }
    @log.level = "DEBUG"
    @log.mark_fragment
    @log.level = "ERROR"
    @log.level = "ERROR"
    @log.level = "private-input"
    @log.record(:download, :ok)
    @log.record(:download, :media_phone)
    @log.level = "DEBUG"
    clock += 1523
    trial = @log.fragment
    assert_equal 2, trial.changes
    assert_equal 1523, trial.elapsed_ms
    assert_equal 0, trial.missing
    assert_equal 1, trial.rows.size
    Form.steps = [proc do |form|
      form.fields[11].press
      text = @screen.copies.fetch(0)
      assert_includes text, "Od #{trial.start_time} do "
      assert_includes text, "wynosi 1523"
      assert_includes text, "wynosi 2. Końcowy poziom DEBUG."
      refute_match(/result=ok|private-input/, text)
      form.cancel_button.press
    end]
    @screen.run
    @log.mark_fragment
    assert_equal 0, @log.fragment.changes
  end

  def test_overview_combines_measured_times_but_keeps_timeouts_and_causes_separate
    [[10, 100, :empty_read], [11, 100, :empty_read], [12, 200, :empty_read], [13, 100, :partial_reply]].each do |ms, limit, issue|
      @log.detail(:task_handoff, :timeout, wait_ms: ms, work_ms: ms, handoff_ms: ms, cancel_ms: ms,
        ipc_write_ms: ms, ipc_read_ms: ms, ipc_first_ms: ms, ipc_launch_ms: ms, ipc_issue: issue, timeout_ms: limit)
    end
    overview = @log.report(overview: true)
    assert_equal 3, overview.scan(/ occurrences=/).length
    assert_match(/work_ms=11 .*ipc_issue=empty_read timeout_ms=100 .*occurrences=2 /, overview)
    assert_match(/timeout_ms=200 .*occurrences=1 /, overview)
    assert_match(/ipc_issue=partial_reply .*occurrences=1 /, overview)
    assert_equal 4, @log.report.scan(/work_ms=/).length
  end

  def test_issue_overview_does_not_change_storage_or_selection
    3.times { @log.detail(:media_download, :media_phone, network: :whatsapp) }
    @log.detail(:media_download, :media_phone, network: :messenger)
    @log.detail(:media_download, :unconfirmed, network: :whatsapp)
    @log.detail(:media_download, :ok)
    before = @log.report
    Form.steps = [proc do |form|
      preview = form.fields.first
      form.fields[13].press
      assert_equal 3, preview.text.scan(/ occurrences=/).length
      assert_match(/module=whatsapp .*seq=3 .*occurrences=3 first_at=\d{4}-/, preview.text)
      assert_match(/module=messenger .*occurrences=1/, preview.text)
      refute_includes preview.text, "result=ok"
      form.fields[12].press
      refute_includes preview.text, "result=unconfirmed"
      assert_equal 2, preview.text.scan(/ occurrences=/).size
      preview.index = preview.text.index("occurrences=3")
      form.fields[3].press
      assert_includes @screen.copies.last, "seq=3 "
      refute_match(/occurrences|seq=1 /, @screen.copies.last)
      form.fields[13].press
      assert_equal 4, preview.text.scan(/point=media_download/).size
      assert_equal "INFO", @log.level
      form.cancel_button.press
    end, proc { |form| form.fields.first.index = 3; form.enter }]
    @screen.run
    assert_equal before, @log.report
  end

  def test_guard_does_not_mask_errors_or_trace_successful_polls
    value = Object.new
    assert_same value, @log.guard(:widget_tick) { value }
    refute_includes @log.report, "point=callback_failure"
    failure = Errno::ENOENT.new("private-path")
    assert_same failure, assert_raises(Errno::ENOENT) { @log.guard(:notification) { raise failure } }
    assert_match(/point=callback_failure callback=notification .*exception=Errno::ENOENT errno=\d+/, @log.report)
    refute_includes @log.report, "private-path"
    @log.define_singleton_method(:detail) { |*, **| raise IOError }
    assert_same failure, assert_raises(Errno::ENOENT) { @log.guard(:program) { raise failure } }
  end

  def test_worker_stacks_use_bounded_frames_only
    @log.detail(:bridge_worker, :cleanup_slow, worker_stack: "private-stack")
    refute_includes @log.report, "worker_stack="
    @log.detail(:bridge_worker, :cleanup_slow, worker_stack: Thread.current)
    stack = @log.report[/ worker_stack=(.+?) thread=/, 1]
    assert_includes stack, "technical_log.rb:"
    assert_operator stack.split(" <- ").size, :<=, 12
    refute_match(%r{[/\\]|private-stack}, stack)
    finished = Thread.new {}.tap(&:join)
    assert_nil TechnicalLog.thread_frames(finished)
  end

  def test_unexpected_filesystem_failure_does_not_abort_action
    local_logs do |log, _, _|
      store = log.instance_variable_get(:@store)
      store.define_singleton_method(:append) { |_| raise Encoding::CompatibilityError, "private-path" }
      assert_equal :finished, log.action(:connect) { :finished }
      assert log.storage_failed
      assert_includes log.report, "result=ok action=connect"
      assert_match(/log_io=write .*exception=Encoding::CompatibilityError .*failures=1/, log.storage_notes.join)
      refute_includes log.storage_notes.join, "private-path"
      refute_includes log.report, "private-path"
    end
  end

  def test_read_and_write_faults_are_reported_separately_and_clear_resets_both
    local_logs do |log, host, _|
      fault = block_log_writes(log)
      store = log.instance_variable_get(:@store)
      store.define_singleton_method(:lines) { |_| raise Errno::EACCES, "private-filename" }
      log.mark_fragment
      (Diagnostics::LIMIT + 8).times { log.record(:session, :ready) }
      assert_equal 0, log.fragment.missing
      notes = log.storage_notes.join("\n")
      assert_includes notes, "log_io=write"
      assert_includes notes, "log_io=archive"
      assert_match(/log_io=read .*exception=Errno::EACCES errno=\d+/, notes)
      refute_match(/private-|recovered_rel_ms/, notes)
      fault.time += Diagnostics::STORAGE_RETRY_MS
      fault.blocked = false
      log.flush
      refute log.storage_failed
      assert_match(/failures=1 recovered_rel_ms=\d+/, log.storage_notes.join)
      assert_equal Diagnostics::LIMIT + 8, Diagnostics.new(host).report.lines.length - 1
      assert log.clear
      assert_empty log.storage_notes
    end
  end

  def test_local_rejection_and_server_rejection_have_different_severity
    @log.detail(:auth_input, :rejected, auth_field: :password, auth_issue: :control)
    @log.detail(:auth_submit, :rejected, auth_field: :password, phase: :response)
    assert_match(/WARNING .*point=auth_input/, @log.report)
    assert_match(/ERROR .*point=auth_submit/, @log.report)
    [EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Busy].each do |type|
      assert_raises(type) { @log.track(:ms_sync) { raise type, "private-task" } }
    end
    assert_match(/WARNING .*stage=ms_sync result=busy .*exception=EltenAPI::Tasks::Busy/, @log.report)
    assert_match(/ERROR .*stage=ms_sync result=timeout .*exception=EltenAPI::Tasks::TimedOut/, @log.report)
    assert_match(/INFO .*stage=ms_sync result=interrupted .*exception=EltenAPI::Tasks::Cancelled/, @log.report)
    refute_match(/CRITICAL|private-task/, @log.report)
  end
end

class InboxWidgetTest
  def test_a_slow_log_write_does_not_repeat_itself_through_its_own_warning
    log = @hub.diagnostics
    clock = log.send(:monotonic_ms)
    log.define_singleton_method(:monotonic_ms) { clock }
    batches = []
    writer = Object.new
    writer.define_singleton_method(:append) do |text|
      batches << text
      clock += 520
    end
    log.instance_variable_set(:@store, writer)
    2.times do |index|
      log.defer_writes { log.detail(:audio_exchange, :ok, phase: :check) }
      @registration.timer.call
      assert_equal index * 2 + 1, batches.size
      assert_includes batches.last, "point=audio_exchange"
      @registration.timer.call
      assert_equal (index + 1) * 2, batches.size
      assert_includes batches.last, "point=hub_tick elapsed_ms=520 threshold_ms=500 longest_step=log_flush work_ms=520"
      3.times { @registration.timer.call }
      assert_equal (index + 1) * 2, batches.size
    end
  end

  def test_tick_records_only_work_inside_the_update_and_locates_the_slowest_phase
    log = @hub.diagnostics
    clock = log.send(:monotonic_ms)
    log.define_singleton_method(:monotonic_ms) { clock }
    wait = 249
    @hub.define_singleton_method(:expire_notices) { clock += 250 }
    @hub.define_singleton_method(:tick_resumes) { clock += wait }
    @registration.timer.call
    clock += 30_000
    @registration.timer.call
    refute_includes log.report, "point=hub_tick"
    wait = 281
    @registration.timer.call
    events = log.report.lines.grep(/point=hub_tick/)
    assert_equal 1, events.size
    assert_includes events.first, "result=stalled point=hub_tick elapsed_ms=531 threshold_ms=500 longest_step=resume work_ms=281"
    assert_includes events.first, "at=inbox_widget.rb:"
    wait = 0
    @registration.timer.call
    assert_equal events, log.report.lines.grep(/point=hub_tick/)
  end

  def test_unexpected_error_during_tick_is_separate_from_time_spent_recovering
    log = @hub.diagnostics
    clock = log.send(:monotonic_ms)
    log.define_singleton_method(:monotonic_ms) { clock }
    @hub.define_singleton_method(:expire_notices) { clock += 34; raise IOError, "private-failure" }
    @hub.define_singleton_method(:disconnect) { |reason| clock += 524 if reason == :service }
    @hub.tick
    row = log.report.lines.find { |line| line.include?("point=hub_tick") }
    assert_includes row, "result=error point=hub_tick elapsed_ms=558 threshold_ms=500 tick_step=notices longest_step=recovery work_ms=524"
    assert_includes row, "exception=IOError"
    refute_includes log.report, "private-"
  end

  def test_tick_does_not_restore_details_after_clear_or_session_switch
    log = @hub.diagnostics
    clock = log.send(:monotonic_ms)
    log.define_singleton_method(:monotonic_ms) { clock }
    @hub.define_singleton_method(:expire_notices) { clock += 1_000; log.clear }
    @hub.tick
    refute_includes log.report, "point=hub_tick"
    Session.token = "next-private-token"
    @hub.tick
    refute_same log, @hub.diagnostics
    refute_includes @hub.diagnostics.report, "point=hub_tick"
  end

  def test_failed_widget_timer_is_traced_and_propagates_original_exception
    error = RuntimeError.new("private-widget")
    @hub.define_singleton_method(:tick) { raise error }
    assert_same error, assert_raises(RuntimeError) { @registration.timer.call }
    assert_match(/point=callback_failure callback=widget_tick .*exception=RuntimeError/, @hub.diagnostics.report)
    refute_includes @hub.diagnostics.report, "private-widget"
  end
end
