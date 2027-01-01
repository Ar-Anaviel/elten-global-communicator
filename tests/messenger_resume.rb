class MessengerResumeTest < Minitest::Test
  include Communicator

  class Pipe < MessengerProbeTest::Pipe
    attr_writer :snapshot_failure

    def initialize(storage, failure)
      super(storage)
      @failure = failure
    end

    def drain_calls = []

    def call(request, token, **options)
      response = super
      raise Communicator::Failure.new(@failure) if @failure && request["op"] == "resume"
      raise Communicator::Failure.new(@snapshot_failure) if @snapshot_failure && request["op"] == "snapshot"
      response
    end
  end

  def setup
    @previous_session = Session.token
    Session.token = "sample-session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @clock = 100
    now = -> { @clock }
    @storage = storage = { Messenger.profile => "test-owner" }
    @pipes = pipes = []
    @resume_errors = failures = []
    @hub.define_singleton_method(:monotonic) { now.call }
    @hub.define_singleton_method(:resume_interfaces) { [] }
    @hub.define_singleton_method(:saved_whatsapp?) { false }
    @hub.define_singleton_method(:saved_messenger?) { storage.key?(Messenger.profile) }
    @hub.define_singleton_method(:new_messenger_client) do
      pipe = Pipe.new(storage, failures.shift)
      pipes << pipe
      Messenger.new(pipe, diagnostics)
    end
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
  end

  def teardown
    @hub.disconnect
    Session.token = @previous_session
  end

  def tick_twice
    2.times { @hub.tick }
  end

  def test_saved_session_restores_without_credentials_or_history_pin
    assert @hub.ms_auto
    @hub.tick
    assert @hub.resuming_messenger?
    refute @hub.ready?
    @hub.tick
    assert @hub.messenger?
    assert @hub.messenger_needs_pin?
    refute @hub.resuming_messenger?
    assert_nil @hub.connection_failure("messenger")
    assert_equal ["Rozmowa"], @hub.inbox.visible.map(&:title)
    assert_equal %w[hello resume snapshot], @pipes.fetch(0).ops
    assert_empty @host.notices
  end

  def test_removal_waits_for_its_own_resume_even_before_a_session_is_attached
    @hub.tick
    assert @hub.resuming_messenger?
    assert_equal :busy, assert_raises(Failure) { @hub.forget_messenger }.reason
    @hub.tick
    assert @hub.messenger?
    assert_equal 1, @pipes.length
    refute_includes @pipes.first.ops, "forget"
  end

  def test_no_attempt_before_first_messenger_login
    @storage.clear
    tick_twice
    @clock += 600
    tick_twice
    assert_empty @pipes
    refute @hub.resuming_messenger?
    assert_nil @hub.connection_failure("messenger")
  end

  %i[expired credentials browser_required denied account_suspended rate_limited sms_unavailable].each do |reason|
    define_method(:"test_#{reason}_requires_manual_action") do
      @resume_errors << reason
      tick_twice
      assert_equal reason, @hub.connection_failure("messenger")
      refute @hub.resuming_messenger?
      assert @pipes.fetch(0).closed
      assert_equal %w[hello resume], @pipes.first.ops
      @clock += 600
      tick_twice
      assert_equal 1, @pipes.length
      refute @hub.messenger?
    end
  end

  def test_offline_retries_with_a_fresh_client_after_five_seconds
    @resume_errors << :offline
    tick_twice
    assert @pipes.fetch(0).closed
    assert @hub.resuming_messenger?
    assert_equal :offline, @hub.connection_failure("messenger")
    @clock += 4
    tick_twice
    assert_equal 1, @pipes.length
    @clock += 1
    tick_twice
    assert_equal 2, @pipes.length
    assert_equal %w[hello resume snapshot], @pipes.last.ops
    assert @hub.messenger?
    refute @hub.resuming_messenger?
    assert_nil @hub.connection_failure("messenger")
  end

  def test_retained_recording_survives_automatic_recovery_inside_consent_dialog
    tick_twice
    chat = @hub.inbox.visible.first
    screen = ThreadView.new(@hub, View.new(@host), chat)
    screen.instance_variable_set(:@session_revision, @hub.session_revision)
    recording = Object.new
    screen.instance_variable_set(:@recording, recording)
    @pipes.first.snapshot_failure = :offline
    @clock += 3
    tick_twice
    assert_equal :offline, @hub.connection_failure("messenger")
    resume = lambda do
      @clock += 5
      tick_twice
      assert @hub.messenger?
      assert_nil @hub.connection_failure("messenger")
      true
    end
    screen.define_singleton_method(:confirm) { |_| resume.call }
    screen.send(:retain_recording)
    assert_nil screen.instance_variable_get(:@recording)
    @hub.active = chat.key
    assert_equal [recording, nil], @hub.take_voice_draft(chat)
    assert_nil @hub.take_voice_draft(chat)
    refute_includes @pipes.last.ops, "send_voice"
  end

  def test_interrupted_draft_reappears_only_after_automatic_recovery
    tick_twice
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "Not sent")
    @pipes.first.snapshot_failure = :offline
    @clock += 3
    tick_twice
    assert_empty @hub.drafts
    assert_equal ["messenger"], @hub.draft_networks
    @clock += 5
    tick_twice
    assert_equal "Not sent", @hub.drafts.fetch(chat.key)
    refute_includes @pipes.last.ops, "send"
    refute_includes @hub.diagnostics.report, "Not sent"
  end

  def test_interrupted_draft_preserves_latest_edit_when_the_form_closes_offline
    tick_twice
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "Original")
    Form.steps = [proc do |form|
      form.fields[1].set_text("Latest edit")
      @hub.detach("messenger", :offline)
      form.timer.call
    end]
    ThreadView.new(@hub, View.new(@host), chat).run
    assert_empty @hub.drafts
    @clock += 5
    tick_twice
    assert_equal "Latest edit", @hub.drafts.fetch(chat.key)
  ensure
    Thread.current[:egk_test_ui] = nil
    Form.steps = []
  end

  def test_interrupted_draft_is_not_recovered_after_a_manual_reset_or_session_change
    tick_twice
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "Not sent")
    @hub.detach("messenger", :offline)
    @hub.detach("messenger")
    assert_empty @hub.draft_networks
    @clock += 5
    tick_twice
    assert_empty @hub.drafts
    @hub.save_draft(chat.key, "Another draft")
    @hub.detach("messenger", :offline)
    Session.token = "new session"
    @hub.check_session
    assert_empty @hub.draft_networks
  end

  def test_auto_resume_and_retries_share_only_their_own_trace_inside_another_form
    @resume_errors << :offline
    log = @hub.diagnostics
    log.clear
    log.action(:settings, network: :whatsapp, trigger: :menu) do
      unrelated = Diagnostics.current
      tick_twice
      @clock += 5
      tick_twice
      assert_same unrelated, Diagnostics.current
      lines = log.operation(unrelated.operation)
      refute lines.any? { |line| line.include?("module=messenger") }
    end
    assert @hub.messenger?
    report = log.report(network: "messenger")
    assert_equal 1, report.scan(/ trace=\S+/).uniq.size
    assert_equal 2, report.scan("result=start action=resume").size
    assert_includes report, "trigger=retry attempts=2"
    assert_includes report, "point=session_state phase=retry delay_ms=5000 attempts=1 reason=offline"
    assert_includes report, "result=ready point=session_state phase=finish"
    refute_match(/test-owner|sample-session|private|Próba/, report)
  end

  def test_clearing_diagnostics_does_not_silence_a_new_retry_or_restore_old_entries
    @resume_errors << :offline
    tick_twice
    log = @hub.diagnostics
    old = log.report[/ trace=(\S+)/, 1]
    log.clear
    @clock += 5
    tick_twice
    assert @hub.messenger?
    report = log.report(network: "messenger")
    refute_includes report, "trace=#{old} "
    assert_includes report, "trigger=retry attempts=2"
    assert_includes report, "point=session_state phase=finish"
  end

  def test_reenabling_direct_route_after_success_starts_an_independent_trace
    @resume_errors << :offline
    tick_twice
    @clock += 5
    tick_twice
    assert @hub.messenger?
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    tick_twice
    assert @hub.messenger?
    rows = @hub.diagnostics.report(network: "messenger").lines.grep(/result=start action=resume/)
    assert_equal 3, rows.size
    assert_equal 2, rows.map { |row| row[/ trace=(\S+)/, 1] }.uniq.size
    assert_match(/trigger=automatic attempts=1/, rows.first)
  end

  def test_a_new_route_starts_its_retry_count_at_one_without_changing_later_delays
    @resume_errors << :offline
    tick_twice
    @clock += 5
    tick_twice
    assert @hub.messenger?
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    @resume_errors.concat([:offline, :offline])
    tick_twice
    log = @hub.diagnostics
    first = log.report(network: "messenger").lines.grep(/phase=retry delay_ms=/).first
    assert_includes first, "delay_ms=5000 attempts=1"
    @clock += 5
    tick_twice
    assert_equal 4, @pipes.length
    next_delay = log.report(network: "messenger").lines.grep(/phase=retry delay_ms=/).first
    assert_includes next_delay, "delay_ms=20000 attempts=2"
    assert_equal first[/ trace=(\S+)/, 1], next_delay[/ trace=(\S+)/, 1]
  end

  def test_expired_retry_reports_a_missing_file_once
    @resume_errors << :offline
    tick_twice
    @storage.clear
    @clock += 5
    5.times { @hub.tick }
    assert_equal 1, @pipes.length
    refute @hub.resuming_messenger?
    report = @hub.diagnostics.report
    assert_equal 1, report.scan("result=cancelled point=session_state phase=cancel reason=missing_file retry=true active=false").size
    refute_includes report, "trigger=retry attempts=2"
  end

  def test_cancellation_closes_unattached_client_and_discards_result
    @hub.tick
    assert @hub.resuming_messenger?
    @hub.cancel_messenger_resume
    assert @pipes.fetch(0).closed
    refute @hub.resuming_messenger?
    refute @hub.messenger?
    assert_empty @hub.inbox.visible
    assert_includes @hub.diagnostics.report, "result=cancelled point=session_state phase=cancel reason=cancelled retry=false active=true"
  end

  def test_lost_connection_during_poll_restores_the_inbox
    tick_twice
    assert @hub.messenger?
    original = @hub.inbox.visible.first.key
    @pipes.first.snapshot_failure = :offline
    @clock += 3
    tick_twice
    assert @pipes.first.closed
    refute @hub.messenger?
    assert @hub.resuming_messenger?
    @clock += 5
    tick_twice
    assert @hub.messenger?
    assert_equal 2, @pipes.length
    assert_equal [original], @hub.inbox.visible.map(&:key)
  end

  def test_disabling_auto_resume_cancels_retry_and_keeps_direct_route
    @resume_errors << :offline
    tick_twice
    assert @hub.resuming_messenger?
    @hub.configure(["messenger"], false, false, ms_auto: false)
    assert_includes @hub.diagnostics.report, "point=session_state phase=cancel reason=disabled retry=true active=false"
    refute @hub.resuming_messenger?
    assert @hub.direct?("messenger")
    refute Hub.new(@host).ms_auto
    @clock += 600
    tick_twice
    assert_equal 1, @pipes.length
    @hub.configure(["messenger"], false, false, ms_auto: true)
    tick_twice
    assert @hub.messenger?
  end

  def test_beeper_route_cancels_pending_direct_resume
    @hub.tick
    assert @hub.resuming_messenger?
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    tick_twice
    assert @pipes.fetch(0).closed
    refute @hub.resuming_messenger?
    refute @hub.messenger?
    assert_empty @hub.inbox.visible
  end

  def test_logout_discards_pending_result_and_next_session_can_resume
    @hub.tick
    old = @hub.diagnostics
    trace = old.report(network: "messenger")[/ trace=(\S+)/, 1]
    original_close = old.method(:close)
    final_report = nil
    old.define_singleton_method(:close) do
      final_report = report(network: "messenger")
      original_close.call
    end
    Session.token = nil
    tick_twice
    assert @pipes.fetch(0).closed
    assert_equal 1, @pipes.length
    refute @hub.resuming_messenger?
    refute @hub.messenger?
    assert_empty @hub.inbox.visible
    Session.token = "next-session"
    tick_twice
    assert @hub.messenger?
    assert_equal 2, @pipes.length
    refute @pipes.last.closed
    assert_includes final_report, "point=session_state phase=cancel reason=session_changed"
    refute_same old, @hub.diagnostics
    refute_includes @hub.diagnostics.report, "trace=#{trace} "
    refute_includes @hub.diagnostics.report, "phase=cancel"
  end

  def test_manual_disconnect_stays_disconnected
    tick_twice
    assert @hub.messenger?
    @hub.disconnect
    @clock += 600
    tick_twice
    assert @pipes.fetch(0).closed
    assert_equal 1, @pipes.length
    refute @hub.resuming_messenger?
    refute @hub.messenger?
  end

  def enable_both
    @hub.configure(%w[whatsapp messenger], false, false)
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.define_singleton_method(:new_whatsapp_client) do
      WhatsApp.new(WhatsAppTest::Pipe.new, diagnostics)
    end
  end

  def test_both_resume_on_start_with_separate_attempts_and_no_automatic_send
    enable_both
    tick_twice
    assert @hub.messenger?
    assert @hub.whatsapp?
    assert_equal %w[messenger whatsapp], @hub.inbox.visible.map { |c| c.account.network }.sort
    entries = @hub.diagnostics.entries
    assert_equal [1], entries.select { |e| e.stage == :wa_restore }.map(&:attempt).uniq
    assert_equal [2], entries.select { |e| e.stage == :ms_resume }.map(&:attempt).uniq
    assert_equal [1, 2], entries.select { |e| e.result == :ready && e.stage == :session }.map(&:attempt)
    traces = %w[whatsapp messenger].map do |network|
      @hub.diagnostics.report(network: network).lines.grep(/action=resume|point=session_state phase=finish/).map { |line| line[/ trace=(\S+)/, 1] }.uniq
    end
    assert_equal [1, 1], traces.map(&:length)
    refute_equal traces.first, traces.last
    assert_equal %w[hello resume snapshot], @pipes.first.ops
    @hub.detach("messenger")
    @clock += 600
    tick_twice
    assert @hub.whatsapp?
    refute @hub.resuming_messenger?
    refute @hub.messenger?
  end

  def test_offline_for_both_on_manual_refresh_restores_each_once
    enable_both
    tick_twice
    @pipes.first.snapshot_failure = :offline
    wa = @hub.inbox.visible.find { |c| c.account.network == "whatsapp" }
    @hub.thread_source(wa.key).define_singleton_method(:snapshot) { |*, **| raise Communicator::Failure.new(:offline) }
    assert_equal :offline, assert_raises(Failure) { @hub.refresh }.reason
    refute @hub.ready?
    assert @hub.waiting_to_resume?("messenger")
    assert @hub.waiting_to_resume?("whatsapp")
    @clock += 5
    tick_twice
    assert @hub.whatsapp?
    assert @hub.messenger?
    assert_equal 2, @pipes.length
  end

  def test_cancel_from_inbox_while_waiting_does_not_cancel_other_network
    enable_both
    @resume_errors << :offline
    tick_twice
    assert @hub.whatsapp?
    view = View.new(@host)
    notices = []
    view.define_singleton_method(:alert) { |text| notices << text }
    assert_match(/spróbuje ponownie.*Anuluj/, view.connection_actions.fetch(:cancel_ms_resume))
    view.send(:dispatch, :cancel_ms_resume)
    assert_equal 1, notices.size
    @clock += 50
    tick_twice
    assert @hub.whatsapp?
    assert_equal 1, @pipes.length
    assert view.connection_actions.key?(:connect_messenger)
    refute @hub.resuming_messenger?
  end

  def test_long_outage_caps_the_interval_not_the_number_of_attempts
    @resume_errors.concat([:offline] * 10)
    tick_twice
    [5, 20, 60, 180, 300, 600, 900, 900, 900, 900].each do |delay|
      count = @pipes.size
      @clock += delay - 1
      tick_twice
      assert_equal count, @pipes.size
      @clock += 1
      tick_twice
      assert_equal count + 1, @pipes.size
    end
    refute @hub.resuming_messenger?
    assert @hub.messenger?
    @clock += 3600
    tick_twice
    assert_equal 11, @pipes.size
    assert @pipes.take(10).all?(&:closed)
    assert @pipes.all? { |pipe| (pipe.ops - %w[hello resume snapshot]).empty? }
    refute_includes @hub.diagnostics.report, "reason=retry_limit"
  end

  def test_timeout_busy_and_service_share_the_backoff_then_recover
    @resume_errors.push(:timeout, :busy, :service, :timeout)
    tick_twice
    [5, 20, 60].each do |delay|
      @clock += delay
      tick_twice
    end
    assert_equal 4, @pipes.size
    assert @pipes.all?(&:closed)
    assert @hub.resuming_messenger?
    assert_equal :timeout, @hub.connection_failure("messenger")
    report = @hub.diagnostics.report(network: "messenger")
    assert_equal 4, report.scan("result=queued point=session_state phase=retry").size
    @clock += 180
    tick_twice
    assert @hub.messenger?
    assert_nil @hub.connection_failure("messenger")
  end

  def test_resume_after_a_long_timer_pause_does_not_repeat_missed_attempts
    wall = 0
    @hub.define_singleton_method(:resume_wall_time) { wall }
    @resume_errors.push(:offline, :offline, :busy)
    tick_twice
    @clock += 5
    tick_twice
    @clock += 6
    wall += 3600
    tick_twice
    assert_equal 3, @pipes.size
    assert_includes @hub.diagnostics.report, "phase=retry reason=wake"
    # A second wake and flapping peer do not accelerate the new attempt.
    wall += 120
    @clock += 6
    @hub.send(:resume_network_recovered, "whatsapp")
    tick_twice
    assert_equal 3, @pipes.size
    @clock += 54
    tick_twice
    assert @hub.messenger?
  end

  def test_recovered_peer_only_advances_other_pending_retries_and_never_resurrects_a_cancelled_one
    @resume_errors.concat([:offline] * 3)
    tick_twice
    @clock += 5
    tick_twice
    @clock += 6
    @hub.send(:resume_network_recovered, "messenger")
    tick_twice
    assert_equal 2, @pipes.size
    @hub.send(:resume_network_recovered, "whatsapp")
    tick_twice
    assert_equal 3, @pipes.size
    assert_includes @hub.diagnostics.report, "phase=retry reason=network_restored"
    @hub.cancel_messenger_resume
    @clock += 1000
    @hub.send(:resume_network_recovered, "whatsapp")
    tick_twice
    assert_equal 3, @pipes.size
    refute @hub.resuming_messenger?
  end

  def test_a_new_interface_shortens_the_wait_without_a_network_request
    interfaces = []
    @hub.define_singleton_method(:resume_interfaces) { interfaces.dup }
    @resume_errors.push(:offline, :offline)
    tick_twice
    @clock += 5
    tick_twice
    tick_twice
    assert_equal 2, @pipes.size
    interfaces << 111_222_333
    @clock += 6
    3.times { @hub.tick }
    assert_equal 3, @pipes.size
    assert @hub.messenger?
    refute_includes @hub.diagnostics.report, "111222333"
  end

  def test_interface_hints_ignore_unusable_addresses_and_never_return_addresses
    addresses = %w[0.0.0.0 127.0.0.1 169.254.1.1 224.0.0.1 :: ::1 fe80::1 ff02::1 192.0.2.1 2001:db8::1]
    signal = ResumeSignals.instance_method(:resume_interfaces)
    identities = signal.bind_call(@hub, addresses.map { |value| Addrinfo.ip(value) })
    assert_equal addresses.last(2).map(&:hash), identities
  end

  def test_network_change_waits_at_least_five_seconds_after_a_failed_attempt
    @resume_errors.push(:offline, :offline)
    tick_twice
    @clock += 5
    tick_twice
    @hub.send(:resume_network_recovered, "whatsapp")
    @clock += 4
    tick_twice
    assert_equal 2, @pipes.size
    @clock += 1
    tick_twice
    assert @hub.messenger?
  end

  def test_verification_during_retry_stops_both_the_worker_and_the_timer
    @resume_errors.push(:offline, :browser_required)
    tick_twice
    @clock += 5
    tick_twice
    assert_equal :browser_required, @hub.connection_failure("messenger")
    refute @hub.resuming_messenger?
    @clock += 3600
    tick_twice
    assert_equal 2, @pipes.length
    assert @pipes.all? { |pipe| pipe.closed && pipe.ops == %w[hello resume] }
    assert_includes @hub.diagnostics.report, "point=session_state phase=retry reason=not_retryable attempts=1 retry=false"
  end

  def connect_whatsapp
    @hub.configure(%w[whatsapp messenger], false, false, wa_auto: false)
    wa = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp(nil, WhatsApp.new(wa, @hub.diagnostics), restore: true)
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "draft")
    [wa, chat]
  end

  def test_whatsapp_failure_during_refresh_preserves_both_messenger_receipts
    wa, = connect_whatsapp
    tick_twice
    chat = @hub.inbox.visible.find { |entry| entry.account.network == "messenger" }
    client = @hub.thread_source(chat.key)
    message = @hub.history(chat).items.find(&:unread)
    results = []
    [message.with(id: "earlier"), message].each do |item|
      @hub.visit_message(chat, item) { |ok| results << [item.id, ok] }
    end
    assert_equal 1, @pipes.first.ops.count("read")
    wa.define_singleton_method(:call) do |data, token, **options|
      raise Communicator::Failure.new(:offline) if data["op"] == "snapshot"
      super(data, token, **options)
    end
    @hub.refresh
    refute @hub.whatsapp?
    assert_same client, @hub.thread_source(chat.key)
    tick_twice
    assert_equal [["earlier", true], [message.id, true]], results
    assert_equal ["earlier", message.id], @pipes.first.requests.filter_map { |r| r["id"] if r["op"] == "read" }
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
  end

  def test_detaching_messenger_cancels_only_its_active_and_queued_receipts
    wa, chat = connect_whatsapp
    tick_twice
    messenger = @hub.inbox.visible.find { |entry| entry.account.network == "messenger" }
    item = @hub.history(messenger).items.find(&:unread)
    message = @hub.history(chat).items.first
    results = []
    @hub.visit_message(messenger, item) { flunk }
    @hub.visit_message(chat, message) { |ok| results << ok }
    @hub.visit_message(messenger, item.with(id: "next")) { flunk }
    @hub.detach("messenger", :offline)
    tick_twice
    assert_equal [true], results
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    assert_equal 1, wa.requests.count { |r| r["op"] == "read_message" }
    assert_equal 1, @pipes.first.ops.count("read")
    assert_equal "draft", @hub.drafts[chat.key]
  end

  def test_same_chat_on_a_replacement_client_cannot_inherit_receipts
    wa, chat = connect_whatsapp
    item = @hub.history(chat).items.first
    @hub.visit_message(chat, item) { flunk }
    @hub.visit_message(chat, item.with(id: "next")) { flunk }
    pipe = WhatsAppTest::Pipe.new
    client = WhatsApp.new(pipe, @hub.diagnostics)
    page = client.snapshot(["whatsapp"], 40, EltenAPI::Tasks::CancellationToken.new)
    assert chat.same_thread?(page.chats.first)
    @hub.send(:attach_direct, "whatsapp", client, page)
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    results = []
    @hub.visit_message(page.chats.first, item) { |ok| results << ok }
    tick_twice
    assert_equal [true], results
    assert_equal 1, wa.requests.count { |r| r["op"] == "read_message" }
    assert_equal [item.id], pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
  end

  def test_session_change_discards_pending_receipts_for_every_client
    wa, chat = connect_whatsapp
    tick_twice
    messenger = @hub.inbox.visible.find { |entry| entry.account.network == "messenger" }
    @hub.visit_message(messenger, @hub.history(messenger).items.find(&:unread)) { flunk }
    @hub.visit_message(chat, @hub.history(chat).items.first) { flunk }
    Session.token = "new-session"
    @hub.check_session
    assert wa.closed
    assert @pipes.first.closed
    assert_empty @hub.instance_variable_get(:@read_queue)
    assert_nil @hub.instance_variable_get(:@read_task)
    refute wa.requests.any? { |r| r["op"] == "read_message" }
  end

  def test_failed_attempt_and_retry_preserve_other_client_and_draft
    wa, chat = connect_whatsapp
    @resume_errors << :offline
    tick_twice
    assert @hub.whatsapp?
    refute @hub.messenger?
    @clock += 5
    tick_twice
    assert @hub.whatsapp?
    assert @hub.messenger?
    refute wa.closed
    assert_equal "draft", @hub.drafts[chat.key]
    assert_equal %w[messenger whatsapp], @hub.inbox.visible.map { |c| c.account.network }.sort
  end

  def test_partial_poll_failure_only_restarts_messenger
    wa, chat = connect_whatsapp
    tick_twice
    assert @hub.messenger?
    @pipes.first.snapshot_failure = :offline
    @clock += 3
    tick_twice
    assert @pipes.first.closed
    assert @hub.resuming_messenger?
    assert @hub.whatsapp?
    assert_equal [chat.key], @hub.inbox.visible.map(&:key)
    @clock += 5
    tick_twice
    assert @hub.messenger?
    assert @hub.whatsapp?
    refute wa.closed
    assert_equal "draft", @hub.drafts[chat.key]
  end
end
