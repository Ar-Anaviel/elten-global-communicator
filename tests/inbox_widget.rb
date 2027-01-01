class InboxWidgetTest < Minitest::Test
  include Communicator

  Context = Struct.new(:state, :current_control)

  class Extension
    attr_reader :tabs, :refreshes, :timer, :shutdown

    def initialize
      @tabs = []
      @refreshes = 0
    end

    def main_tab(key, label:, visible:, &block)
      @tabs << [key, label.respond_to?(:call) ? label.call : label]
      @visible, @control = visible, block
    end

    def tick(interval:, &block) = @timer = block
    def stop(&block) = @shutdown = block
    def refresh_ui! = @refreshes += 1
    def visible? = @visible.call

    def draw(context)
      context.current_control = @control.call(context) if visible?
    end
  end

  def setup
    Session.token = "widget-test"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @context = Context.new({}, nil)
    registration = @registration = Extension.new
    opened = @opened = []
    @host.define_singleton_method(:registration) { registration }
    @host.define_singleton_method(:open) { |action| opened << action }
    @widget = InboxWidget.new(View.new(@host), @host)
    @widget.register(registration)
  end

  def connect_fixtures
    @hub.configure(NETWORKS.keys, true, true)
    Communicator::FixtureClient.connect(@hub)
    @registration.timer.call
    @registration.draw(@context)
  end

  def test_one_tab_and_no_home_refresh_when_only_the_connection_changes
    assert_equal [["inbox", "Rozmowy"]], @registration.tabs
    refute @registration.visible?
    assert_empty @host.state
    Communicator::FixtureClient.connect(@hub)
    @registration.timer.call
    assert_equal 0, @registration.refreshes
    refute @registration.visible?
    list = connect_fixtures
    assert_instance_of ListBox, list
    assert_equal 1, @registration.refreshes
    @registration.timer.call
    assert_equal 1, @registration.refreshes
    assert_same list, @registration.draw(@context)
    @hub.configure(NETWORKS.keys, false, true)
    @registration.timer.call
    refute @registration.visible?
    assert_empty list.options
    assert_empty @context.state
    list.trigger(:select)
    assert_empty @opened
    refute_same list, connect_fixtures
    assert_equal 1, @registration.tabs.size
  end

  def test_empty_widget_hides_and_discards_controls_until_unread_or_offline
    list = connect_fixtures
    inbox = @hub.inbox
    @hub.configure(NETWORKS.keys, true, true, hide_empty_widget: true)
    inbox.chats.each_key { |key| inbox.set_unread(key, 0) }
    @registration.timer.call
    refute @registration.visible?
    assert_empty list.options
    list.trigger(:select)
    assert_empty @opened
    key = inbox.chats.keys.first
    inbox.set_unread(key, 1)
    @registration.timer.call
    assert @registration.visible?
    refute_same list, @registration.draw(@context)
    inbox.hide(key, true)
    @registration.timer.call
    refute @registration.visible?
    assert_match(/point=widget_visibility .*visible=false visibility=no_unread .*unread_rows=1 hidden_count=1 remaining=0/,
      @hub.diagnostics.report)
    @hub.disconnect
    @registration.timer.call
    assert @registration.visible?
    assert_includes @hub.diagnostics.report, "point=widget_visibility surface=widget visible=true visibility=not_ready"
  end

  def test_empty_unread_chat_can_be_hidden_and_restored_without_marking_it_read
    api = FixtureAPI.new
    empty = api.chat.except("preview")
    rows = [empty]
    api.data["chats?accountIDs=id&limit=40"] = { "items" => rows, "hasMore" => false }
    api.data["chats/%21r%2F1%3Ahost"] = empty
    api.data["chats/%21r%2F1%3Ahost/messages"] = { "items" => [], "hasMore" => false }
    @hub.configure(["messenger"], true, false, routes: { "messenger" => "beeper" },
      unread_only: ["messenger"], hide_empty_widget: true)
    @hub.connect(Beeper.new(api))
    view = View.new(@host)
    alerts = []
    view.define_singleton_method(:alert) { |text| alerts << text }
    @host.define_singleton_method(:open) { |action| view.dispatch(action) }
    @registration.timer.call
    list = @registration.draw(@context)
    chat = @hub.inbox.visible.first
    assert_equal [chat.key], list.keys
    list.options_menu.shortcuts.fetch("w").call
    assert_includes alerts.last, "Nie oznaczono rozmowy jako przeczytanej"
    assert_includes alerts.last, "CTRL+H"
    assert_includes alerts.last, "wyciszy powiadomienia"
    refute_includes alerts.last, "telefon"
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    view.confirmation = false
    list.options_menu.shortcuts.fetch("h").call
    refute @hub.inbox.hidden?(chat.key)
    assert @registration.visible?
    view.confirmation = true
    list.options_menu.shortcuts.fetch("h").call
    @registration.timer.call
    assert @hub.inbox.hidden?(chat.key)
    refute @registration.visible?
    assert_empty list.options

    rows << api.chat.merge("id" => "other", "title" => "Druga rozmowa",
      "preview" => api.message.merge("chatID" => "other", "id" => "m2"))
    @hub.refresh
    @registration.timer.call
    assert @registration.visible?
    list = @registration.draw(@context)
    other = ["messenger", "id", "other"]
    assert_equal [other], list.keys
    Form.steps = [proc do |form|
      hidden = form.fields.first
      assert_equal [chat.key], hidden.keys
      hidden.options_menu.shortcuts.fetch("h").call
      form.cancel_button.press
    end]
    list.options_menu.options.fetch("Ukryte rozmowy").call
    assert_empty Form.steps
    assert_equal [other, chat.key], @registration.draw(@context).keys
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    assert_equal 1, @hub.inbox.chats.fetch(other).unread
    assert_empty api.requests.filter_map(&:last)
  ensure
    Form.steps = []
  end

  def test_empty_whatsapp_read_only_suggests_available_recovery_for_the_current_chat
    previous = Thread.current[:egk_keyboard_scheme]
    Thread.current[:egk_keyboard_scheme] = :macos
    @hub.configure(["whatsapp"], true, false, hide_empty_widget: true)
    pipe = WhatsAppTest::Pipe.new
    pipe.preview = nil
    pipe.messages = []
    pipe.summary = { "group" => true }
    @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics)) { true }
    view = View.new(@host)
    alerts = []
    view.define_singleton_method(:alert) { |text| alerts << text }
    @host.define_singleton_method(:open) { |action| view.dispatch(action) }
    [[true, false, "Pobierz nieprzeczytaną wiadomość z telefonu"],
     [false, true, "Pobierz wcześniejsze wiadomości z telefonu"],
     [false, false, "Sprawdź rozmowę w WhatsAppie na telefonie"]].each do |recover, older, hint|
      pipe.summary.merge!("can_recover_unread" => recover, "can_request_older" => older)
      @hub.refresh
      @registration.draw(@context).options_menu.shortcuts.fetch("w").call
      assert_includes alerts.last, hint
      assert_includes alerts.last, "COMMAND+H"
      refute_includes alerts.last, "Pobierz" unless recover || older
    end
    history = @hub.method(:history)
    @hub.define_singleton_method(:history) do |chat|
      page = history.call(chat)
      inbox.set_unread(chat.key, 2)
      page
    end
    @registration.draw(@context).options_menu.shortcuts.fetch("w").call
    assert_equal view.error_text(:unavailable), alerts.last
    assert_equal 2, @hub.inbox.visible.first.unread
    refute pipe.requests.any? { |request| %w[read read_message read_empty recover_unread older].include?(request["op"]) }
  ensure
    Thread.current[:egk_keyboard_scheme] = previous
  end

  def test_empty_whatsapp_disappears_from_unread_widget_only_after_individual_confirmation
    @hub.configure(["whatsapp"], true, false, unread_only: ["whatsapp"], hide_empty_widget: true)
    pipe = WhatsAppTest::Pipe.new
    pipe.preview = nil
    pipe.messages = []
    pipe.summary = { "group" => true, "can_recover_unread" => true, "revision" => 1, "empty_read_token" => "A" * 26 }
    @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics)) { true }
    chat = @hub.inbox.visible.first
    view = View.new(@host)
    prompts, alerts = [], []
    view.define_singleton_method(:confirm) do |text|
      prompts << text
      confirmation
    end
    view.define_singleton_method(:alert) { |text| alerts << text }
    @host.define_singleton_method(:open_inbox) { |action, trigger| view.run(action, inbox_trigger: trigger) }
    @registration.timer.call
    list = @registration.draw(@context)
    assert_equal [chat.key], list.keys
    view.confirmation = true
    list.options_menu.shortcuts.fetch("r").call
    list.options_menu.shortcuts.fetch("W").call
    assert_includes alerts.last, "bez potwierdzenia. 1."
    refute pipe.requests.any? { |request| request["op"] == "history" }
    view.confirmation = false
    list.options_menu.shortcuts.fetch("w").call
    assert_includes prompts.last, "Próba, WhatsApp"
    assert_includes prompts.last, "nie będzie już mógł pobrać nieprzeczytanej wiadomości z telefonu"
    refute_includes prompts.last, pipe.summary["empty_read_token"]
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    assert @registration.visible?
    refute pipe.requests.any? { |request| request["op"].start_with?("read") }
    view.confirmation = true
    list.options_menu.shortcuts.fetch("w").call
    assert_equal "Oznaczono jako przeczytaną.", alerts.last
    assert_equal [{ "op" => "read_empty", "chat" => chat.id, "id" => "A" * 26 }],
      pipe.requests.select { |request| request["op"].start_with?("read") }
    refute pipe.requests.any? { |request| %w[older recover_unread].include?(request["op"]) }
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    refute @hub.inbox.hidden?(chat.key)
    @registration.timer.call
    refute @registration.visible?
    assert_empty list.options
    log = @hub.diagnostics
    report = log.report
    assert_includes report, "result=ok action=refresh surface=widget trigger=menu_or_shortcut"
    assert_includes report, "result=no_boundary point=read_check"
    assert_includes report, "result=partial point=read_batch total=1 marked=0 skipped=1"
    assert_includes report, "result=cancelled action=read surface=widget trigger=menu_or_shortcut"
    success = report.lines.find { |line| line.include?("result=ok action=read surface=widget trigger=menu_or_shortcut") }
    refute_nil success
    trace = success[/trace=[a-f0-9]{8}-\d+/]
    refute_nil trace
    sequence = report.lines.select { |line| line.include?(trace) }.reverse.join
    assert_match(/point=read_history .*has_token=true recoverable=true.*point=read_decision.*point=read_request.*point=read_response .*expected_unread=1 actual_unread=0/m, sequence)
    refute_match(/result=cancelled|action=refresh|action=read_all/, sequence)
    refute_match(/Próba|test-thread|trial-account|12025550143|A{26}/, report)
    refute log.entries.any? { |entry| %i[action detail].include?(entry.stage) }
  end

  def test_inbox_diagnostics_scope_batch_interruptions_without_capturing_search_or_repeated_ticks
    list = connect_fixtures
    log = @hub.diagnostics
    before = log.report.lines.grep(/point=(widget_visibility|inbox_rows) /)
    refute_empty before
    5.times do
      @registration.timer.call
      @registration.draw(@context)
      list.options_menu
      list.trigger(:move)
    end
    assert_equal before, log.report.lines.grep(/point=(widget_visibility|inbox_rows) /)
    view = View.new(@host)
    view.confirmation = true
    view.define_singleton_method(:input_text) { |*, **| "private-query-905" }
    view.dispatch(:search)
    @hub.define_singleton_method(:mark_read) { |*, **| raise Communicator::Failure.new(:interrupted) }
    view.dispatch(:read_all)
    report = log.report
    assert_includes report, "point=inbox_rows searched=true"
    assert_includes report, "result=interrupted point=read_response"
    assert_includes report, "result=interrupted point=read_batch total=2 marked=0 skipped=2 errors=1"
    assert_includes report, "result=interrupted action=read_all"
    refute_match(/private-query-905|Rodzinny czat|fixture-telegram/, report)
    assert_nil Diagnostics.current
  end

  def test_widget_and_thread_options_are_persisted_only_after_confirmation
    Form.steps = [proc do |form|
      find = proc { |prefix| form.fields.find { |field| field.header.start_with?(prefix) } }
      assert_nil find.call("Ukrywaj widżet")
      form.fields[1].toggle
      hide = find.call("Ukrywaj widżet")
      refute hide.checked
      hide.toggle
      find.call("Odtwarzaj własne").toggle
      updates = find.call("Komunikaty w otwartej")
      updates.index = updates.options.index("Tylko nowe wiadomości")
      assert_empty @host.state
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, View.new(@host)).run
    restored = Hub.new(@host)
    assert restored.visible?
    assert restored.hide_empty_widget
    assert restored.sounds.custom_without_theme
    assert_equal "messages", restored.thread_updates
  end

  def test_unload_stops_the_timer_even_when_discard_raises
    list = connect_fixtures
    list.define_singleton_method(:update_options) { |*, **| raise IOError }
    assert_raises(IOError) { @registration.shutdown.call }
    refute @hub.connected?
    @hub.define_singleton_method(:tick) { raise "late reconnect" }
    @registration.timer.call
  end

  def test_enter_and_commands_use_the_focused_conversation_after_a_reorder
    list = connect_fixtures
    list.index = 1
    list.trigger(:move)
    key = list.keys.fetch(1)
    @hub.inbox.pin(list.keys.last, true)
    @registration.timer.call
    assert_same list, @registration.draw(@context)
    assert_equal key, list.keys.fetch(list.index)
    assert_equal 2, list.index
    list.trigger(:select)
    list.options_menu.shortcuts.fetch("o").call
    list.options_menu.shortcuts.fetch("n").call
    list.options_menu.shortcuts.fetch("r").call
    list.options_menu.choose(/^Otwórz skrzynkę odbiorczą$/)
    assert_equal key, @opened.first
    assert_equal :reply, @opened[1].action
    assert_equal key, @opened[1].chat.key
    assert_equal [:new_chat, :refresh, :inbox], @opened.drop(2)
    assert_equal 2, @registration.draw(@context).index
  end

  def test_plain_right_opens_only_a_chat_in_the_active_widget
    @widget.define_singleton_method(:keyboard_binding_pressed?) { |binding, first:| first && binding == [:right] }
    list = connect_fixtures
    list.index = 1
    list.trigger(:move)
    key = list.keys.fetch(1)
    @hub.inbox.pin(list.keys.last, true)
    @registration.timer.call
    list.trigger(:key_right)
    assert_equal [key], @opened
    @hub.configure([], true, false)
    @registration.timer.call
    @registration.draw(@context).trigger(:key_right)
    assert_equal [key], @opened
    Session.token = nil
    @registration.timer.call
    list.trigger(:key_right)
    assert_equal [key], @opened
  end

  def test_hide_shortcut_targets_only_the_current_chat
    @hub.configure(["messenger"], true, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(FixtureAPI.new))
    chat = @hub.inbox.visible.first
    list = @registration.draw(@context)
    menu = list.options_menu
    assert_same menu.options.fetch("Ukryj rozmowę w EGK"), menu.shortcuts.fetch("h")
    assert_includes list.instance_variable_get(:@tips), Communicator.hide_chat_tip
    menu.shortcuts.fetch("h").call
    assert_equal [ChatCommand.new(:remove, chat, @hub.generation)], @opened
    menu.options.fetch("Ukryte rozmowy").call
    assert_equal ChatCommand.new(:hidden_chats, chat, @hub.generation), @opened.pop
    list.index = list.keys.index(:more)
    list.trigger(:move)
    refute list.options_menu.shortcuts.key?("h")
    menu.shortcuts.fetch("h").call
    assert_equal 1, @opened.size
    @hub.disconnect
    current = connect_fixtures
    assert current.options_menu.shortcuts.key?("h")
    assert_includes current.options_menu.options, "Ukryte rozmowy"
    menu.shortcuts.fetch("h").call
    assert_equal 1, @opened.size
  end

  def test_remote_read_does_not_redirect_a_pending_action_to_the_next_conversation
    list = connect_fixtures
    inbox = @hub.inbox
    inbox.filter = :unread
    @registration.draw(@context)
    list.index = 0
    list.trigger(:move)
    first, second = list.keys
    old_menu = list.options_menu
    inbox.set_unread(first, 0)
    @registration.draw(@context)
    assert_equal second, list.keys.fetch(list.index)
    list.options_menu.shortcuts.fetch("w").call
    assert_empty @opened
    assert_equal [[false, list.options.fetch(list.index)]], list.announced
    old_menu.shortcuts.fetch("w").call
    assert_empty @opened
    report = @hub.diagnostics.report
    assert_includes report, "result=review point=inbox_select surface=widget trigger=menu_or_shortcut action=read"
    assert_includes report, "result=changed point=inbox_select surface=widget trigger=menu_or_shortcut action=read"
    refute_includes report, "stage=action result=start action=read "
    list.options_menu.shortcuts.fetch("w").call
    assert_equal [second], @opened.map { |command| command.chat.key }
    @registration.draw(@context)
    assert_equal 1, list.announced.size
  end

  def test_widget_presents_the_replacement_only_after_returning_to_elten
    list = connect_fixtures
    old_key = list.keys.first
    EltenWindow.active = false
    @hub.inbox.hide(old_key, true)
    3.times { @registration.draw(@context) }
    list.trigger(:select)
    assert_empty @opened
    assert_nil list.announced
    EltenWindow.active = true
    EltenWindow.minimized = true
    @registration.draw(@context)
    assert_nil list.announced
    EltenWindow.minimized = false
    list.trigger(:select)
    assert_empty @opened
    assert_equal [[false, list.options.first]], list.announced
    list.trigger(:select)
    assert_equal [list.keys.first], @opened
  ensure
    EltenWindow.active = true
    EltenWindow.minimized = false
  end

  def test_one_hundred_unchanged_polls_bypass_rendering_but_keep_notice_processing
    list = connect_fixtures
    inbox = @hub.inbox
    rows = inbox.chats.values
    notices = 0
    @hub.define_singleton_method(:update_notices) { |*| notices += 1 }
    rebuilds = 0
    render = @widget.method(:entries)
    @widget.define_singleton_method(:entries) { rebuilds += 1; render.call }
    100.times do
      @hub.send(:apply, Snapshot.new(rows.map(&:dup), [], false))
      @registration.draw(@context)
    end
    assert_equal 100, notices
    assert_equal 0, rebuilds
    @hub.save_draft(rows.first.key, "Szkic")
    @registration.draw(@context)
    assert_includes list.options.first, "Szkic"
    inbox.filter = :unread
    @registration.draw(@context)
    assert_equal 2, list.keys.size
    inbox.set_unread(rows.first.key, 3)
    @registration.draw(@context)
    assert_includes list.options.first, "Nieprzeczytane 3"
    @context.state[:day] = Date.today - 1
    @registration.draw(@context)
    assert_equal 4, rebuilds
    assert_nil list.announced
  end

  def test_empty_snapshot_after_attachment_replaces_the_connection_action
    @hub.configure(["messenger"], true, false, routes: { "messenger" => "beeper" })
    list = @registration.draw(@context)
    assert_includes list.keys, :connect
    api = FixtureAPI.new
    api.data["chats?accountIDs=id&limit=40"] = { "items" => [], "hasMore" => false }
    @hub.connect(Beeper.new(api))
    assert_same list, @registration.draw(@context)
    refute_includes list.keys, :connect
    assert_includes list.keys, :refresh
    @hub.detach("messenger", :offline)
    @registration.timer.call
    after_disconnect = @registration.draw(@context)
    assert_includes after_disconnect.keys, :connect
    after_disconnect.trigger(:select)
    assert_empty @opened
    assert_equal 1, after_disconnect.announced.size
  end

  def test_widget_right_on_older_row_focuses_first_added_chat_and_keeps_bulk_shortcut
    list = connect_fixtures
    inbox = @hub.inbox
    chats = inbox.visible
    inbox.replace(Snapshot.new(chats.first(2), [], true))
    @registration.draw(@context)
    @widget.define_singleton_method(:keyboard_binding_pressed?) { |binding, first:| first && binding == [:right] }
    @hub.define_singleton_method(:refresh) { inbox.replace(Snapshot.new(chats, [], true)) }
    list.index = list.keys.index(:more)
    list.trigger(:move)
    list.options_menu.shortcuts.fetch("W").call
    list.trigger(:key_right)
    assert_equal [:read_all, :more], @opened
    View.new(@host).dispatch(@opened.last)
    assert_same list, @registration.draw(@context)
    assert_equal chats[2].key, list.keys.fetch(list.index)
    assert_equal chats[2].key, inbox.selection
    assert_equal :more, list.keys.last
  end

  def test_logout_invalidates_an_open_menu_and_clears_labels_even_while_another_tab_has_focus
    list = connect_fixtures
    old_menu = list.options_menu
    Session.token = nil
    old_menu.shortcuts.fetch("n").call
    @registration.timer.call
    assert_empty @opened
    assert_empty @context.state
    assert_empty list.keys
    assert_empty list.options
    Session.token = "next-session"
    @registration.timer.call
    current = connect_fixtures
    refute_same list, current
    assert_equal 0, current.index
    old_menu.shortcuts.fetch("n").call
    old_menu.choose(/^Odpowiedz$/)
    list.trigger(:move)
    list.trigger(:select)
    assert_empty @opened
    assert_equal current.keys.first, @hub.inbox.selection
    current.trigger(:select)
    assert_equal [current.keys.first], @opened
  end

  def test_empty_state_and_shutdown_revoke_pending_actions
    @hub.configure([], true, false)
    @registration.timer.call
    list = @registration.draw(@context)
    assert_includes list.keys, :settings
    list.index = list.keys.index(:settings)
    list.trigger(:select)
    assert_equal [:settings], @opened
    old_menu = list.options_menu
    @registration.shutdown.call
    refute @registration.visible?
    old_menu.choose(/^Otwórz Elten Global Communicator$/)
    assert_equal [:settings], @opened
    assert_empty list.options
  end
