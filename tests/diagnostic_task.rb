# frozen_string_literal: true

class DiagnosticTaskTest < Minitest::Test
  include Communicator

  class Token < EltenAPI::Tasks::CancellationToken
    attr_reader :closed

    def on_cancel(&callback)
      @callback = callback
      self
    end

    def cancel_with(reason) = @callback.call(reason)

    def close
      @callback = nil
      @closed = true
    end
  end

  def setup
    @log = Diagnostics.new
    @token = Token.new
  end

  class WaitProbe < Communicator::PlaybackWait
    attr_accessor :now, :escape, :waiting_opened
    attr_reader :events

    def initialize(token)
      @now = 0.0
      @events = []
      super
    end

    def modal_interaction_open = events << :open
    def modal_interaction_close = events << :close
    def waiting = events << :start
    def waiting_end = events << :stop
    def play_sound(name) = events << name
    def key_pressed?(key) = escape && key == :key_escape
    def speak(*) = raise("A playback task must never queue speech")
  end

  def test_playback_wait_is_silent_at_the_previous_threshold
    feedback = WaitProbe.new(@token)
    [0.036, 0.5, 0.522, 0.999].each do |time|
      feedback.now = time
      feedback.update
    end
    feedback.close
    assert_empty feedback.events
  end

  def test_playback_wait_stops_its_own_cue_once_and_respects_escape
    feedback = WaitProbe.new(@token)
    feedback.now = 1.0
    2.times { feedback.update }
    assert_equal [:open, :start], feedback.events
    feedback.escape = true
    2.times { feedback.update }
    assert_raises(EltenAPI::Tasks::Cancelled) { @token.raise_if_cancelled! }
    2.times { feedback.close }
    assert_equal [:open, :start, "cancel", :stop, :close], feedback.events
  end

  def test_playback_wait_cannot_stop_a_preexisting_wait_or_consume_background_escape
    feedback = WaitProbe.new(@token)
    feedback.now = 3.0
    feedback.waiting_opened = true
    EltenWindow.active = false
    feedback.escape = true
    feedback.update
    assert_empty feedback.events
    @token.raise_if_cancelled!
    EltenWindow.active = true
    feedback.escape = false
    feedback.update
    feedback.close
    assert_equal [:open, :close], feedback.events
  ensure
    EltenWindow.active = true
  end

  def execute(&work)
    @log.action(:task, network: :telegram) do
      DiagnosticTask.run(:request, title: "hidden-title", timeout: 0.1, cancellation_token: @token, &work)
    end
  end

  def test_success_and_durations_never_contain_payload
    value = Object.new
    def value.to_s = raise("must never inspect")
    assert_same value, execute { |_, token| assert_same @token, token; value }
    assert @token.closed
    assert_match(/point=task_queue timeout_ms=100 job=request/, @log.report)
    assert_match(/point=task_worker wait_ms=\d+ job=request/, @log.report)
    assert_match(/point=task_result worker_result=completed elapsed_ms=\d+ work_ms=\d+ handoff_ms=\d+ cancelled=false/, @log.report)
    refute_includes @log.report, "hidden-title"
    assert_nil Diagnostics.current
  end

  def test_timeout_records_worker_frames_and_propagates_original_error
    timeout = EltenAPI::Tasks::TimedOut.new("hidden-timeout")
    assert_same timeout, assert_raises(EltenAPI::Tasks::TimedOut) {
      execute do |_, token|
        token.cancel_with(timeout)
        raise timeout
      end
    }
    rows = @log.last_problem
    assert @token.closed
    assert_equal 1, rows.map { |row| row[/ trace=(\S+)/, 1] }.uniq.size
    assert_match(/result=timeout point=task_result worker_result=interrupted .*cancelled=true cancel_ms=\d+ .*worker_stack=/, rows.join)
    refute_match(/hidden-timeout|hidden-title/, rows.join)
  end

  def test_completion_and_error_are_distinct_from_final_host_cancellation
    tasks = EltenAPI::Tasks
    original = tasks.method(:run)
    tasks.define_singleton_method(:run) do |cancellation_token:, **, &work|
      interruption = EltenAPI::Tasks::Cancelled.new("hidden-cancellation")
      begin
        Thread.new do
          work.call(nil, cancellation_token)
        rescue IOError
          # The host collects the worker's exception in a separate Outcome.
          nil
        end.value
      ensure
        cancellation_token.cancel_with(interruption)
        raise interruption
      end
    end
    assert_raises(EltenAPI::Tasks::Cancelled) { execute { :finished } }
    assert_match(/result=interrupted point=task_result worker_result=completed/, @log.report)
    assert_includes @log.report, "thread=worker-"
    assert @token.closed
    @log.clear
    assert_raises(EltenAPI::Tasks::Cancelled) { execute { raise IOError, "private-data" } }
    assert_match(/result=error point=task_worker phase=finish .*exception=IOError/, @log.report)
    assert_match(/result=interrupted point=task_result worker_result=error/, @log.report)
    refute_match(/private-data|hidden-cancellation|worker_stack=/, @log.report)
  ensure
    tasks.define_singleton_method(:run, original)
  end

  def test_escaped_worker_result_does_not_restore_erased_or_foreign_trace
    assert_equal :unchanged, execute { @log.clear; :unchanged }
    refute_includes @log.report, " op="
    assert @token.closed
    assert_equal :plain, DiagnosticTask.run(:request, cancellation_token: Token.new, title: "") { :plain }
    refute_includes @log.report, " op="
  end

  def test_delayed_dispatch_cannot_restart_a_cleared_context
    old = @log.action(:task) { Diagnostics.current }
    @log.clear
    value = Thread.new do
      DiagnosticTask.run(:request, context: old, cancellation_token: @token, title: "") do
        @log.detail(:send_result, :service)
        @log.record(:document, :storage)
        :processed
      end
    end.value
    assert_equal :processed, value
    refute_includes @log.report, " op="
  end

  def test_send_that_times_out_still_reports_uncertainty
    hub = Hub.new(Host.new)
    fault = assert_raises(Failure) do
      hub.__send__(:perform, "private-title", true) { raise EltenAPI::Tasks::TimedOut }
    end
    assert_equal :uncertain, fault.reason
    rows = hub.diagnostics.last_problem
    assert_match(/result=timeout point=task_result/, rows.join)
    assert_match(/result=uncertain action=task/, rows.last)
    refute_includes rows.join, "private-title"
  end

  def test_download_errors_are_reported_before_the_form_handles_them
    [[LoadError, :unavailable], [IOError, :unavailable], [SourceMaterials::IntegrityError, :unsafe],
      [Net::ReadTimeout, :timeout]].each do |klass, result|
      @log.clear
      error = klass.new("private-url")
      assert_same error, assert_raises(klass) {
        @log.action(:telegram_voice) do
          DiagnosticTask.run(:telegram_library, title: "", cancellation_token: @token) { raise error }
        end
      }
      report = @log.report
      assert_match(/ERROR .*result=#{result} point=task_result worker_result=error/, report)
      refute_includes report, "private-url"
    end
  end
end
