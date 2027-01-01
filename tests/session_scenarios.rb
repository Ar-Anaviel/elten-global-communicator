class SessionScenariosTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "session-simulation"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.define_singleton_method(:saved_whatsapp?) { false }
    @view = View.new(@host)
    @screen = InboxView.new(@view, @host)
    @api = FixtureAPI.new
    @pipe = WhatsAppTest::Pipe.new
    @path = "chats?accountIDs=id&limit=40"
    @page = @api.data.fetch(@path)
    Form.steps = []
  end

  def connect
    @hub.configure(%w[whatsapp messenger], false, true, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    @hub.pair_whatsapp("12025550143", WhatsApp.new(@pipe, @hub.diagnostics)) { true }
    @chat = @hub.inbox.chats.values.find { |c| c.account.network == "messenger" }
    @wa = @hub.inbox.chats.values.find { |c| c.account.network == "whatsapp" }
  end

  def test_hidden_chats_menu_opens_the_selected_service_and_switches_without_mixing_threads
    @page["items"] << @api.chat.merge("id" => "other", "title" => "Biuro")
    connect
    @hub.remove(@wa)
    @hub.remove(@chat)
    visible = @hub.inbox.visible.fetch(0)
    @hub.inbox.selection = :more
    menu = TestMenu.new
    @screen.context_menu(menu, visible.key) { |choice| @view.dispatch(choice) }
    assert_equal ["Ukryte rozmowy"], menu.options.keys.grep(/^Ukryte rozmowy/)
    assert_empty menu.options.keys.grep(/^Przywróć rozmowę/)
    assert_same menu.options.fetch("Ukryj rozmowę w EGK"), menu.shortcuts.fetch("h")
    Form.steps = [
      proc do |form|
        list, change = form.fields
        assert_equal "Ukryte rozmowy. Messenger", list.header
        assert_equal [@chat.key], list.keys
        list.options_menu.shortcuts.fetch("h").call
        assert_empty list.options
        assert @hub.inbox.hidden?(@wa.key)
        refute @hub.inbox.hidden?(@chat.key)
        refute form.instance_variable_get(:@resumed)
        assert_equal "Zmień komunikator", change.header
        change.press
      end,
      proc do |form|
        list = form.fields.first
        list.index = list.options.index("WhatsApp")
        form.enter
      end,
      proc do |form|
        list = form.fields.first
        assert_equal "Ukryte rozmowy. WhatsApp", list.header
        assert_equal [@wa.key], list.keys
        list.options_menu.choose(/^Przywróć rozmowę w EGK$/)
        assert_empty list.options
        refute form.instance_variable_get(:@resumed)
        form.cancel_button.press
      end
    ]
    menu.options.fetch("Ukryte rozmowy").call
    assert_empty Form.steps
    assert_equal 3, @hub.inbox.visible.size
    assert_empty @api.requests.filter_map(&:last)
    refute @pipe.requests.any? { |request| %w[read send mute].include?(request["op"]) }
  end

  def test_mixed_inbox_polls_direct_modules_without_reloading_beeper_accounts
    clock = 100
    @hub.define_singleton_method(:monotonic) { clock }
    @page["hasMore"] = true
    connect
    @hub.save_draft(@chat.key, "Zapisany szkic")
    @api.requests.clear
    @pipe.requests.clear
    @pipe.preview = "incoming"
    @pipe.unread = 2
    clock += 3
    2.times { @hub.tick }
    assert @pipe.requests.any? { |request| request["op"] == "snapshot" }
    assert_equal 2, @hub.inbox.chats.fetch(@wa.key).unread
    assert_equal @chat, @hub.inbox.chats.fetch(@chat.key)
    assert_equal "Zapisany szkic", @hub.drafts[@chat.key]
    assert @hub.inbox.more?
    assert_empty @api.requests
    clock += 27
    2.times { @hub.tick }
    assert_equal 1, @api.requests.count { |path, _| path == "accounts" }
    @hub.refresh
    assert_equal 2, @api.requests.count { |path, _| path == "accounts" }
  end

  def test_unrelated_logout_keeps_editor_and_its_draft
    connect
    Form.steps = [proc do |form|
      editor = form.fields[1]
      editor.set_text("Szkic po przerwie")
      @hub.detach("beeper", :offline)
      form.timer.call
      refute form.instance_variable_get(:@resumed), "Unrelated failure closed WhatsApp"
      assert_equal "Szkic po przerwie", editor.text
      form.cancel_button.press
    end]
    ThreadView.new(@hub, @view, @wa).run
    assert_equal "Szkic po przerwie", @hub.drafts[@wa.key]
  end

  def test_profile_switch_closes_editor_and_discards_draft
    connect
    Form.steps = [proc do |form|
      form.fields[1].set_text("discard on user change")
      Session.token = "other"
      form.timer.call
      assert form.instance_variable_get(:@resumed)
    end]
    ThreadView.new(@hub, @view, @wa).run
    assert_empty @hub.drafts
    assert_empty @hub.inbox.chats
  end

  def test_profile_change_clears_all_state_even_if_the_first_client_fails_to_close
    connect
    @hub.save_draft(@wa.key, "private draft")
    @pipe.preview = "new-message"
    @hub.refresh
    notice = @host.notices.last
    refute_nil notice
    old_log = @hub.diagnostics
    @pipe.define_singleton_method(:close) { raise "private close details" }
    Session.token = "new-session"
    @hub.check_session
    assert @api.closed
    refute @hub.ready?
    assert_empty @hub.drafts
    assert_empty @hub.inbox.chats
    assert notice.revoked
    assert_nil @hub.notification_target(notice.options[:action], notice)
    assert_equal :connection_cleanup_failed, old_log.entries.last.result
    assert_match(/module=whatsapp .*stage=session result=connection_cleanup_failed .*exception=RuntimeError/, old_log.entries.last.line)
    refute_includes old_log.entries.last.line, "private close details"
    assert_empty old_log.report
    refute_same old_log, @hub.diagnostics
    assert_equal [:changed], @hub.diagnostics.entries.map(&:result)
  end

  def test_detach_keeps_unrelated_client_and_its_draft_after_a_cleanup_error
    connect
    @hub.save_draft(@wa.key, "remove")
    @hub.save_draft(@chat.key, "keep")
    @pipe.define_singleton_method(:close) { raise "private close details" }
    @hub.detach("whatsapp")
    refute @hub.connected_network?("whatsapp")
    assert @hub.connected_network?("messenger")
    assert_equal({ @chat.key => "keep" }, @hub.drafts)
    refute @hub.inbox.chats.key?(@wa.key)
    refute_includes @hub.diagnostics.report, "private close details"
  end

  def test_disabling_a_module_revokes_access_even_if_its_client_fails_to_close
    connect
    @pipe.define_singleton_method(:close) { raise "private close details" }
    @hub.configure(["messenger"], false, true)
    refute @hub.connected_network?("whatsapp")
    assert @hub.connected_network?("messenger")
    assert_equal :connection_cleanup_failed, @hub.diagnostics.entries.last.result
    @pipe.requests.clear
    assert_raises(Failure) { @hub.send_text(@wa, "blocked") }
    assert_empty @pipe.requests
  end

  def test_profile_read_error_starts_with_disabled_modules_and_new_diagnostics
    connect
    previous_name = Session.method(:name)
    original = @host.method(:read_json)
    @host.define_singleton_method(:read_json) do |name, default:|
      raise IOError, "private storage details" if name.start_with?("settings-")
      original.call(name, default: default)
    end
    Session.define_singleton_method(:name) { "new-owner" }
    @hub.check_session
    assert_empty @hub.configured
    assert_empty @hub.notifying
    assert_empty @hub.inbox.chats
    assert_equal ConnectionRoutes::DEFAULT_ROUTES, @hub.routes
    assert_equal %i[storage changed], @hub.diagnostics.entries.map(&:result)
    refute_includes @hub.diagnostics.report, "private storage details"
  ensure
    Session.define_singleton_method(:name, previous_name)
  end

  def test_login_surfaces_only_the_safe_error_even_on_cleanup_failure
    @hub.configure(["whatsapp"], false, true)
    client = WhatsApp.new(@pipe, @hub.diagnostics)
    @pipe.define_singleton_method(:call) { |*, **| raise "private login details" }
    @pipe.define_singleton_method(:close) { raise "private close details" }
    error = assert_raises(Failure) { @hub.pair_whatsapp("12025550143", client) { flunk } }
    assert_equal :service, error.reason
    assert_nil error.cause
    refute_match(/private (login|close) details/, @hub.diagnostics.report)
    assert_equal :connection_cleanup_failed, @hub.diagnostics.entries.last.result
    refute @hub.ready?
  end

  def test_pairing_code_is_cleared_even_if_the_profile_changes_before_the_result_is_delivered
    @hub.configure(["whatsapp"], false, true)
    client = WhatsApp.new(@pipe, @hub.diagnostics)
    code = +"TEST1234"
    client.define_singleton_method(:request_code) do |*, **|
      Session.token = "new-session"
      code
    end
    assert_raises(Failure) { @hub.pair_whatsapp("12025550143", client) { flunk } }
    assert_empty code
    refute @hub.ready?
    assert @pipe.closed
  end

  def test_changed_audience_drops_private_drafts_and_never_uses_stale_send_permission
    connect
    @hub.save_draft(@wa.key, "private draft")
    @pipe.summary = { "group" => true }
    @hub.refresh
    current = @hub.inbox.chats.fetch(@wa.key)
    assert current.group
    refute @hub.drafts.key?(@wa.key)
    @pipe.requests.clear
    assert_equal :unavailable, assert_raises(Failure) { @hub.send_text(@wa, "private") }.reason
    @hub.inbox.chats[@wa.key] = current.with(readonly: true)
    assert_equal :readonly, assert_raises(Failure) { @hub.send_text(current, "group") }.reason
    assert_empty @pipe.requests
    @hub.inbox.chats[@wa.key] = current
    @hub.send_text(current, "ok")
    assert_equal ["ok"], @pipe.requests.filter_map { |request| request["text"] }
  end

  def test_transient_error_does_not_destroy_draft
    connect
    @hub.save_draft(@chat.key, "not sent")
    @api.data[@path] = Failure.new(:busy)
    2.times { @hub.refresh }
    assert_equal :busy, @hub.connection_failure("messenger")
    refute @hub.inbox.chats.key?(@chat.key)
    @api.data[@path] = @page
    @hub.refresh
    assert_equal "not sent", @hub.drafts[@chat.key]
    assert_includes @screen.entries.fetch(@chat.key), "Szkic"
  end

  def test_transient_error_never_transfers_draft_to_changed_recipient
    connect
    @hub.save_draft(@chat.key, "private")
    @api.data[@path] = Failure.new(:busy)
    @hub.refresh
    @page["items"][0]["title"] = "Another person"
    @api.data[@path] = @page
    @hub.refresh
    refute @hub.drafts.key?(@chat.key)
    assert_empty @api.requests.filter_map(&:last)
  end

  def test_reused_thread_key_cannot_inherit_personal_marks
    connect
    key = @chat.key
    box = @hub.inbox
    box.pin(key, true)
    box.bookmark(key, "m1", true)
    box.change_list(:favourites, [key], true)
    @hub.remove(@chat)
    @api.data["accounts"].first["user"]["fullName"] = "Other"
    @hub.refresh
    refute box.pinned?(key)
    refute box.bookmarked?(key)
    refute box.hidden?(key)
    refute box.lists.include?(:favourites, key)
  end

  def test_no_notification_for_own_new_message_with_older_unread
    connect
    preview = @page["items"][0]["preview"]
    preview.merge!("id" => "out", "isSender" => true)
    @hub.refresh
    assert_empty @host.notices
    preview.merge!("id" => "in", "isSender" => false)
    2.times { @hub.refresh }
    assert_equal 1, @host.notices.size
  end

  def test_multiple_failures_keep_distinct_reasons_after_last_disconnect
    owner = Session.method(:name)
    connect
    @hub.detach("whatsapp", :expired)
    @hub.detach("beeper", :offline)
    assert_equal :expired, @hub.connection_failure("whatsapp")
    assert_equal :offline, @hub.connection_failure("messenger")
    Session.token = "other"
    # Renewing the same Elten profile must keep a missed connection alert.
    @hub.check_session
    assert_equal :expired, @hub.connection_failure("whatsapp")
    assert_equal :offline, @hub.connection_failure("messenger")
    Session.define_singleton_method(:name) { "another-owner" }
    @hub.check_session
    assert_nil @hub.connection_failure("whatsapp")
    assert_nil @hub.connection_failure("messenger")
    assert_empty @hub.connection_problems
  ensure
    Session.define_singleton_method(:name, owner)
  end

  def fail_background_poll(error)
    @hub.instance_variable_set(:@next_poll, 0)
    @hub.tick
    task = @hub.instance_variable_get(:@poll)
    refute_nil task
    task.define_singleton_method(:take) { Struct.new(:error).new(error) }
    @hub.tick
  end

  def test_timeout_of_the_entire_poll_does_not_close_a_working_editor
    connect
    @hub.save_draft(@chat.key, "Pierwszy szkic")
    Form.steps = [proc do |form|
      editor = form.fields[1]
      editor.set_text("Drugi szkic")
      [EltenAPI::Tasks::TimedOut.new, Failure.new(:busy), Failure.new(:service)].each do |error|
        fail_background_poll(error)
        form.timer.call
        refute form.instance_variable_get(:@resumed)
        refute @api.closed
        refute @pipe.closed
        assert_equal "Pierwszy szkic", @hub.drafts[@chat.key]
        assert_equal "Drugi szkic", editor.text
        assert_equal %w[messenger whatsapp], @hub.inbox.errors.map(&:first).sort
        assert_equal 2, @screen.entries.keys.grep(Array).count { |key| key.first == :error }
        refute_match(/Wznów|Sparuj/, @screen.entries.values.join)
      end
      @hub.instance_variable_set(:@next_poll, 0)
      2.times { @hub.tick }
      assert_empty @hub.inbox.errors
      form.cancel_button.press
    end]
    ThreadView.new(@hub, @view, @wa).run
    assert_equal "Drugi szkic", @hub.drafts[@wa.key]
    assert_empty @api.requests.filter_map(&:last)
    refute @pipe.requests.any? { |request| request["op"] == "send" }
  end

  def test_poll_has_an_independent_trace_for_its_timeout_and_recovery
    connect
    log = @hub.diagnostics
    log.level = "DEBUG"
    log.action(:message_edit, network: :whatsapp) do
      fail_background_poll(EltenAPI::Tasks::TimedOut.new)
      trace = log.last_problem.join("\n")
      assert_includes trace, "stage=poll result=start"
      assert_includes trace, "result=timeout point=poll_result retry=true delay_ms=10000"
      refute_includes trace, "action=message_edit"
      assert_equal :action, Diagnostics.current.stage
    end
    @hub.instance_variable_set(:@next_poll, 0)
    2.times { @hub.tick }
    report = log.report
    %w[messenger whatsapp].each do |network|
      assert_match(/module=#{network} .*result=ok point=poll_result phase=apply restored=true/, report)
    end
  ensure
    @hub.disconnect
  end

  def test_expired_accounts_do_not_keep_an_editor_or_personal_state
    connect
    @hub.save_draft(@chat.key, "Pierwszy szkic")
    fail_background_poll(Failure.new(:expired))
    refute @hub.ready?
    assert @api.closed
    assert @pipe.closed
    assert_empty @hub.drafts
    assert_empty @hub.inbox.chats
  end

  def test_transient_error_while_typing_recovers_draft_after_refresh
    connect
    Form.steps = [proc do |form|
      form.fields[1].set_text("draft in editor")
      @api.data[@path] = Failure.new(:timeout)
      @hub.refresh
      form.timer.call
    end]
    ThreadView.new(@hub, @view, @chat).run
    @api.data[@path] = @page
    @hub.refresh
    assert_equal "draft in editor", @hub.drafts[@chat.key]
  end

  def test_only_one_success_notice_after_send
    Communicator::FixtureClient.connect(@hub)
    chat = @hub.inbox.visible.first
    thread = ThreadView.new(@hub, @view, chat)
    spoken = []
    thread.define_singleton_method(:alert) { |text| spoken << text }
    Form.steps = [proc do |form|
      form.fields[1].set_text("Próba")
      form.fields[1].trigger(:select)
      form.cancel_button.press
    end]
    thread.run
    assert_equal 1, spoken.size, spoken.inspect
    refute_match(/Odświeżono/, spoken.first)
  end
end