end

class InboxUITest
  # Record only the initial announcement, leaving the normal form steps intact.
  module ObserveInboxWait
    attr_reader :silent_wait

    def wait_without_announcement
      @silent_wait = true
      super
    end
  end
  Form.prepend(ObserveInboxWait)

  def test_inbox_requires_review_of_a_replacement_before_enter
    @hub.inbox.filter = :unread
    Form.steps = [proc do |form|
      list = form.fields.first
      first, second = list.keys
      @hub.inbox.set_unread(first, 0)
      form.timer.call
      list.trigger(:select)
      assert_equal [[false, list.options.first]], list.announced
      assert_equal second, list.keys.first
      # Explicit movement has already announced the new item.
      list.trigger(:move)
      form.cancel_button.press
    end]
    @screen.run
    assert_empty Form.steps
  end

  def test_list_change_does_not_steal_focus_from_an_inbox_button
    Form.steps = [proc do |form|
      list = form.fields.first
      form.index = form.cancel_button
      @hub.inbox.set_unread(list.keys.first, 0)
      @hub.inbox.filter = :unread
      2.times { form.timer.call }
      assert_nil list.announced
      form.index = list
      2.times { form.timer.call }
      assert_equal [[false, list.options.first]], list.announced
      form.cancel_button.press
    end]
    @screen.run
    assert_empty Form.steps
  end

  def test_inbox_timer_rebuilds_silently_in_background_and_preserves_selection
    selected = @hub.inbox.visible[1].key
    Form.steps = [
      proc do |form|
        refute form.silent_wait
        list = form.fields.first
        list.index = 1
        list.trigger(:move)
        EltenWindow.active = false
        @hub.inbox.search = "o"
        form.timer.call
      end,
      proc do |form|
        assert form.silent_wait
        assert_includes form.fields.map(&:header), "Wyczyść wyszukiwanie"
        list = form.fields.first
        assert_equal selected, list.keys.fetch(list.index)
        form.cancel_button.press
      end
    ]
    @screen.run
    assert_empty Form.steps
  ensure
    EltenWindow.active = true
  end

  def test_return_from_thread_checks_window_again_without_muting_active_navigation
    selected = @hub.inbox.visible[1].key
    Form.steps = [
      proc do |form|
        list = form.fields.first
        list.index = 1
        list.trigger(:move)
        list.trigger(:select)
      end,
      proc do |form|
        EltenWindow.active = false
        form.cancel_button.press
      end,
      proc do |form|
        assert form.silent_wait
        list = form.fields.first
        assert_equal selected, list.keys.fetch(list.index)
        EltenWindow.active = true
        list.trigger(:select)
      end,
      proc { |form| form.cancel_button.press },
      proc do |form|
        refute form.silent_wait
        form.cancel_button.press
      end
    ]
    @screen.run
    assert_empty Form.steps
  ensure
    EltenWindow.active = true
  end
end
