# frozen_string_literal: true

class DiagnosticWorkerTest < Minitest::Test
  include Communicator

  Outcome = Struct.new(:error, :value)
  class Handle
    attr_reader :closed, :taken
    attr_accessor :state, :outcome

    def initialize
      @state = :running
    end

    def done? = state != :running
    def cancel = @state = :cancelled
    def close = @closed = true
    def take
      @taken = true
      outcome
    end
  end

  def setup
    @log = Diagnostics.new
    @handle = Handle.new
    @context = @log.action(:message_read, network: :messenger, trigger: :enter) { Diagnostics.current }
    @log.mark_fragment
  end

  def with_handle(job = :message_read, &work)
    tasks = EltenAPI::Tasks
    previous = tasks.method(:start)
    state = self
    handle = @handle
    tasks.define_singleton_method(:start) do |timeout:, &block|
      raise unless timeout == 55
      state.instance_variable_set(:@launch, block)
      handle
    end
    DiagnosticWorker.start(job, context: @context, timeout: 55, &work)
  ensure
    tasks.define_singleton_method(:start, previous)
  end

  def test_take_passes_through_the_actual_outcome_without_inspecting_it
    value = Object.new
    def value.inspect = raise("private-object")
    task = with_handle { value }
    refute task.done?
    @handle.outcome = Outcome.new(nil, @launch.call(nil))
    @handle.state = :succeeded
    assert task.done?
    assert_same @handle.outcome, task.take
    assert task.close
    assert_empty @log.fragment.rows
    @log.level = "DEBUG"
    task = with_handle { value }
    @launch.call(nil)
    assert_same @handle.outcome, task.take
    task.close
    assert_equal 1, @log.fragment.rows.size
    assert_match(/phase=take worker_result=completed .*work_ms=\d+ handoff_ms=\d+ discarded=false/, @log.fragment.rows.first)
  end

  def test_nested_operations_and_handoff_share_the_originating_trace_across_threads
    @log.level = "DEBUG"
    task = with_handle do
      @log.track(:receipt, network: :messenger) { :done }
    end
    result = Thread.new do
      value = @launch.call(nil)
      [value, Diagnostics.current]
    end.value
    assert_equal [:done, nil], result
    @handle.outcome = Outcome.new(nil, result.first)
    task.take
    task.close
    rows = @log.fragment.rows
    assert_equal 2, rows.grep(/stage=receipt/).size
    assert_equal 1, rows.grep(/point=task_handoff/).size
    assert rows.all? { |row| row.include?(" trace=#{@context.trace} ") }
  end

  def test_clearing_diagnostics_before_worker_entry_suppresses_nested_operations
    @log.level = "DEBUG"
    task = with_handle { @log.track(:receipt, network: :messenger) { :done } }
    @log.clear
    outcome = Thread.new { @launch.call(nil) }.value
    assert_equal :done, outcome
    @handle.outcome = Outcome.new(nil, outcome)
    task.take
    task.close
    refute_match(/stage=receipt|point=task_handoff/, @log.report)
  end

  def test_timeout_and_late_error_are_reported_separately
    entered, finish = Queue.new, Queue.new
    failure = IOError.new("private-connection")
    task = with_handle do
      entered << true
      finish.pop(timeout: 5)
      raise failure
    end
    worker = Thread.new do
      @launch.call(nil)
    rescue IOError => error
      error
    end
    begin
      assert entered.pop(timeout: 3)
      @handle.outcome = Outcome.new(EltenAPI::Tasks::TimedOut.new("private-timeout"))
      assert_same @handle.outcome, task.take
      assert task.close
    ensure
      finish << true
      observed = worker.value
    end
    assert_same failure, observed
    rows = @log.fragment.rows
    assert_equal 2, rows.size
    assert_match(/result=timeout point=task_handoff job=message_read phase=take worker_result=running .*worker_stack=/, rows.first)
    assert_match(/result=error point=task_handoff job=message_read phase=finish worker_result=error .*discarded=true .*exception=IOError/, rows.last)
    assert rows.all? { |row| row.include?(" trace=#{@context.trace} ") && row.include?("gesture=enter") }
    refute_includes rows.join, "private-"
  end

  def test_worker_failure_is_not_hidden_by_observing_the_timeout_later
    task = with_handle { raise Errno::ENOENT, "private-file-name" }
    assert_raises(Errno::ENOENT) { @launch.call(nil) }
    @handle.outcome = Outcome.new(EltenAPI::Tasks::TimedOut.new("private-timeout"))
    assert_same @handle.outcome, task.take
    assert task.close
    rows = @log.fragment.rows
    assert_equal 2, rows.size
    assert_match(/result=error .*phase=execute worker_result=error .*discarded=true .*exception=Errno::ENOENT errno=\d+/, rows.first)
    assert_match(/result=timeout .*phase=take worker_result=error/, rows.last)
    assert_nil task.instance_variable_get(:@failure)
    refute_match(/private-|[A-Za-z]:[\\\/]/, rows.join)
  end

  def test_worker_fault_survives_close_without_take_but_is_not_duplicated_on_normal_take
    [:close, :take].each do |method|
      @log.mark_fragment
      @handle = Handle.new
      task = with_handle(:typing) { raise IOError, "private-error" }
      failure = assert_raises(IOError) { @launch.call(nil) }
      @handle.state = :failed
      @handle.outcome = Outcome.new(failure)
      assert_same @handle.outcome, task.take if method == :take
      task.close
      rows = @log.fragment.rows
      assert_equal (method == :take ? 1 : 2), rows.size
      assert_equal 1, rows.join.scan("exception=IOError").size
      assert_includes rows.last, "phase=#{method} worker_result=error"
      refute_includes rows.join, "private-error"
    end
  end

  def test_a_deferred_failure_stores_only_filtered_metadata_and_honours_a_clear
    error = Failure.new("private-reason")
    task = with_handle(:poll) { raise error }
    assert_same error, assert_raises(Failure) { @launch.call(nil) }
    saved = task.instance_variable_get(:@failure)
    assert_equal :error, saved.first
    assert saved.frozen?
    refute_includes Marshal.dump(saved), "private-reason"
    @handle.state = :failed
    @log.clear
    @log.mark_fragment
    assert task.close
    assert_empty @log.fragment.rows
  end

  def test_cancel_before_start_and_discarded_result_do_not_look_like_a_success
    task = with_handle(:voice_fetch) { "private-value" }
    assert_equal :cancelled, task.cancel
    assert task.close
    assert @handle.closed
    refute @handle.taken
    assert_includes @log.fragment.rows.first, "phase=cancel worker_result=not_started"
    @launch.call(nil)
    assert_includes @log.fragment.rows.last, "phase=finish worker_result=completed"
    refute_includes @log.fragment.rows.join, "private-"
  end

  def test_unobserved_typing_expiry_does_not_consume_a_result
    task = with_handle(:typing) { nil }
    @handle.state = :timed_out
    task.close
    assert @handle.closed
    refute @handle.taken
    assert_match(/result=timeout point=task_handoff job=typing phase=close worker_result=not_started/, @log.fragment.rows.first)
  end

  def test_a_clear_between_expiry_and_late_completion_invalidates_the_context
    task = with_handle(:poll) { true }
    @handle.state = :timed_out
    task.close
    @log.clear
    @log.mark_fragment
    assert @launch.call(nil)
    assert_empty @log.fragment.rows
  end

  def test_a_diagnostic_failure_cannot_prevent_close_or_change_an_outcome
    task = with_handle(:call_history) { :done }
    @handle.define_singleton_method(:state) { raise IOError }
    assert task.close
    assert @handle.closed
    @log.define_singleton_method(:detail) { |*, **| raise IOError }
    assert_equal :done, @launch.call(nil)
    second = with_handle(:call_poll) { nil }
    @handle.outcome = Outcome.new(Communicator::Failure.new(:unavailable))
    assert_same @handle.outcome, second.take
    assert second.close
  end
end
