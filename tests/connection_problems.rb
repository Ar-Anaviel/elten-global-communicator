class ConnectionProblemsTest < Minitest::Test
  include Communicator

  class Screen < View
    attr_accessor :choice, :approve, :on_prompt
    attr_reader :menus, :actions, :questions, :notice

    def initialize(host)
      super
      @menus, @actions, @questions = [], [], []
      @choice = -1
    end

    def choose_index(options, header:, **)
      @menus << [header, options]
      @on_prompt&.call
      @choice
    end

    def dispatch(action, **) = @actions << action
    def alert(message) = @notice = message
    def main_choice(*) = nil

    def confirm(text)
      @questions << text
      @approve&.call
    end
  end

  def setup
    @previous = Session.token
    Session.token = "sample-session"
    @host = Host.new
    @now = 10
    open_profile
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "direct" })
  end

  def open_profile
    @hub = @host.hub = Hub.new(@host)
    clock = -> { @now }
    @hub.define_singleton_method(:monotonic) { clock.call }
    @hub.define_singleton_method(:saved_messenger?) { false }
    @hub.define_singleton_method(:saved_whatsapp?) { false }
    @hub.define_singleton_method(:resume_interfaces) { [] }
    @screen = Screen.new(@host)
  end

  def teardown
    EltenAPI::UI.muted = false
    @hub.disconnect
    Session.token = @previous
  end

  def whatsapp
    @pipe = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
  end

  def messenger_error(reason)
    @hub.define_singleton_method(:saved_messenger?) { true }
    storage = { Messenger.profile => "test-owner" }
    @hub.define_singleton_method(:new_messenger_client) do
      Messenger.new(MessengerResumeTest::Pipe.new(storage, reason), diagnostics)
    end
    2.times { @hub.tick }
  end

  def test_expired_last_service_notifies_without_chat_notifications_and_opens_recovery
    whatsapp
    @hub.detach("whatsapp", :expired)
    refute @hub.ready?
    notice = @host.notices.fetch(0)
    assert_equal "WhatsApp", notice.options[:title]
    assert_match(/ważność/, notice.body)
    action = notice.options[:action]
    refute_includes action.join, "whatsapp"
    assert_nil @hub.notification_target(action, Object.new)
    assert_nil @hub.notification_target(["connection", "stale"], notice)
    target = @hub.notification_target(action, notice)
    assert_same target, @hub.connection_problems.first
    @screen.choice = 0
    @screen.run(target)
    assert_equal [:pair_whatsapp], @screen.actions
    assert_empty @screen.questions
    whatsapp
    assert notice.revoked
    assert_nil @hub.notification_target(action, notice)
    assert_empty @hub.connection_problems
  end

  def test_rejected_messenger_restore_does_not_affect_whatsapp_or_repeat
    whatsapp
    messenger_error(:credentials)
    @now += 86_400
    3.times { @hub.tick }
    assert @hub.whatsapp?
    refute @hub.resuming_messenger?
    assert_equal 1, @host.notices.size
    notice = @host.notices.first
    assert_equal "Messenger", notice.options[:title]
    assert_match(/odrzucił/, notice.body)
    refute_match(/sample-session|test-owner|private/, notice.inspect)
    @screen.choice = 1
    @screen.run(:home)
    assert_match(/Messenger.*odrzucił/, @screen.menus.first.first)
    assert_empty @screen.actions
    @screen.choice = 2
    @screen.run(:home)
    assert notice.revoked
    @screen.run(:home)
    assert_equal 2, @screen.menus.size
    assert_empty @hub.connection_problems
    refute @hub.resuming_messenger?
    report = @hub.diagnostics.report(network: "messenger")
    assert_includes report, "point=connection_alert phase=post alert_type=stopped reason=credentials direct=true notification=true"
    assert_includes report, "result=skipped point=connection_alert phase=response"
    assert_includes report, "result=cancelled point=connection_alert phase=response"
    refute_includes report, notice.options[:action].last
  end

  def test_missed_alert_persists_but_stale_authentication_is_not_replayed
    messenger_error(:expired)
    notice = @host.notices.fetch(0)
    @hub.disconnect
    open_profile
    @hub.define_singleton_method(:saved_messenger?) { true }
    @hub.define_singleton_method(:new_messenger_client) { flunk "unexpected attempt" }
    3.times { @hub.tick }
    assert_equal :expired, @hub.connection_failure("messenger")
    refute @hub.resuming_messenger?
    assert_nil @hub.notification_target(notice.options[:action], notice)
    assert_equal 1, @host.notices.size
    @screen.run(:home)
    assert_match(/Messenger.*wygasła/, @screen.menus.first.first)
    @screen.choice = 2
    @screen.run(:home)
    @hub.disconnect
    open_profile
    assert_empty @hub.connection_problems
    assert_equal :expired, @hub.connection_failure("messenger")
  end

  def test_recovery_requires_explicit_consent_to_remove_invalid_saved_keys
    messenger_error(:expired)
    @screen.choice = 0
    @hub.define_singleton_method(:forget_messenger) { raise "must not run" }
    @screen.run(:home)
    assert_match(/klucze.*historię/, @screen.questions.first)
    assert_empty @screen.actions
    assert_equal 1, @hub.connection_problems.size
    @screen.approve = proc { Session.token = nil; true }
    @screen.run(:home)
    assert_empty @screen.actions
    assert_empty @hub.connection_problems
  end

  def test_recovery_goes_straight_to_messenger_sign_in_after_confirmed_reset
    whatsapp
    messenger_error(:expired)
    @screen.choice = 0
    @screen.approve = proc { @hub.detach("whatsapp"); true }
    @hub.define_singleton_method(:forget_messenger) do
      clear_connection_problem("messenger")
      true
    end
    @screen.run(:home)
    assert_equal [:connect_messenger], @screen.actions
    assert_empty @hub.connection_problems
    assert @host.notices.first.revoked
  end

  def test_new_logout_while_main_menu_is_open_shows_once_before_inbox
    hub = @hub
    choices = [:inbox, :filtered_inbox, :inbox]
    @screen.define_singleton_method(:main_choice) do |*|
      hub.send(:connection_stopped, "messenger", :expired) if choices.size == 3
      choices.shift
    end
    @screen.choice = 1
    @screen.run(:home)
    assert_equal 1, @screen.menus.size
    assert_equal [:inbox, :filtered_inbox, :inbox], @screen.actions
    @screen.run(:home)
    assert_equal 2, @screen.menus.size
  end

  def test_manual_retry_after_prolonged_outage_withdraws_notice_on_success
    messenger_error(:offline)
    @now += 61
    2.times { @hub.tick }
    notice = @host.notices.fetch(0)
    storage = { Messenger.profile => "test-owner" }
    @hub.define_singleton_method(:new_messenger_client) do
      Messenger.new(MessengerResumeTest::Pipe.new(storage, nil), diagnostics)
    end
    @screen.choice = 0
    @screen.run(:home)
    2.times { @hub.tick }
    assert @hub.messenger?
    assert notice.revoked
    assert_empty @hub.connection_problems
    assert_empty @screen.questions
    assert_nil @hub.notification_target(notice.options[:action], notice)
  end

  def test_browser_verification_keeps_keys_and_cancelling_the_modal_does_not_silence_it
    messenger_error(:browser_required)
    @screen.run(:inbox)
    assert_match(/Meta.*Facebook/, @screen.menus.first.first)
    assert_equal [:inbox], @screen.actions
    @screen.choice = 0
    @screen.run(:home)
    assert_empty @screen.questions
    assert_equal [:inbox, :connect_messenger], @screen.actions
    assert_equal 1, @hub.connection_problems.size
  end

  def test_manual_resume_replaces_verification_with_expiry_and_stops_retries
    messenger_error(:browser_required)
    original_notice = @host.notices.first
    old_target = @hub.connection_problems.first
    storage = { Messenger.profile => "test-owner" }
    @hub.define_singleton_method(:new_messenger_client) do
      Messenger.new(MessengerResumeTest::Pipe.new(storage, :expired), diagnostics)
    end
    screen = View.new(@host)
    screen.define_singleton_method(:alert) { |text| @last_notice = text }
    screen.define_singleton_method(:choose_index) { |*, **| 0 }
    login = MessengerLoginTest::Login.new(@hub, screen)
    login.confirmations << true
    MessengerLogin.define_singleton_method(:new) { |*| login }
    begin
      screen.run(old_target)
    ensure
      MessengerLogin.singleton_class.send(:remove_method, :new)
    end
    assert original_notice.revoked
    refute @hub.current_problem?(old_target)
    assert_equal :expired, @hub.connection_problems.first.reason
    assert_equal 2, @host.notices.size
    assert_match(/wygasła/, @host.notices.last.body)
    assert @hub.send(:connection_blocked?, "messenger")
  end

  def test_first_sign_in_rejection_does_not_report_loss_of_an_existing_session
    client = Messenger.new(MessengerResumeTest::Pipe.new({}, nil), @hub.diagnostics)
    assert_raises(Failure) do
      @hub.connect_messenger(client) { raise Failure.new(:credentials) }
    end
    assert_empty @host.notices
    assert_empty @hub.connection_problems
  end

  def test_telegram_chat_permission_denial_does_not_log_out_the_session
    client = Object.new
    client.define_singleton_method(:snapshot) { |*, **| raise Communicator::Failure.new(:denied) }
    token = EltenAPI::Tasks::CancellationToken.new
    sources = Connections.new(telegram: client)
    error = assert_raises(Failure) { sources.snapshot(["telegram"], 20, token) }
    assert_equal :td_chats, error.reason
    client.define_singleton_method(:snapshot) { |*, **| raise Communicator::Failure.new(:expired) }
    error = assert_raises(Failure) { sources.snapshot(["telegram"], 20, token) }
    assert_equal :expired, error.reason
  end

  def test_one_missing_beeper_account_is_reported_without_disabling_another_with_the_same_name
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    api = FixtureAPI.new
    second = api.data["accounts"].first.merge("accountID" => "other-owner")
    api.data["accounts"] << second
    api.data["chats?accountIDs=other-owner&limit=40"] = { "items" => [api.chat.merge("accountID" => "other-owner")] }
    @hub.connect(Beeper.new(api))
    both = @hub.inbox.visible
    assert_equal 2, both.size
    assert_equal 1, both.map { |chat| chat.account.name }.uniq.size
    second["status"] = "disconnected"
    @hub.refresh
    assert @hub.beeper?
    assert_nil @hub.connection_failure("messenger")
    assert_equal ["id"], @hub.inbox.visible.map { |chat| chat.account.id }
    assert_includes @hub.new_chat_networks, "messenger"
    problem = @hub.connection_problems.fetch(0)
    assert_equal :account, problem.mode
    assert_equal ["other-owner"], problem.missing_ids
    assert_match(/Część kont/, @screen.service_status("messenger"))
    assert_match(/Część kont/, @screen.connection_summary)
    notice = @host.notices.fetch(0)
    refute_includes notice.body, "other-owner"
    refute_includes notice.body, "Test"
    @hub.refresh
    assert_same problem, @hub.connection_problems.first
    assert_equal 1, @host.notices.size
    second["status"] = "backfilling"
    @hub.refresh
    assert_empty @hub.connection_problems
    assert notice.revoked
    assert_equal 2, @hub.inbox.visible.size
    refute_includes @hub.diagnostics.report, "other-owner"
  end

  def test_delayed_refresh_cannot_replace_the_actual_reason_for_a_missing_beeper_account
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    api = FixtureAPI.new
    @hub.connect(Beeper.new(api))
    @hub.send(:apply, Snapshot.new([], [["messenger", :busy]], false), fresh: true)
    @now += 40
    accounts = api.data["accounts"]
    previous = accounts.first
    accounts.clear
    @hub.refresh
    @now += 40
    @hub.send(:check_connection_delays)
    @hub.refresh
    assert_equal 1, @host.notices.size
    assert_equal :account, @hub.connection_problems.first.mode
    accounts << previous
    @hub.refresh
    assert @host.notices.first.revoked
    assert_empty @hub.connection_problems
  end

  def test_rejected_direct_session_does_not_retry_after_module_toggle_route_change_or_restart
    messenger_error(:expired)
    attempts = 0
    limit_retries = proc do
      @hub.define_singleton_method(:saved_messenger?) { true }
      @hub.define_singleton_method(:new_messenger_client) { attempts += 1; raise "unexpected attempt" }
    end
    limit_retries.call
    @hub.configure(["whatsapp"], false, false)
    assert_empty @hub.connection_problems
    @hub.configure(["messenger"], false, false)
    2.times { @hub.tick }
    assert_equal :expired, @hub.connection_failure("messenger")
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(FixtureAPI.new))
    assert_nil @hub.connection_failure("messenger")
    @hub.disconnect
    open_profile
    limit_retries.call
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    2.times { @hub.tick }
    assert_equal :expired, @hub.connection_failure("messenger")
    assert_equal 0, attempts
    storage = { Messenger.profile => "test-owner" }
    client = Messenger.new(MessengerResumeTest::Pipe.new(storage, nil), @hub.diagnostics)
    assert @hub.connect_messenger(client)
    assert_nil @hub.connection_failure("messenger")
    @hub.disconnect
    open_profile
    refute @hub.send(:connection_blocked?, "messenger")
  end

  def test_blocked_whatsapp_session_is_local_to_the_elten_profile_and_reset_by_key_removal
    original = Session.method(:name)
    whatsapp
    @hub.detach("whatsapp", :expired)
    @hub.configure([], false, false)
    Session.define_singleton_method(:name) { "different" }
    @hub.check_session
    @hub.configure(["whatsapp"], false, false)
    refute @hub.send(:connection_blocked?, "whatsapp")
    Session.define_singleton_method(:name, original)
    @hub.check_session
    @hub.configure(["whatsapp"], false, false)
    assert @hub.send(:connection_blocked?, "whatsapp")
    cleaner = ConnectionRoutesTest::SessionCleaner.new
    @hub.define_singleton_method(:new_whatsapp_client) { cleaner }
    @hub.forget_whatsapp
    assert_equal WhatsApp.profile, cleaner.removed
    @hub.disconnect
    open_profile
    refute @hub.send(:connection_blocked?, "whatsapp")
  ensure
    Session.define_singleton_method(:name, original)
  end

  def test_late_click_after_route_change_is_harmless
    messenger_error(:expired)
    notice = @host.notices.fetch(0)
    @screen.choice = 0
    @screen.on_prompt = -> { @hub.configure(["whatsapp"], false, false) }
    @screen.run(:home)
    assert_empty @screen.actions
    assert_empty @screen.questions
    assert_nil @hub.notification_target(notice.options[:action], notice)
    assert notice.revoked
    assert_empty @hub.connection_problems
  end

  def test_manual_disconnect_and_short_outage_are_silent
    whatsapp
    @hub.detach("whatsapp")
    assert_empty @host.notices
    whatsapp
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(WhatsAppTest::Pipe.new, diagnostics) }
    @hub.detach("whatsapp", :offline)
    @now += 5
    2.times { @hub.tick }
    @now += 90
    @hub.tick
    assert @hub.whatsapp?
    assert_empty @host.notices
    assert_empty @hub.connection_problems
  end

  def test_whatsapp_permanent_disconnects_are_not_all_logouts
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.define_singleton_method(:forget_whatsapp) { raise "not a logout" }
    @screen.choice = 0
    { wa_replaced: /przejęło/, wa_ban: /tymczasowo/, wa_refused: /odrzucił/, wa_outdated: /aktualizacja/ }.each do |reason, message|
      whatsapp
      reply = WhatsAppPipe.allocate.send(:failure_reply, { "error" => reason.to_s })
      assert_equal reason, reply
      @hub.send(:apply, Snapshot.new([], [["whatsapp", reply]], false), fresh: true)
      @now += 86_400
      @hub.tick
      refute @hub.resuming_whatsapp?
      refute @hub.whatsapp?
      assert_equal reason, @hub.connection_failure("whatsapp")
      assert_match message, @host.notices.last.body
      assert_match message, @screen.connection_error("whatsapp", reason)
      @screen.run(:home)
      assert_match message, @screen.menus.last.first
      assert_equal (reason == :wa_outdated ? :about : :pair_whatsapp), @screen.actions.last
      assert_empty @screen.questions
    end
    assert_equal 4, @host.notices.size
    assert @host.notices.take(3).all?(&:revoked)
  end

  def test_restore_refused_by_whatsapp_survives_restart_without_retry_or_reset
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    pipe = WhatsAppTest::Pipe.new
    pipe.define_singleton_method(:call) do |data, token, **options|
      raise Communicator::Failure.new(:wa_ban) if data["op"] == "status"
      super(data, token, **options)
    end
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(pipe, diagnostics) }
    2.times { @hub.tick }
    assert_equal :wa_ban, @hub.connection_failure("whatsapp")
    assert_match(/tymczasowo/, @host.notices.first.body)
    @hub.disconnect
    open_profile
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.define_singleton_method(:new_whatsapp_client) { raise "unexpected" }
    2.times { @hub.tick }
    assert_equal :wa_ban, @hub.connection_failure("whatsapp")
    refute @hub.resuming_whatsapp?
    assert_equal 1, @host.notices.size
    @screen.run(:home)
    assert_match(/tymczasowo/, @screen.menus.first.first)
  end

  def test_persistent_network_failure_is_reported_once_and_withdrawn_on_cancellation
    messenger_error(:offline)
    assert_empty @host.notices
    @now += 61
    4.times { @hub.tick }
    assert_equal 1, @host.notices.size
    assert_match(/nadal próbuje/, @host.notices.first.body)
    assert @hub.resuming_messenger?
    @hub.cancel_messenger_resume
    assert @host.notices.first.revoked
    assert_empty @hub.connection_problems
  end

  def test_telegram_and_beeper_have_separate_recovery_paths
    @hub.configure(%w[telegram messenger], false, false, routes: { "messenger" => "beeper" })
    @hub.send(:connection_stopped, "telegram", :expired)
    @hub.send(:connection_stopped, "messenger", :credentials)
    @screen.choice = 0
    @screen.run(:home)
    assert_equal [:connect_telegram, :connect], @screen.actions
    assert_match(/Telegram/, @screen.menus.first.first)
    assert_match(/Beeper Desktop/, @screen.menus.last.first)
    assert_empty @screen.questions
  end

  def test_explicit_widget_command_is_never_dispatched_twice
    messenger_error(:browser_required)
    @screen.choice = 0
    @screen.run(:connect_messenger, inbox_trigger: :widget)
    assert_empty @screen.menus
    assert_equal [:connect_messenger], @screen.actions
    @screen.run(:inbox, inbox_trigger: :widget)
    assert_equal 1, @screen.menus.size
  end

  def test_refresh_notice_and_action_are_revoked_as_soon_as_reconnection_starts
    messenger_error(:expired)
    other = @hub.connection_problems.first
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    [:busy, :service].each do |reason|
      whatsapp
      @hub.send(:apply, Snapshot.new([], [["whatsapp", reason]], false), fresh: true)
      @now += 61
      @hub.send(:check_connection_delays)
      notice = @host.notices.last
      assert_equal :refresh, @hub.connection_problems.last.mode
      @hub.detach("whatsapp", :offline)
      assert notice.revoked
      assert_nil @hub.notification_target(notice.options[:action], notice)
      assert @hub.waiting_to_resume?("whatsapp")
      assert_equal [other], @hub.connection_problems
      if reason == :busy
        @hub.cancel_whatsapp_resume
      else
        @now += 61
        @hub.send(:check_connection_delays)
        assert_equal :retrying, @hub.connection_problems.last.mode
        @hub.configure(%w[whatsapp messenger], false, false, wa_auto: false)
        assert @host.notices.last.revoked
      end
      @now += 3_600
      @hub.send(:check_connection_delays)
      refute @hub.resuming_whatsapp?
      assert_equal [other], @hub.connection_problems
    end
  end

  def test_prolonged_busy_snapshot_keeps_session_and_clears_after_recovery
    whatsapp
    failure = Snapshot.new([], [["whatsapp", :busy]], false)
    @hub.send(:apply, failure, fresh: true)
    @now += 59
    @hub.send(:check_connection_delays)
    assert_empty @host.notices
    @now += 1
    @hub.send(:check_connection_delays)
    assert @hub.whatsapp?
    assert_match(/odświeżyć/, @host.notices.first.body)
    @hub.refresh
    assert @host.notices.first.revoked
    assert_empty @hub.connection_problems
  end

  def test_muted_notification_still_has_action_and_delivery_error_still_has_modal
    EltenAPI::UI.muted = true
    @hub.send(:connection_stopped, "whatsapp", :offline)
    notice = @host.notices.fetch(0)
    assert notice.default_suppressed?
    assert_nil notice.options[:sound]
    assert @hub.notification_target(notice.options[:action], notice)
    @host.define_singleton_method(:notify_local) { |*, **| raise "failed" }
    @hub.send(:connection_stopped, "messenger", :expired)
    @screen.run(:home)
    assert_equal 2, @screen.menus.size
    assert_empty @screen.actions
  end
end
