class ConnectionRoutesTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "session1"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @api = FixtureAPI.new
    @hub.define_singleton_method(:saved_whatsapp?) { false }
    Form.steps = []
  end

  def test_diagnostic_menu_logs_the_actual_outcome_with_the_probes_trace
    @hub.check_session
    log = @hub.diagnostics
    messages = []
    @view.define_singleton_method(:alert) { |text| messages << text }
    scenarios = { bridge_test: [:check_whatsapp, :whatsapp, :ok], td_test: [:check_telegram, :telegram, :binary],
      messenger_test: [:check_messenger, :messenger, :ok], environment: [:check_environment, :beeper, :listener],
      probe: [:probe, :beeper, :offline] }
    scenarios.each do |key, (method, network, outcome)|
      choices = [@view.diagnostic_options.keys.index(key), -1]
      @view.define_singleton_method(:choose_index) { |*, **| choices.shift }
      @hub.define_singleton_method(method) do
        log.detail(:auth_state, outcome)
        raise Failure.new(outcome) unless outcome == :ok
        true
      end
      @view.dispatch(:diagnostics)
      start = log.report.lines.find { |line| line.include?("result=start action=#{key} ") }
      assert_includes start, "module=#{network} "
      assert_includes start, "trigger=select"
      rows = log.operation(start[/ op=(\S+)/, 1])
      assert_equal %W[start #{outcome} #{outcome}], rows.map { |line| line[/ result=(\w+)/, 1] }
      assert_includes rows.last, "exception=Communicator::Failure" unless outcome == :ok
      assert_match(/Test lokalny nie powiódł/, messages.last) if key == :environment
    end
    assert_equal scenarios.size, messages.size
  end

  def test_settings_apply_reports_a_redraw_without_launching_a_login
    @hub.configure([], false, false)
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      form.fields[1].toggle
      form.fields[2].index = 1
      form.fields[2].trigger(:move)
      form.fields[-3].press
    end, proc { |form| form.cancel_button.press }]
    ModuleSettings.new(@host, @view).run
    assert_includes @hub.diagnostics.report, "result=completed point=settings_form action=redraw"
  end

  def test_local_session_missing_is_not_a_network_failure
    @hub.configure(["whatsapp"], false, false)
    assert_match(/WhatsApp.*Brak zapisanej sesji.*Sparuj/, @view.connection_status)
    assert_equal :pair_whatsapp, InboxView.new(@view, @host).entries.keys.first
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    assert_match(/Wznów/, @view.connection_status)
    @hub.send(:record_failure, ["whatsapp"], :offline)
    assert_match(/WhatsApp nie odpowiada/, @view.connection_status)
    @hub.send(:record_failure, ["whatsapp"], :expired)
    assert_match(/wygasła.*usunięcia kluczy i lokalnej historii.*ustawieniach WhatsAppa/, @view.connection_status)
    assert_equal :settings, @view.connection_actions.keys.first
  end

  def test_brief_headers_keep_recovery_details_out_of_navigation
    @hub.configure(["whatsapp"], false, false)
    assert_equal "WhatsApp. Brak zapisanej sesji", @view.connection_summary
    @hub.send(:record_failure, ["whatsapp"], :wa_pair_offline)
    assert_match(/Brak zapisanej sesji/, @view.connection_summary)
    refute_match(/Połączone urządzenia/, @view.connection_summary)
    assert_match(/Połączone urządzenia/, @view.connection_status)
    assert_equal 1, @view.connection_actions[:pair_whatsapp].scan(/Sparuj/).size
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.send(:record_failure, ["whatsapp"], :expired)
    assert_equal "WhatsApp. Sesja wygasła", @view.connection_summary
    assert_equal [:settings], @view.connection_actions.keys
    @hub.configure(NETWORKS.keys, false, false, routes: NETWORKS.keys.to_h { |key| [key, "beeper"] })
    @hub.send(:record_failure, NETWORKS.keys, :offline)
    assert_equal 1, @view.connection_summary.scan(/Beeper/).size
    NETWORKS.values.each { |name| assert_includes @view.connection_summary, name }
  end

  def test_interrupted_draft_survives_a_missing_beeper_account_but_not_manual_disconnect
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    first = @hub.inbox.visible.first
    second = first.with(account: first.account.with(id: "second"))
    full = Snapshot.new([first, second], [], false)
    partial = Snapshot.new([second], [], false, [], [first.account])
    @hub.send(:apply, full)
    @hub.save_draft(first.key, "One")
    @hub.save_draft(second.key, "Two")
    @hub.send(:apply, partial)
    @hub.send(:apply, Snapshot.new([second], [], false))
    assert_equal({ second.key => "Two" }, @hub.drafts)
    @hub.send(:apply, full)
    assert_equal({ first.key => "One", second.key => "Two" }, @hub.drafts)
    @hub.send(:apply, partial)
    @hub.detach("beeper")
    assert_empty @hub.draft_networks
  end

  def test_interrupted_draft_restoration_requires_the_same_group_and_account
    @hub.configure(["whatsapp"], false, false)
    original = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp(nil, WhatsApp.new(original, @hub.diagnostics), restore: true)
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "Not for a group")
    @hub.detach("whatsapp", :offline)
    assert_equal ["whatsapp"], @hub.draft_networks
    replacement = WhatsAppTest::Pipe.new
    replacement.summary = { "group" => true }
    @hub.pair_whatsapp(nil, WhatsApp.new(replacement, @hub.diagnostics), restore: true)
    assert_empty @hub.draft_networks
    @hub.save_draft(chat.key, "Not for a different account")
    @hub.detach("whatsapp", :offline)
    another = WhatsAppTest::Pipe.new
    another.account = "other"
    @hub.pair_whatsapp(nil, WhatsApp.new(another, @hub.diagnostics), restore: true)
    assert_empty @hub.draft_networks
  end

  def test_interrupted_draft_prompts_before_disabling_an_offline_module
    @hub.configure(["whatsapp"], false, false)
    @hub.pair_whatsapp(nil, WhatsApp.new(WhatsAppTest::Pipe.new, @hub.diagnostics), restore: true)
    @hub.save_draft(@hub.inbox.visible.first.key, "Test")
    @hub.detach("whatsapp", :offline)
    prompts = []
    settings = ModuleSettings.new(@host, @view)
    settings.define_singleton_method(:confirm) { |message| prompts << message; false }
    form = settings.send(:build_form)
    category = form.fields.first
    category.index = category.options.index("WhatsApp")
    category.trigger(:move)
    form.fields[1].toggle
    refute settings.send(:save)
    assert_equal 1, prompts.size
    assert_equal ["whatsapp"], @hub.draft_networks
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "beeper" })
    assert_empty @hub.draft_networks
  end

  def test_change_route_preserves_other_connections_not_drafts_from_old_route
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    messenger = @hub.inbox.visible.first
    @hub.save_draft(messenger.key, "keep")
    pipe = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics)) { true }
    wa = @hub.inbox.visible.find { |chat| chat.account.network == "whatsapp" }
    @hub.save_draft(wa.key, "remove")
    @hub.configure(@hub.configured, false, false, routes: { "whatsapp" => "beeper" })
    assert pipe.closed
    refute @api.closed
    refute @hub.whatsapp?
    assert_equal [messenger], @hub.inbox.visible
    assert_equal({ messenger.key => "keep" }, @hub.drafts)
    assert_equal ["whatsapp"], @hub.pending_beeper
    assert @view.connection_actions.key?(:extend_beeper)
    refute @hub.connected_network?("whatsapp")
    assert_raises(Failure) { @hub.pair_whatsapp(nil, nil, restore: true) }
    assert_equal "beeper", Hub.new(@host).routes["whatsapp"]
    @hub.extend_beeper
    assert @hub.pending_beeper.empty?
    assert_match(/WhatsApp.*lokalnego konta/, @view.connection_status)
    @hub.configure(@hub.configured, false, false, routes: { "whatsapp" => "direct" })
    assert_nil @hub.connection_failure("whatsapp")
    assert_equal ["messenger"], @hub.beeper_networks
    assert_equal "keep", @hub.drafts[messenger.key]
  end

  def test_extending_and_narrowing_shared_beeper_routes_preserves_the_other_read
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    beeper = Beeper.new(@api)
    @hub.connect(beeper)
    chat = @hub.inbox.visible.first
    item = @hub.history(chat).items.first.with(unread: true)
    calls = []
    beeper.define_singleton_method(:read_message) do |thread, message, _token, through:|
      calls << [thread.account.network, message.id, through]
      0
    end
    results = []
    @hub.visit_message(chat, item) { |ok| results << ok }
    @hub.configure(%w[messenger whatsapp], false, false, routes: { "whatsapp" => "beeper" })
    @api.data["accounts"] << @api.data["accounts"].first.merge("accountID" => "wa", "network" => "WhatsApp",
      "bridge" => { "provider" => "local", "type" => "whatsapp" })
    @api.data["chats?accountIDs=wa&limit=40"] = { "items" => [@api.chat.merge("accountID" => "wa", "id" => "other")] }
    @hub.extend_beeper
    wa = @hub.inbox.visible.find { |entry| entry.account.network == "whatsapp" }
    assert_same beeper, @hub.thread_source(wa.key)
    @hub.visit_message(wa, item) { flunk }
    @hub.configure(@hub.configured, false, false, routes: { "whatsapp" => "direct" })
    @hub.tick
    assert_same beeper, @hub.thread_source(chat.key)
    assert_equal [true], results
    assert_equal [["messenger", item.id, [item.id]]], calls
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    @hub.configure(NETWORKS.keys, false, false)
    @hub.refresh
    assert_includes @hub.diagnostics.report, "point=read_sync"
  end

  def test_direct_and_beeper_never_fetch_the_same_network
    direct = Object.new
    routed = Connections.new(whatsapp: direct, telegram: direct, beeper: @api)
    assert_equal ["messenger"], routed.via_beeper
    assert_same direct, routed.for_network("whatsapp")
    separate = Connections.new(beeper: @api, via_beeper: ["whatsapp"])
    assert_same @api, separate.for_network("whatsapp")
    assert_nil separate.for_network("telegram")
    @hub.configure(NETWORKS.keys, false, false, routes: { "telegram" => "beeper", "messenger" => "beeper" })
    assert_equal %w[telegram messenger], @hub.beeper_networks
    assert_raises(Failure) { @hub.connect_telegram }
    assert_match(/Beeper Desktop/, @view.connection_actions[:connect])
  end

  def test_direct_clients_can_be_added_in_any_order_without_changing_previous_routes
    clients = NETWORKS.keys.to_h { |key| [key, Object.new] }
    NETWORKS.keys.permutation.each do |order|
      sources = Connections.new(beeper: @api)
      order.each_with_index do |network, index|
        previous = sources
        sources = sources.with(network.to_sym => clients.fetch(network))
        assert_nil previous.direct_client(network)
        assert_same @api, previous.for_network(network)
        order.take(index + 1).each do |key|
          assert_same clients[key], sources.direct_client(key)
          assert_same clients[key], sources.for_network(key)
        end
        order.drop(index + 1).each { |key| assert_same @api, sources.for_network(key) }
        assert_nil sources.without(clients[network]).for_network(network)
      end
      assert_nil sources.direct_client("beeper")
      assert_same @api, sources.for_network("beeper")
    end
  end

  class SessionCleaner
    attr_reader :removed, :closed
    attr_writer :failure

    def forget(profile, token)
      token.raise_if_cancelled!
      raise Communicator::Failure.new(@failure) if @failure
      @removed = profile
    end

    def close = @closed = true
  end

  def test_forgetting_saved_keys_rechecks_profile_and_login_after_confirmation
    original = Session.method(:name)
    alerts = []
    @view.define_singleton_method(:alert) { |text| alerts << text }
    %w[messenger whatsapp].each do |key|
      @hub.configure([key], false, false)
      @hub.define_singleton_method("saved_#{key}?") { true }
      cleaner = SessionCleaner.new
      @hub.define_singleton_method("new_#{key}_client") { cleaner }
      action = :"forget_#{key}"
      @view.define_singleton_method(:confirm) do |_|
        Session.define_singleton_method(:name) { "other" }
        true
      end
      @view.dispatch(action)
      assert_nil cleaner.removed
      assert_match(/Stan połączenia/, alerts.last)
      Session.define_singleton_method(:name, original)
      @hub.check_session
      @view.define_singleton_method(:confirm) { |_| Session.token = "next-#{key}"; true }
      @view.dispatch(action)
      assert_nil cleaner.removed
      assert_match(/Stan połączenia/, alerts.last)
      @view.define_singleton_method(:confirm) { |_| true }
      @view.dispatch(action)
      assert_equal (key == "messenger" ? Messenger.profile : WhatsApp.profile), cleaner.removed
    end
  ensure
    Session.define_singleton_method(:name, original)
  end

  def test_forgetting_a_saved_session_refreshes_the_open_widget_only_on_success
    actions = { "messenger" => [Messenger.profile, :connect_messenger], "whatsapp" => [WhatsApp.profile, :pair_whatsapp] }
    actions.each do |key, (profile, action)|
      @hub.configure([key], true, false)
      cleaner = SessionCleaner.new
      @hub.define_singleton_method("saved_#{key}?") { !cleaner.removed }
      @hub.define_singleton_method("new_#{key}_client") { cleaner }
      @hub.send(:record_failure, [key], :expired)
      widget = InboxWidget.new(@view, @host)
      context = InboxWidgetTest::Context.new({}, nil)
      list = context.current_control = widget.control(context)
      assert_equal :settings, list.keys.first
      original = list.options.dup
      cleaner.failure = :storage
      assert_equal :storage, assert_raises(Failure) { @hub.public_send("forget_#{key}") }.reason
      assert cleaner.closed
      assert_nil cleaner.removed
      assert_equal :expired, @hub.connection_failure(key)
      assert_equal original, widget.control(context).options
      cleaner = SessionCleaner.new
      @hub.public_send("forget_#{key}")
      assert cleaner.closed
      assert_equal profile, cleaner.removed
      assert_nil @hub.connection_failure(key)
      assert_same list, widget.control(context)
      assert_equal action, list.keys.first
      refute_equal original, list.options
    end
  end

  def test_forgetting_a_session_rejects_an_active_owner_but_preserves_another_network
    chat = attach_messenger(%w[whatsapp messenger])
    cleaner = SessionCleaner.new
    @hub.define_singleton_method(:new_messenger_client) { raise "Active Messenger session" }
    @hub.define_singleton_method(:new_whatsapp_client) { cleaner }
    assert_equal :busy, assert_raises(Failure) { @hub.forget_messenger }.reason
    assert @hub.forget_whatsapp
    assert_equal WhatsApp.profile, cleaner.removed
    assert_same @messenger, @hub.thread_source(chat.key)
    assert_equal "draft", @hub.drafts[chat.key]
    refute @direct_api.closed
  end

  def test_forgetting_reports_incomplete_cache_cleanup_even_if_the_keys_were_removed
    attach_messenger(%w[whatsapp messenger])
    cleaner = SessionCleaner.new
    @hub.define_singleton_method(:new_whatsapp_client) { cleaner }
    cleared = []
    @hub.media_cache.define_singleton_method(:available?) { true }
    @hub.media_cache.define_singleton_method(:clear) { |network| cleared << network; false }
    assert_equal false, @hub.forget_whatsapp
    assert_equal ["whatsapp"], cleared
    assert_equal WhatsApp.profile, cleaner.removed
  end

  def test_forgetting_local_keys_preserves_the_beeper_route_and_its_error
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    beeper = Beeper.new(@api)
    @hub.connect(beeper)
    chat = @hub.inbox.visible.first
    @hub.send(:record_failure, ["messenger"], :offline)
    cleaner = SessionCleaner.new
    @hub.define_singleton_method(:new_messenger_client) { cleaner }
    @hub.forget_messenger
    assert_equal Messenger.profile, cleaner.removed
    assert_equal :offline, @hub.connection_failure("messenger")
    assert_same beeper, @hub.thread_source(chat.key)
    refute @api.closed
  end

  def attach_messenger(networks, routes: {})
    @hub.configure(networks, false, false, routes: routes.merge("messenger" => "direct"))
    @hub.define_singleton_method(:saved_messenger?) { false }
    @direct_api = FixtureAPI.new
    @messenger = Beeper.new(@direct_api)
    @messenger.define_singleton_method(:needs_pin) { false }
    page = @messenger.snapshot(["messenger"], 40, EltenAPI::Tasks::CancellationToken.new)
    @hub.send(:attach, Connections.new(messenger: @messenger), page, ["messenger"])
    chat = page.chats.first
    @hub.save_draft(chat.key, "draft")
    chat
  end

  def test_direct_messenger_is_never_mirrored_or_automatically_reassigned
    direct, via = Beeper.new(FixtureAPI.new), Beeper.new(@api)
    sources = Connections.new(messenger: direct, beeper: via)
    assert_same direct, sources.for_network("messenger")
    refute_includes sources.via_beeper, "messenger"
    result = sources.snapshot(["messenger"], 40, EltenAPI::Tasks::CancellationToken.new)
    assert_equal 1, result.chats.size
    assert_empty @api.requests
    assert_nil sources.without(direct).for_network("messenger")
    refute sources.without(via).empty?
    assert sources.without(via).without(direct).empty?
  end

  def test_direct_messenger_survives_whatsapp_pairing_telegram_login_and_other_detaches
    chat = attach_messenger(NETWORKS.keys)
    pipe = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics)) { true }
    api = TelegramTest::API.new
    api.define_singleton_method(:start) { |_| :td_ready }
    @hub.connect_telegram(api)
    @hub.refresh
    assert @hub.telegram?
    assert_equal %w[messenger whatsapp], @hub.inbox.visible.map { |c| c.account.network }.sort
    @hub.detach("whatsapp")
    @hub.detach("telegram")
    assert_same @messenger, @hub.thread_source(chat.key)
    assert_equal "draft", @hub.drafts[chat.key]
    refute @direct_api.closed
    assert pipe.closed
    assert api.closed
    @hub.detach("messenger")
    assert @direct_api.closed
    refute @hub.ready?
  end

  def test_messenger_survives_background_whatsapp_restore
    chat = attach_messenger(%w[whatsapp messenger])
    pipe = WhatsAppTest::Pipe.new
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(pipe, diagnostics) }
    2.times { @hub.tick }
    assert @hub.whatsapp?
    assert_same @messenger, @hub.thread_source(chat.key)
    assert_equal "draft", @hub.drafts[chat.key]
    refute @direct_api.closed
    @hub.disconnect
    assert @direct_api.closed
    assert pipe.closed
  end

  def test_direct_messenger_survives_beeper_connection_and_extension
    chat = attach_messenger(%w[telegram messenger], routes: { "telegram" => "beeper" })
    @api.data["accounts"].first["bridge"]["type"] = "telegram"
    @hub.connect(Beeper.new(@api))
    assert_same @messenger, @hub.thread_source(chat.key)
    @hub.configure(NETWORKS.keys, false, false, routes: { "whatsapp" => "beeper" })
    assert_equal ["whatsapp"], @hub.pending_beeper
    @hub.extend_beeper
    assert_same @messenger, @hub.thread_source(chat.key)
    assert_equal "draft", @hub.drafts[chat.key]
    @hub.configure(NETWORKS.keys, false, false, routes: { "messenger" => "beeper" })
    assert @direct_api.closed
    refute @api.closed
    assert_nil @hub.thread_source(chat.key)
    refute @hub.drafts.key?(chat.key)
    assert_equal ["messenger"], @hub.pending_beeper
  end

  def test_module_checkbox_changes_tab_order_and_preserves_pending_choices
    @hub.define_singleton_method(:saved_messenger?) { false }
    expected = { "whatsapp" => /Sparuj WhatsApp/, "telegram" => /Połącz Telegram przez TDLib/,
      "messenger" => /Połącz Messenger przez Messagix/ }
    Form.steps = [proc do |form|
      category = form.fields.first
      NETWORKS.each do |key, name|
        form.index = category
        category.index = category.options.index(name)
        category.trigger(:move)
        assert_same category, form.fields[form.index]
        form.enter
        assert_equal 1, form.index
        enabled = form.fields[form.index]
        assert_instance_of CheckBox, enabled
        assert_equal "Włącz #{name}", enabled.label
        refute enabled.checked
        assert_equal [enabled], form.fields[1...-3]
        enabled.toggle
        assert_same enabled, form.fields[form.index]
        route = form.fields[2]
        assert_equal "Sposób połączenia", route.header
        assert_equal 0, route.index
        assert_match expected.fetch(key), form.fields[3].label
        form.index = route
        [0, 1, 0].each do |index|
          route.index = index
          route.trigger(:move)
          assert_same route, form.fields[form.index]
          assert_instance_of Button, form.fields[3]
          assert_match(index.zero? ? expected.fetch(key) : /Połącz #{name} przez Beeper Desktop/, form.fields[3].label)
        end
        alerts = form.fields.find { |f| f.header == "Włącz powiadomienia" }
        alerts.toggle
        form.index = enabled
        enabled.toggle
        assert_same enabled, form.fields[form.index]
        assert_equal [enabled], form.fields[1...-3]
        enabled.toggle
        assert_same route, form.fields[2]
        assert_includes form.fields, alerts
        assert alerts.checked
        assert_empty @hub.configured
      end
      form.fields[-2].press
    end]
    @view.define_singleton_method(:dispatch) { |_| raise "Multiple modules must not start an arbitrary login" }
    ModuleSettings.new(@host, @view).run
    assert_equal NETWORKS.keys, @hub.configured
    assert_equal NETWORKS.keys, @hub.notifying
    assert_empty @hub.beeper_networks
  end

  def test_each_connect_button_saves_only_after_consent_and_dispatches_without_reopening
    @hub.define_singleton_method(:saved_messenger?) { false }
    actions = []
    @view.define_singleton_method(:dispatch) { |action| actions << action }
    { "messenger" => :connect_messenger, "telegram" => :connect_telegram,
      "whatsapp" => :pair_whatsapp, "beeper" => :connect }.each do |mode, action|
      @hub.configure([], false, false)
      network = mode == "beeper" ? "messenger" : mode
      name = NETWORKS.fetch(network)
      settings = ModuleSettings.new(@host, @view)
      answers = [false, true]
      prompts = []
      settings.define_singleton_method(:confirm) { |text| prompts << text; answers.shift }
      Form.steps = [proc do |form|
        category = form.fields.first
        category.index = category.options.index(name)
        category.trigger(:move)
        form.fields[1].toggle
        route = form.fields[2]
        route.index = mode == "beeper" ? 1 : 0
        route.trigger(:move)
        button = form.fields[3]
        form.index = button
        button.press
        assert_same button, form.fields[form.index]
        assert_empty @hub.configured
        assert_empty actions
        button.press
      end, proc do |form|
        assert_equal [action], actions
        assert_equal name, form.fields.first.options[form.fields.first.index]
        assert form.fields[1].checked
        form.cancel_button.press
      end]
      settings.run
      assert_equal [network], Hub.new(@host).configured
      assert_equal mode == "beeper" ? "beeper" : "direct", @hub.routes[network]
      assert_equal ["Zapisać zmiany i połączyć #{name}?"] * 2, prompts
      actions.clear
    end
  end

  def test_cancelling_a_collapsed_module_leaves_live_session_and_drafts_alone
    chat = attach_messenger(["messenger"])
    settings = ModuleSettings.new(@host, @view)
    prompts = []
    settings.define_singleton_method(:confirm) { |message| prompts << message; true }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      assert_equal "Rozłącz Messenger", form.fields[3].label
      form.fields[1].toggle
      assert_equal ["Włącz Messenger"], form.fields[1...-3].map(&:label)
      form.cancel_button.press
    end]
    settings.run
    assert_equal ["Porzucić niezapisane zmiany ustawień?"], prompts
    assert_equal ["messenger"], @hub.configured
    assert_same @messenger, @hub.thread_source(chat.key)
    assert_equal "draft", @hub.drafts[chat.key]
    refute @direct_api.closed
  end

  def test_disabling_whatsapp_warns_about_other_drafts_only_when_they_would_be_lost
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    messenger = @hub.inbox.visible.first
    @hub.save_draft(messenger.key, "draft")
    pipe = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics)) { true }
    prompts = []
    settings = ModuleSettings.new(@host, @view)
    settings.define_singleton_method(:confirm) { |message| prompts << message; false }
    form = settings.send(:build_form)
    category = form.fields.first
    %w[WhatsApp Messenger].each do |network|
      category.index = category.options.index(network)
      category.trigger(:move)
      form.fields[1].toggle
      refute settings.send(:save)
    end
    assert_match(/WhatsApp/, prompts.first)
    refute_match(/Messenger/, prompts.first)
    assert_match(/WhatsApp/, prompts.last)
    assert_match(/Messenger/, prompts.last)
    assert_equal "draft", @hub.drafts[messenger.key]
    refute pipe.closed
    refute @api.closed
  end

  def test_beeper_extension_follows_pending_checkbox_and_route_before_save
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    actions = []
    @view.define_singleton_method(:dispatch) { |action| actions << action }
    settings = ModuleSettings.new(@host, @view)
    settings.define_singleton_method(:confirm) { |_| true }
    Form.steps = [proc do |form|
      category = form.fields.first
      open_page = proc do |name|
        category.index = category.options.index(name)
        category.trigger(:move)
      end
      open_page.call("Telegram")
      form.fields[1].toggle
      route = form.fields[2]
      [1, 0, 1].each do |index|
        open_page.call("Telegram")
        route.index = index
        route.trigger(:move)
        open_page.call("Połączenia")
        assert_equal index == 1, form.fields.any? { |f| f.header.start_with?("Dodaj wybrane konta") }
      end
      assert_empty @hub.pending_beeper
      open_page.call("Telegram")
      form.fields[3].press
    end, proc { |form| form.cancel_button.press }]
    settings.run
    assert_equal [:extend_beeper], actions
    assert_equal ["telegram"], @hub.pending_beeper
    refute @api.closed
  end

  def test_messenger_default_migrates_only_unused_legacy_routes
    assert_equal "direct", @hub.routes.fetch("messenger")
    @host.state = { "enabled" => ["whatsapp"], "routes" => { "messenger" => "beeper", "whatsapp" => "beeper" } }
    unused = Hub.new(@host)
    assert_equal "direct", unused.routes.fetch("messenger")
    assert_equal ["whatsapp"], unused.beeper_networks
    assert_equal "beeper", @host.state.dig("routes", "messenger")
    @host.state["enabled"] = ["messenger"]
    assert_equal ["messenger"], Hub.new(@host).beeper_networks
    @host.state.delete("routes")
    assert_equal ["messenger"], Hub.new(@host).beeper_networks
    @host.state["routes"] = { "messenger" => "direct" }
    assert Hub.new(@host).direct?("messenger")
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.configure([], false, false)
    assert_equal "beeper", Hub.new(@host).routes.fetch("messenger")
  end

  def test_messenger_choice_and_action_keep_focus_when_whatsapp_resumes
    @hub.configure(%w[whatsapp messenger], false, false)
    @hub.define_singleton_method(:saved_messenger?) { false }
    pending = false
    @hub.define_singleton_method(:resuming_whatsapp?) { pending }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      form.enter
      assert_equal "Włącz Messenger", form.fields[form.index].header
      route = form.fields[2]
      form.index = route
      assert_equal 0, route.index
      assert_match(/Messagix/, route.options.first)
      route.index = 1
      route.trigger(:move)
      assert_same route, form.fields[form.index]
      assert_equal 1, route.index
      action = form.fields[3]
      assert_match(/Beeper Desktop/, action.header)
      form.index = action
      pending = true
      form.timer.call
      assert_same action, form.fields[form.index]
      assert_equal 1, route.index
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    assert_equal ["messenger"], Hub.new(@host).beeper_networks
  end

  def test_messenger_direct_route_explicitly_selected_and_saved
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.define_singleton_method(:saved_messenger?) { false }
    assert_equal "beeper", @hub.routes["messenger"]
    actions = []
    @view.define_singleton_method(:dispatch) { |action| actions << action }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      assert form.fields.any? { |field| field.header == "Połącz Messenger przez Beeper Desktop" }
      refute form.fields.any? { |field| field.header.start_with?("Wznawiaj") }
      route = form.fields.find { |field| field.header == "Sposób połączenia" }
      assert_equal 1, route.index
      route.index = 0
      route.trigger(:move)
      assert_equal "Połącz Messenger przez Messagix", form.fields[3].header
      auto = form.fields.find { |field| field.header.start_with?("Wznawiaj") }
      assert_instance_of CheckBox, auto
      assert_match(/Messengera.*starcie Eltena.*utracie połączenia/, auto.header)
      assert auto.checked
      auto.toggle
      refute form.fields.any? { |field| field.header.include?("WhatsApp") }
      refute form.fields.any? { |field| field.header == "Połącz Messenger przez Beeper Desktop" }
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    assert_empty actions
    reloaded = Hub.new(@host)
    assert_equal "direct", reloaded.routes["messenger"]
    refute reloaded.ms_auto
    assert reloaded.wa_auto
    assert_empty @hub.pending_beeper
    assert_match(/Messagix/, @view.connection_actions.fetch(:connect_messenger))
    @hub.define_singleton_method(:saved_messenger?) { true }
    assert_match(/Wznów/, @view.connection_actions.fetch(:connect_messenger))
    @hub.send(:record_failure, ["messenger"], :credentials)
    assert_match(/klucze/, @view.connection_status)
    refute_match(/Beeper/, @view.connection_status)
    assert_equal [:settings], @view.connection_actions.keys
  end

  def test_messenger_restore_pin_and_forget_are_mutually_exclusive
    attach_messenger(["messenger"])
    @hub.define_singleton_method(:saved_messenger?) { true }
    @hub.define_singleton_method(:messenger_needs_pin?) { true }
    [true, false].each do |connected|
      Form.steps = [proc do |form|
        category = form.fields.first
        category.index = category.options.index("Messenger")
        category.trigger(:move)
        assert_equal connected, form.fields.any? { |field| field.header.include?("PIN-u") }
        assert_equal !connected, form.fields.any? { |field| field.header.include?("Usuń klucze i historię Messengera") }
        form.cancel_button.press
      end]
      ModuleSettings.new(@host, @view).run
      @hub.detach("messenger") if connected
    end
  end

  def test_pending_messenger_resume_can_be_cancelled_without_deleting_the_session
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    @hub.define_singleton_method(:saved_messenger?) { true }
    pending = true
    @hub.define_singleton_method(:resuming_messenger?) { pending }
    actions = []
    @view.define_singleton_method(:dispatch) { |action| actions << action; pending = false }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      assert_equal "Anuluj wznawianie Messengera", form.fields[3].header
      refute form.fields.any? { |field| field.header.start_with?("Usuń klucze") }
      form.fields[3].press
    end, proc do |form|
      assert_match(/Wznów zapisane/, form.fields[3].header)
      assert form.fields.any? { |field| field.header.start_with?("Usuń klucze") }
      form.cancel_button.press
    end]
    ModuleSettings.new(@host, @view).run
    assert_equal [:cancel_ms_resume], actions
    assert @hub.ms_auto
  end

  def test_background_messenger_resume_preserves_pending_choices_and_focus
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    @hub.define_singleton_method(:saved_messenger?) { true }
    pending = waiting = connected = false
    @hub.define_singleton_method(:resuming_messenger?) { pending }
    @hub.define_singleton_method(:waiting_to_resume?) { |network| network == "messenger" && waiting }
    @hub.define_singleton_method(:messenger?) { connected }
    @hub.define_singleton_method(:messenger_needs_pin?) { false }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      auto = form.fields.find { |field| field.header.start_with?("Wznawiaj") }
      auto.toggle
      form.index = auto
      pending = true
      form.timer.call
      assert_match(/Anuluj wznawianie/, form.fields[3].header)
      assert_same auto, form.fields[form.index]
      cancel = form.fields[3]
      form.index = cancel
      waiting = true
      form.timer.call
      assert_match(/spróbuje ponownie/, category.header)
      assert_same cancel, form.fields[form.index]
      waiting = false
      form.timer.call
      assert_match(/Wznawianie sesji/, category.header)
      assert_same cancel, form.fields[form.index]
      pending = false
      form.timer.call
      assert_match(/Wznów zapisane/, form.fields[3].header)
      assert_equal "Włącz Messenger", form.fields[form.index].header
      form.index = auto
      connected = true
      form.timer.call
      assert_equal "Rozłącz Messenger", form.fields[3].header
      assert_same auto, form.fields[form.index]
      refute auto.checked
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    refute @hub.ms_auto
    refute Hub.new(@host).ms_auto
  end

  def test_inactive_window_defers_both_field_replacement_and_focus_on_resume
    @hub.configure(["messenger"], false, false)
    pending = true
    @hub.define_singleton_method(:resuming_messenger?) { pending }
    @hub.define_singleton_method(:saved_messenger?) { true }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      pending_button = form.fields[3]
      form.index = pending_button
      focuses = []
      form.define_singleton_method(:focus) { focuses << fields[index].header }
      pending = false
      EltenWindow.active = false
      form.timer.call
      assert_same pending_button, form.fields[form.index]
      EltenWindow.active = true
      EltenWindow.minimized = true
      form.timer.call
      assert_same pending_button, form.fields[form.index]
      assert_empty focuses
      EltenWindow.minimized = false
      2.times { form.timer.call }
      assert_equal ["Włącz Messenger"], focuses
      assert_match(/Wznów zapisane/, form.fields[3].header)
      form.cancel_button.press
    end]
    ModuleSettings.new(@host, @view).run
  ensure
    EltenWindow.active = true
    EltenWindow.minimized = false
  end

  def test_lost_connection_does_not_discard_unsaved_choices_or_leave_old_actions
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    settings = ModuleSettings.new(@host, @view)
    notices = []
    settings.define_singleton_method(:alert) { |text| notices << text }
    Form.steps = [proc do |form|
      form.fields[2].toggle
      category = form.fields.first
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      leave = form.fields[3]
      assert_match(/Rozłącz/, leave.label)
      @hub.detach("messenger", :offline)
      form.timer.call
      refute_includes form.fields, leave
      assert_match(/Połącz/, form.fields[3].label)
      form.fields[-2].press
    end]
    settings.run
    assert_empty notices
    refute @hub.unread_sound?
    refute Hub.new(@host).unread_sound?
  end

  def test_changed_elten_login_invalidates_pending_settings_even_after_return_to_previous_profile
    before = @host.state.dup
    settings = ModuleSettings.new(@host, @view)
    notices = []
    settings.define_singleton_method(:alert) { |text| notices << text }
    Form.steps = [proc do |form|
      form.fields[2].toggle
      Session.token = "new-synthetic-login"
      @hub.check_session
      Session.token = "session1"
      @hub.check_session
      form.fields[-2].press
    end]
    settings.run
    assert_equal 1, notices.size
    assert_match(/Sesja uległa zmianie/, notices.first)
    assert_equal before, @host.state
    assert @hub.unread_sound?
  end

  def test_expired_whatsapp_session_does_not_disconnect_messenger
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    pipe = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics)) { true }
    pipe.account = "unexpected"
    @hub.refresh
    assert @hub.beeper?
    refute @hub.whatsapp?
    assert pipe.closed
    assert_equal :expired, @hub.connection_failure("whatsapp")
    assert_equal ["messenger"], @hub.inbox.visible.map { |chat| chat.account.network }
    assert @view.connection_actions.key?(:pair_whatsapp)
  end

  def test_form_switches_routes_without_pairing_and_persists_checkbox
    actions = []
    @view.define_singleton_method(:dispatch) { |key| actions << key }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      form.fields[1].toggle
      auto = form.fields.find { |field| field.header.start_with?("Wznawiaj") }
      assert_instance_of CheckBox, auto
      assert_match(/WhatsAppa.*starcie Eltena.*utracie połączenia/, auto.header)
      assert auto.checked
      auto.checked = false
      form.index = auto
      route = form.fields.find { |field| field.header == "Sposób połączenia" }
      route.index = 1
      route.trigger(:move)
      refute_includes form.fields, auto
      assert_equal "Włącz WhatsApp", form.fields[form.index].header
      assert form.fields.any? { |field| field.header == "Połącz WhatsApp przez Beeper Desktop" }
      refute form.fields.any? { |field| field.header.start_with?("Sparuj") }
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    assert_empty actions
    reloaded = Hub.new(@host)
    refute reloaded.wa_auto
    assert reloaded.ms_auto
    assert_equal ["whatsapp"], reloaded.beeper_networks
  end

  def test_beeper_download_only_on_explicit_confirmation
    urls = []
    @view.define_singleton_method(:platform_open_url) { |url| urls << url }
    @view.confirmation = false
    @view.dispatch(:download_beeper)
    assert_empty urls
    @view.confirmation = true
    @view.dispatch(:download_beeper)
    assert_equal ["https://www.beeper.com/download"], urls
    refute @hub.ready?
  end
  def test_beeper_whatsapp_thread_is_handled_as_beeper_even_after_rename
    @api.data["accounts"].first["bridge"]["type"] = "whatsapp"
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "beeper" })
    @hub.connect(Beeper.new(@api))
    chat = @hub.inbox.visible.fetch(0)
    refute @view.whatsapp?(chat)
    refute chat.same_thread?(chat.with(title: "Changed"))
    assert_equal ["whatsapp"], @hub.new_chat_networks
    @hub.send_text(chat, "Test")
    assert_equal({ "text" => "Test" }, @api.requests.last.last)
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "direct" })
    assert @api.closed
    assert_empty @hub.inbox.chats
    assert @view.connection_actions.key?(:pair_whatsapp)
  end

  def test_form_refreshes_pending_restore_and_keeps_unsaved_setting
    @hub.configure(["whatsapp"], false, false)
    pending = true
    @hub.define_singleton_method(:resuming_whatsapp?) { pending }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      auto = form.fields.find { |field| field.header.start_with?("Wznawiaj") }
      auto.checked = false
      form.index = auto
      assert_match(/Anuluj wznawianie/, form.fields[3].header)
      pending = false
      form.timer.call
      assert_match(/Sparuj/, form.fields[3].header)
      assert_includes form.fields, auto
      assert_same auto, form.fields[form.index]
      refute auto.checked
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    refute @hub.wa_auto
  end

  def with_mac_telegram(settings = {})
    original = Communicator.method(:mac?)
    Communicator.define_singleton_method(:mac?) { true }
    @host.state = settings
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    yield
  ensure
    Communicator.define_singleton_method(:mac?, original)
    Form.steps = []
  end

  def test_mac_telegram_defaults_to_tdlib_without_enabling_the_account
    with_mac_telegram do
      assert_equal "direct", @hub.routes["telegram"]
      refute @hub.direct?("telegram")
      refute @view.connection_actions.key?(:connect_telegram)
      assert @view.diagnostic_options.key?(:td_test)
      assert_empty @hub.beeper_networks
      @hub.configure(%w[telegram whatsapp], false, false)
      assert @hub.direct?("whatsapp")
      assert @hub.direct?("telegram")
      assert_match(/Telegram.*TDLib/, @view.connection_actions.fetch(:connect_telegram))
      assert_empty @hub.pending_beeper
      api = TelegramTest::API.new
      api.define_singleton_method(:start) { |_| :td_ready }
      assert @hub.connect_telegram(api)
      assert @hub.telegram?
      assert_match(/Telegram.*Połączono bezpośrednio/, @view.connection_status)
      refute @view.connection_actions.key?(:connect_telegram)
    end
  end

  def test_mac_telegram_keeps_saved_beeper_route_and_blocks_stale_tdlib_action
    with_mac_telegram("enabled" => ["telegram"], "routes" => { "telegram" => "beeper" }) do
      @hub.configure(@hub.configured, false, false, routes: { "whatsapp" => "direct" })
      refute @hub.direct?("telegram")
      assert_equal ["telegram"], @hub.pending_beeper
      refute @view.connection_actions.key?(:connect_telegram)
      assert_equal :unavailable, assert_raises(Failure) { @hub.connect_telegram(Object.new) }.reason
      assert_nil TelegramLogin.new(@hub).run
      assert_empty @hub.diagnostics.entries
      assert_match(/Telegram.*Beeper Desktop/, @view.connection_actions.fetch(:connect))
      account = @api.data["accounts"].first
      account["bridge"]["type"] = "telegram"
      account["network"] = "Telegram"
      @hub.connect(Beeper.new(@api))
      assert @hub.connected_network?("telegram")
      refute @hub.telegram?
      assert_equal ["telegram"], @hub.inbox.visible.map { |c| c.account.network }
    end
  end

  def test_mac_switches_telegram_routes_in_settings_without_disconnecting_messenger
    with_mac_telegram("enabled" => %w[telegram messenger], "routes" => { "telegram" => "direct", "messenger" => "beeper" }) do
      assert @hub.direct?("telegram")
      assert_equal ["messenger"], @hub.beeper_networks
      assert_match(/Telegram.*Zaloguj/, @view.connection_summary)
      assert_includes @view.connection_actions.fetch(:connect_telegram), "TDLib"
      refute_includes @view.connection_actions.fetch(:connect), "Telegram"
      @hub.connect(Beeper.new(@api))
      assert_empty @hub.pending_beeper
      Form.steps = [proc do |form|
        category = form.fields.first
        ["Połączenia", "Diagnostyka połączenia", "Telegram"].each do |page|
          category.index = category.options.index(page)
          category.trigger(:move)
          assert form.fields.any? { |field| field.header.include?("TDLib") }, page
        end
        assert_equal "Połącz Telegram przez TDLib", form.fields[3].header
        assert form.fields[1].checked
        route = form.fields.find { |field| field.header == "Sposób połączenia" }
        assert_equal ["Bezpośrednio przez TDLib", "Przez Beeper Desktop"], route.options
        assert_equal 0, route.index
        route.index = 1
        route.trigger(:move)
        assert form.fields.any? { |field| field.header == "Połącz Telegram przez Beeper Desktop" }
        refute form.fields.any? { |field| field.header.include?("TDLib") }
        form.fields[-2].press
      end]
      ModuleSettings.new(@host, @view).run
      assert_equal "beeper", @host.state.fetch("routes").fetch("telegram")
      assert_equal ["telegram"], @hub.pending_beeper
      refute @hub.connected_network?("telegram")
      assert @hub.connected_network?("messenger")
      refute @api.closed
      Form.steps = [proc do |form|
        category = form.fields.first
        category.index = category.options.index("Telegram")
        category.trigger(:move)
        route = form.fields.find { |field| field.header == "Sposób połączenia" }
        assert_equal 1, route.index
        route.index = 0
        route.trigger(:move)
        assert_equal "Połącz Telegram przez TDLib", form.fields[3].header
        form.fields[-2].press
      end]
      ModuleSettings.new(@host, @view).run
      assert_equal "direct", @host.state.fetch("routes").fetch("telegram")
      assert_empty @hub.pending_beeper
      assert @hub.connected_network?("messenger")
      refute @hub.telegram?
      refute @api.closed
    end
  end
end
