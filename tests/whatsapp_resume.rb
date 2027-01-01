class WhatsAppResumeTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sample"
    host = Host.new
    @hub = host.hub = Hub.new(host)
    @hub.configure(%w[whatsapp messenger], false, false, wa_auto: true, routes: { "messenger" => "beeper" })
    pipe = @pipe = WhatsAppTest::Pipe.new
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.define_singleton_method(:resume_interfaces) { [] }
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(pipe, diagnostics) }
  end

  def requests
    @pipe.requests.map { |data| data["op"] }
  end

  def test_restore_in_background_even_when_no_other_connections_exist
    @hub.tick
    assert @hub.resuming_whatsapp?
    refute @hub.ready?
    @hub.tick
    refute @hub.resuming_whatsapp?
    assert @hub.whatsapp?
    assert_equal %w[hello restore status snapshot], requests
    assert_equal ["Próba"], @hub.inbox.visible.map(&:title)
    assert_nil @hub.connection_failure("whatsapp")
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_match(/result=start point=task_worker action=resume phase=execute wait_ms=\d+/, report)
    assert_match(/result=ok point=task_result action=resume phase=take worker_result=completed .*work_ms=\d+ handoff_ms=\d+/, report)
    assert_includes report, "result=start point=session_state phase=apply"
    assert_includes report, "result=ready point=session_state phase=finish"
    refute_match(/Próba|sample/, report)
    refute_includes @hub.diagnostics.entries.inspect, WhatsApp.profile
    @hub.disconnect
    @hub.tick
    assert @pipe.closed
    refute @hub.ready?
    assert_equal 1, requests.count("restore")
  end

  def test_direct_account_change_after_restore_expires_session_even_after_language_change
    2.times { @hub.tick }
    chat = @hub.inbox.visible.fetch(0)
    @hub.save_draft(chat.key, "Old account")
    @hub.configure(%w[whatsapp messenger], false, false, wa_auto: true,
      routes: { "messenger" => "beeper" }, interface_language: "en")
    @hub.refresh
    assert @hub.whatsapp?
    assert_equal "Old account", @hub.drafts.fetch(chat.key)
    @pipe.account = "different"
    @hub.instance_variable_set(:@next_poll, 0)
    2.times { @hub.tick }
    refute @hub.whatsapp?
    assert @pipe.closed
    assert_equal :expired, @hub.connection_failure("whatsapp")
    refute @hub.resuming_whatsapp?
    assert_empty @hub.drafts
  ensure
    Language.select("auto")
  end

  def test_no_session_file_means_no_attempt_or_repeated_disk_checks
    checks = 0
    @hub.define_singleton_method(:saved_whatsapp?) { checks += 1; false }
    3.times { @hub.tick }
    assert_equal 1, checks
    assert_empty requests
    assert_nil @hub.connection_failure("whatsapp")
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_equal 1, report.scan("result=skipped point=session_state phase=check reason=missing_file").size
    refute_includes report, "action=resume"
  end

  def test_requires_logged_in_session_enabled_direct_route_and_auto_resume
    Session.token = nil
    @hub.tick
    @hub.configure(["messenger"], false, false)
    Session.token = "new"
    @hub.tick
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "beeper" })
    @hub.tick
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "direct" }, wa_auto: false)
    @hub.tick
    assert_empty requests
    @hub.configure(["whatsapp"], false, false, wa_auto: true)
    @hub.tick
    assert @hub.resuming_whatsapp?
  end

  def test_defer_during_operations_and_pairing_then_preserve_beeper
    api = FixtureAPI.new
    @hub.connect(Beeper.new(api))
    messenger = @hub.inbox.visible.first
    @hub.save_draft(messenger.key, "draft")
    @hub.instance_variable_set(:@operation, EltenAPI::Tasks::CancellationToken.new)
    3.times { @hub.tick }
    @hub.instance_variable_set(:@operation, nil)
    @hub.instance_variable_set(:@pairing, Object.new)
    3.times { @hub.tick }
    @hub.instance_variable_set(:@pairing, nil)
    assert_empty requests
    @hub.tick
    task = @hub.instance_variable_get(:@resumes).fetch("whatsapp").task
    finished = false
    task.define_singleton_method(:done?) { finished }
    @hub.tick
    refute @hub.whatsapp?
    finished = true
    @hub.tick
    assert @hub.whatsapp?
    assert @hub.beeper?
    report = @hub.diagnostics.report(network: "whatsapp")
    %w[operation_busy pairing].each do |reason|
      assert_equal 1, report.scan("point=session_state phase=check reason=#{reason}").size
    end
    refute api.closed
    assert_equal "draft", @hub.drafts[messenger.key]
    assert_equal %w[messenger whatsapp], @hub.inbox.visible.map { |chat| chat.account.network }.sort
  end

  def test_expired_session_does_not_retry_or_disconnect_other_clients
    api = FixtureAPI.new
    @hub.connect(Beeper.new(api))
    @pipe.state = "expired"
    4.times { @hub.tick }
    assert_equal :expired, @hub.connection_failure("whatsapp")
    assert_nil @hub.connection_failure("messenger")
    assert @hub.beeper?
    refute api.closed
    assert @pipe.closed
    refute @hub.whatsapp?
    assert_equal 1, requests.count("restore")
  end

  def test_background_timeout_closes_client_and_discards_result
    @hub.tick
    task = @hub.instance_variable_get(:@resumes).fetch("whatsapp").task
    task.define_singleton_method(:take) { Struct.new(:error).new(EltenAPI::Tasks::TimedOut.new) }
    @hub.tick
    assert @pipe.closed
    assert_equal :timeout, @hub.connection_failure("whatsapp")
    assert_match(/result=timeout point=task_result action=resume phase=take .*exception=EltenAPI::Tasks::TimedOut/, @hub.diagnostics.report)
    refute @hub.whatsapp?
  end

  def test_missing_result_does_not_report_a_worker_crash_or_retry
    @hub.tick
    task = @hub.instance_variable_get(:@resumes).fetch("whatsapp").task
    def task.take = nil
    4.times { @hub.tick }
    assert_equal :interrupted, @hub.connection_failure("whatsapp")
    assert_equal 1, requests.count("restore")
    assert @pipe.closed
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_includes report, "result=interrupted point=task_result action=resume phase=take reason=missing_result"
    assert_includes report, "result=stopped point=session_state phase=retry reason=not_retryable"
    refute_match(/CRITICAL|result=ready point=session_state/, report)
  end

  def test_take_error_prevents_attachment
    stopped = []
    @hub.define_singleton_method(:connection_stopped) { |key, reason| stopped << [key, reason] }
    @hub.tick
    task = @hub.instance_variable_get(:@resumes).fetch("whatsapp").task
    def task.take = Struct.new(:error).new(IOError.new("private-worker"))
    @hub.tick
    assert_equal :service, @hub.connection_failure("whatsapp")
    refute @hub.resuming_whatsapp?
    assert_equal [["whatsapp", :service]], stopped
    assert @pipe.closed
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_match(/result=error point=task_result action=resume phase=take handled=false .*exception=IOError/, report)
    refute_match(/phase=apply|private-worker/, report)
  end

  def test_attachment_failure_is_reported_after_successful_take
    @hub.define_singleton_method(:attach_direct) { |*| raise IOError, "private-attachment" }
    2.times { @hub.tick }
    assert_equal :service, @hub.connection_failure("whatsapp")
    assert @pipe.closed
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_includes report, "result=ok point=task_result action=resume phase=take"
    assert_match(/result=error point=session_state action=resume phase=apply .*exception=IOError/, report)
    refute_match(/result=ready point=session_state|private-attachment|result=error point=task_worker/, report)
  end

  def test_successful_task_with_a_missing_page_still_fails_during_response_check
    @hub.tick
    task = @hub.instance_variable_get(:@resumes).fetch("whatsapp").task
    def task.take = Struct.new(:error, :value).new(nil, nil)
    @hub.tick
    assert_equal :service, @hub.connection_failure("whatsapp")
    refute @hub.resuming_whatsapp?
    assert @pipe.closed
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_includes report, "result=service point=session_state action=resume phase=response reason=missing_result"
    refute_match(/phase=apply|NoMethodError|CRITICAL/, report)
  end

  def test_error_returned_in_page_is_not_an_attachment_failure
    @hub.tick
    task = @hub.instance_variable_get(:@resumes).fetch("whatsapp").task
    page = Snapshot.new([], [["whatsapp", :expired]], false)
    task.define_singleton_method(:take) { Struct.new(:error, :value).new(nil, page) }
    @hub.tick
    assert_equal :expired, @hub.connection_failure("whatsapp")
    refute @hub.resuming_whatsapp?
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_includes report, "result=expired point=session_state action=resume phase=response handled=true"
    refute_includes report, "phase=apply"
  end

  def test_invalidated_profile_blocks_automatic_login_even_after_a_new_session
    @hub.define_singleton_method(:connection_blocked?) { |key| key == "whatsapp" }
    @hub.tick
    Session.token = "next"
    2.times { @hub.tick }
    assert_empty requests
    refute @hub.resuming_whatsapp?
  end

  def test_transient_service_error_continues_after_a_long_outage_until_expired
    clock = 0
    @hub.define_singleton_method(:monotonic) { clock }
    failures = [:service] * 8 + [:expired]
    stopped = []
    @hub.define_singleton_method(:connection_stopped) { |key, reason| stopped << [key, reason] }
    @hub.define_singleton_method(:new_whatsapp_client) do
      pipe = WhatsAppTest::Pipe.new
      pipe.define_singleton_method(:call) do |data, token, **options|
        raise Communicator::Failure.new(failures.shift) if data["op"] == "restore"
        super(data, token, **options)
      end
      WhatsApp.new(pipe, diagnostics)
    end
    2.times { @hub.tick }
    [5, 20, 60, 180, 300, 600, 900, 900].each do |delay|
      assert @hub.waiting_to_resume?("whatsapp")
      assert_empty stopped
      clock += delay
      2.times { @hub.tick }
    end
    refute @hub.resuming_whatsapp?
    assert_equal [["whatsapp", :expired]], stopped
    assert_empty failures
  end

  def test_busy_before_queueing_is_not_a_completed_worker
    tasks = EltenAPI::Tasks
    start = tasks.method(:start)
    tasks.define_singleton_method(:start) { |**| raise EltenAPI::Tasks::Busy, "private-queue" }
    @hub.tick
    assert @hub.waiting_to_resume?("whatsapp")
    assert_equal :busy, @hub.connection_failure("whatsapp")
    assert_empty requests
    report = @hub.diagnostics.report(network: "whatsapp")
    assert_match(/result=busy point=task_queue action=resume phase=enqueue handled=true worker_result=not_started .*exception=EltenAPI::Tasks::Busy/, report)
    refute_match(/result=queued action=resume|point=task_worker|private-queue/, report)
  ensure
    tasks.define_singleton_method(:start, start) if start
  end

  def test_cancel_pending_result_on_route_change
    @hub.tick
    assert @hub.resuming_whatsapp?
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "whatsapp" => "beeper" })
    assert @pipe.closed
    @hub.tick
    refute @hub.resuming_whatsapp?
    assert_includes @hub.diagnostics.report, "result=cancelled point=session_state phase=cancel reason=bridge_changed retry=false active=true"
    refute @hub.ready?
    assert_empty @hub.inbox.visible
  end

  def test_turning_auto_off_cancels_pending_result_without_disabling_the_network
    @hub.tick
    assert @hub.resuming_whatsapp?
    manual = WhatsApp.new(WhatsAppTest::Pipe.new, @hub.diagnostics)
    assert_equal :busy, assert_raises(Failure) { @hub.pair_whatsapp(nil, manual, restore: true) }.reason
    @hub.configure(@hub.configured, false, false, wa_auto: false)
    assert @pipe.closed
    assert @hub.direct?("whatsapp")
    refute @hub.resuming_whatsapp?
    @hub.tick
    refute @hub.ready?
  end

  def test_offline_retries_only_after_the_delay
    clock = 0
    @hub.define_singleton_method(:monotonic) { clock }
    @pipe.state = "offline"
    4.times { @hub.tick }
    assert_equal :offline, @hub.connection_failure("whatsapp")
    assert @pipe.closed
    assert_equal 1, requests.count("restore")
    assert @hub.waiting_to_resume?("whatsapp")
    pipe = WhatsAppTest::Pipe.new
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(pipe, diagnostics) }
    clock += 5
    2.times { @hub.tick }
    assert @hub.whatsapp?
    refute @hub.resuming_whatsapp?
    assert_equal %w[hello restore status snapshot], pipe.requests.map { |data| data["op"] }
  end

  def test_whatsapp_route_change_resets_retry_count_after_successful_recovery
    clock = 0
    @hub.define_singleton_method(:monotonic) { clock }
    @pipe.state = "offline"
    2.times { @hub.tick }
    pipe = WhatsAppTest::Pipe.new
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(pipe, diagnostics) }
    clock += 5
    2.times { @hub.tick }
    assert @hub.whatsapp?
    %w[beeper direct].each do |route|
      @hub.configure(["whatsapp"], false, false, wa_auto: true, routes: { "whatsapp" => route })
    end
    pipe = WhatsAppTest::Pipe.new
    pipe.state = "offline"
    2.times { @hub.tick }
    assert @hub.waiting_to_resume?("whatsapp")
    rows = @hub.diagnostics.report(network: "whatsapp").lines.grep(/phase=retry delay_ms=/)
    assert_equal 2, rows.length
    assert_equal 2, rows.map { |row| row[/ trace=(\S+)/, 1] }.uniq.size
    assert rows.all? { |row| row.include?("delay_ms=5000 attempts=1") }
  end

  def test_cancel_on_logout_and_allow_next_session
    @hub.tick
    Session.token = nil
    @hub.tick
    assert @pipe.closed
    refute @hub.resuming_whatsapp?
    refute @hub.ready?
    pipe = WhatsAppTest::Pipe.new
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(pipe, diagnostics) }
    Session.token = "next"
    2.times { @hub.tick }
    assert @hub.whatsapp?
    refute pipe.closed
  end
end
