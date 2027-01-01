class HiddenChatsTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "session"
    @host = Host.new
    @api = FixtureAPI.new
    @page = @api.data.fetch("chats?accountIDs=id&limit=40")
    start
  end

  def start
    @hub&.disconnect
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(@api))
    @box = @hub.inbox
    @view = View.new(@host)
    @alerts = []
    alerts = @alerts
    @view.define_singleton_method(:alert) { |text| alerts << text }
    @screen = InboxView.new(@view, @host)
  end

  def stored
    @host.read_json("hidden-#{SessionFiles.settings_path}", default: nil)
  end

  def hidden_list(close: true)
    Form.steps = [proc do |form|
      list = form.fields.first
      assert_equal "Ukryte rozmowy. Messenger", list.header
      assert_equal "Brak ukrytych rozmów", list.empty_label
      assert_equal "Zamknij", form.cancel_button.header
      yield list, form
      if close
        refute form.instance_variable_get(:@resumed)
        form.cancel_button.press
      end
    end]
    @view.dispatch(:hidden_chats)
    assert_empty Form.steps
  ensure
    Form.steps = []
  end

  def restore_action(list)
    menu = list.options_menu
    action = menu.shortcuts.fetch("h")
    assert_same action, menu.options.fetch("Przywróć rozmowę w EGK")
    action
  end

  def assert_empty_hidden_list(list)
    assert_empty list.options
    menu = list.options_menu
    refute_includes menu.shortcuts, "h"
    refute_includes menu.options, "Przywróć rozmowę w EGK"
  end

  def test_hidden_chat_stays_hidden_until_restored_on_the_same_profile
    chat = @box.visible.first
    @hub.save_draft(chat.key, "my draft")
    command = ChatCommand.new(:remove, chat, @hub.generation)
    @view.confirmation = false
    @view.dispatch(command)
    assert_nil stored
    @view.confirmation = true
    @view.dispatch(command)
    assert_empty @box.visible
    assert_equal "my draft", @hub.drafts[chat.key]
    assert_equal 1, stored.size
    assert_match(/\A[0-9a-f]{64}\z/, stored.keys.first)
    assert_match(/\A[0-9a-f]{64}\z/, stored.values.first.keys.first)
    assert_kind_of Integer, stored.values.first.values.first
    assert_equal 1, stored.values.first.size
    assert_empty @api.requests.filter_map(&:last)

    Session.token = "renewed"
    start
    assert_empty @box.visible
    assert_equal [chat.key], @box.restorable.map(&:key)
    @page["items"].first["preview"].merge!("id" => "m2", "timestamp" => "2026-01-03T18:20:00.000Z")
    @page["items"].first["title"] = "Updated name"
    @hub.refresh
    assert_empty @host.notices
    assert_empty @box.visible
    assert_equal "Ukryte rozmowy", @screen.actions.fetch(:hidden_chats)
    @view.dispatch(chat.key)
    assert_includes @alerts.last, "ukryta"
    @view.dispatch(["reaction", chat.key, "m2"])
    assert_equal [@view.error_text(:hidden_chat)] * 2, @alerts
    assert_raises(Failure) { @view.chat_action(ChatCommand.new(:read, @box.chats.fetch(chat.key), @hub.generation)) }
    hidden_list { |list| assert_includes list.options.fetch(0), "Updated name" }
    assert_empty @box.visible
    hidden_list { |list| restore_action(list).call }
    assert_equal chat.key, @box.selection
    assert_equal ["Updated name"], @box.visible.map(&:title)
    assert_empty stored
    start
    assert_equal [chat.key], @box.visible.map(&:key)
    assert_includes @screen.actions, :hidden_chats
    hidden_list { |list| assert_empty_hidden_list(list) }
    assert_empty @api.requests.filter_map(&:last)
  end

  def test_hidden_diagnostics_trace_decline_hide_and_restore_without_names_or_storage_keys
    chat = @box.visible.first
    @hub.save_draft(chat.key, "sensitive-draft-921")
    command = ChatCommand.new(:remove, chat, @hub.generation)
    @view.confirmation = false
    refute @view.dispatch(command)
    @view.confirmation = true
    assert @view.dispatch(command)
    keys = [stored.keys.first, stored.values.first.keys.first]
    hidden_list do |list, form|
      3.times { form.timer.call }
      restore_action(list).call
    end
    report = @hub.diagnostics.report
    assert_includes report, "result=cancelled action=remove"
    assert_includes report, "result=ok action=remove"
    assert_includes report, "point=inbox_decision hidden=true"
    assert_includes report, "result=ok action=restore surface=hidden trigger=menu_or_shortcut"
    assert_includes report, "point=hidden_restore visible=true"
    assert_equal 2, report.lines.grep(/point=hidden_rows /).size
    [*keys, chat.title, chat.id, "sensitive-draft-921"].each { |value| refute_includes report, value }
  end

  def test_hidden_chat_list_preserves_the_ampersand_in_the_name
    @page["items"].first["title"] = "A&B"
    @hub.refresh
    @hub.remove(@box.visible.first)
    hidden_list { |list| assert_includes list.option_plain_text(0), "A&B" }
  end

  def test_ctrl_h_restores_one_selected_chat_at_a_time_and_keeps_empty_list_open
    %w[Julia Maria].each do |name|
      @page["items"] << @api.chat.merge("id" => name, "title" => name,
        "preview" => @api.message.merge("chatID" => name, "id" => "message-#{name}"))
    end
    @hub.refresh
    chats = @box.visible.dup
    assert_equal 3, chats.size
    chats.each { |chat| @hub.remove(chat) }
    hidden_list do |list, form|
      assert_equal 3, list.options.size
      list.index = 1
      [2, 1, 0].each do |remaining|
        row = list.options.fetch(list.index)
        selected = chats.find { |chat| row.include?(chat.title) }
        refute_nil selected
        assert @box.hidden?(selected.key)
        restore_action(list).call
        refute @box.hidden?(selected.key)
        assert_equal remaining, @box.restorable.size
        assert_equal remaining, list.options.size
        assert_same list, form.fields.first
        refute form.instance_variable_get(:@resumed)
      end
      form.timer.call
      assert_same list, form.fields.first
      assert_empty_hidden_list(list)
      assert_includes @screen.actions, :hidden_chats
    end
    assert_empty stored
    assert_equal chats.map(&:key).sort, @box.visible.map(&:key).sort
    assert_empty @api.requests.filter_map(&:last)
  end

  def test_hidden_chat_outside_page_can_be_restored_individually_without_loading_history
    first = @box.visible.first
    @hub.remove(first)
    second = first.with(id: "another")
    @box.replace(Snapshot.new([second], [], false))
    @hub.remove(second)
    @page["items"] = []
    start
    assert_equal 2, @box.restorable.size
    assert_includes @screen.entries, :hidden_chats
    assert @box.hidden?(first.key)
    hidden_list do |list|
      assert_match(/spoza wczytanej listy.*Messenger.*Test.*\d\d:\d\d:\d\d/, list.options.first)
      restore_action(list).call
      assert_equal 1, list.options.size
    end
    assert_equal 1, @box.restorable.length
    assert_includes @hub.diagnostics.report, "result=pending point=hidden_restore outside_page=true"
    @box.replace(Snapshot.new([first, second], [], false))
    assert_equal 1, @box.visible.length
    assert_equal 1, @box.hidden.length
    refute_equal @box.visible.first, @box.hidden.first
    assert_empty @api.requests.filter_map(&:last)
  end

  def test_hidden_chats_are_separate_for_simultaneous_accounts_and_elten_profiles
    previous_name = Session.method(:name)
    @api.data["accounts"] << @api.data["accounts"].first.merge("accountID" => "second")
    @api.data["chats?accountIDs=second&limit=40"] = { "items" => [@api.chat.merge("accountID" => "second")] }
    @hub.refresh
    assert_equal 2, @box.visible.size
    chat = @box.visible.first
    @hub.remove(chat)
    assert_equal ["second"], @box.visible.map { |c| c.account.id }
    Session.define_singleton_method(:name) { "other-owner" }
    @hub.check_session
    @hub.connect(Beeper.new(@api))
    assert_empty @box.restorable
    assert_equal 2, @box.visible.size
    Session.define_singleton_method(:name, previous_name)
    @hub.check_session
    @hub.connect(Beeper.new(@api))
    assert_equal [chat.key], @box.hidden.map(&:key)
  ensure
    Session.define_singleton_method(:name, previous_name)
  end

  def test_hidden_chat_cannot_be_restored_by_a_stale_dialog
    chat = @box.visible.first
    @hub.remove(chat)
    stale = nil
    hidden_list(close: false) do |list, form|
      stale = restore_action(list)
      Session.token = nil
      stale.call
      form.timer.call
      assert form.instance_variable_get(:@resumed)
    end
    Session.token = "renewed"
    @hub.connect(Beeper.new(@api))
    stale.call
    assert_empty @alerts
    assert_empty @box.visible
    assert_equal [chat.key], @box.hidden.map(&:key)
    @box.filter = :private
    hidden_list { |list| restore_action(list).call }
    assert_empty @box.hidden
    assert_includes @alerts.last, "filtry"
  ensure
    Session.token = "session"
  end

  def test_hidden_chat_failed_writes_do_not_change_visibility_or_report_success
    chat = @box.visible.first
    @view.confirmation = true
    original = @host.method(:update_json)
    @host.define_singleton_method(:update_json) { |*, **| raise IOError, "private path" }
    @view.dispatch(ChatCommand.new(:remove, chat, @hub.generation))
    assert_equal [chat], @box.visible
    assert_equal [@view.error_text(:hidden_storage)], @alerts
    @host.define_singleton_method(:update_json, original)
    @hub.remove(chat)
    @host.define_singleton_method(:update_json) { |*, **| false }
    hidden_list do |list|
      rows = list.options.dup
      restore_action(list).call
      assert_equal rows, list.options
      assert @box.hidden?(chat.key)
      assert_includes list.options_menu.shortcuts, "h"
    end
    assert_empty @box.visible
    assert_equal [@view.error_text(:hidden_storage)] * 2, @alerts
    report = @hub.diagnostics.report
    assert_includes report, "result=hidden_storage action=remove"
    assert_includes report, "result=hidden_storage action=restore"
    assert_match(/point=hidden_storage phase=apply reason=exception.*IOError/, report)
    assert_includes report, "point=hidden_storage phase=finish reason=missing_result"
    refute_includes report, "private path"
    start
    assert_empty @box.visible
  end

  def test_hidden_chat_unreadable_file_is_not_overwritten_with_a_blank_list
    chat = @box.visible.first
    @hub.remove(chat)
    data = stored
    read = @host.method(:read_json)
    @host.define_singleton_method(:read_json) do |path, default:|
      path.start_with?("hidden-") ? default : read.call(path, default: default)
    end
    failure = assert_raises(Failure) { @box.restore(chat) }
    assert_equal :hidden_storage, failure.reason
    assert_includes @hub.diagnostics.report, "point=hidden_storage phase=check reason=unreadable"
    assert_empty @box.visible
    @host.define_singleton_method(:data_path) { |_| __FILE__ }
    start
    assert_includes @screen.send(:list_header, "Skrzynka"), "Nie udało się odczytać"
    assert_includes @hub.diagnostics.report, "point=hidden_storage phase=before reason=unreadable"
    failure = assert_raises(Failure) { @hub.remove(@box.visible.first) }
    assert_equal :hidden_storage, failure.reason
    @host.define_singleton_method(:read_json, read)
    assert_equal data, stored
    start
    assert_empty @box.visible
  end

  def test_invalid_hidden_data_distinguishes_invalid_shape_from_failed_read
    log = @hub.diagnostics
    [{ 1 => {} }, { "a" * 64 => { :secret_token => 2 } }].each do |data|
      @host.define_singleton_method(:read_json) { |*, **| data }
      assert HiddenChats.new(@host, "private-user", diagnostics: log).unreadable?
    end
    @host.define_singleton_method(:read_json) { |*, **| raise IOError, "private-user" }
    assert HiddenChats.new(@host, "private-user", diagnostics: log).unreadable?
    report = log.report
    assert_equal 2, report.scan(/point=hidden_storage phase=before reason=wrong_type/).size
    assert_match(/point=hidden_storage phase=before reason=unreadable.*IOError/, report)
    refute_match(/private-user|secret_token|a{64}/, report)
  end
end

class NewConversationTest
  def test_hidden_whatsapp_chat_identified_only_after_sending_does_not_open
    @hub.pair_whatsapp(nil, WhatsApp.new(WhatsAppTest::Pipe.new, @hub.diagnostics), restore: true)
    @hub.remove(@hub.inbox.visible.first)
    @hub.disconnect
    connect
    @dialog.approve = true
    Form.steps = [proc do |form|
      form.fields.first.set_text("Pierwsza")
      form.fields.first.enter(0x11)
    end]
    @dialog.run
    assert_equal "Pierwsza", @pipe.sent
    assert_equal 1, @pipe.requests.count { |r| r["op"] == "start_chat" }
    refute @pipe.requests.any? { |r| r["op"] == "history" }
    assert_match(/Wysłano.*ukryta/, @dialog.feedback)
    assert_empty @hub.inbox.visible
  end
end

class TelegramTest
  def test_hidden_chats_across_three_direct_connections_and_a_route_switch
    Session.token = "session"
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(NETWORKS.keys, true, true, wa_auto: false, ms_auto: false)
    hub.define_singleton_method(:saved_messenger?) { true }
    @api.define_singleton_method(:start) { |_| :td_ready }
    connect = proc do
      hub.connect_telegram(@api)
      hub.pair_whatsapp(nil, WhatsApp.new(WhatsAppTest::Pipe.new, hub.diagnostics), restore: true)
      pipe = MessengerProbeTest::Pipe.new({ Messenger.profile => "test-owner" })
      hub.connect_messenger(Messenger.new(pipe, hub.diagnostics))
    end
    connect.call
    chats = hub.inbox.visible
    assert_equal NETWORKS.keys.sort, chats.map { |c| c.account.network }.sort
    chats.each { |chat| hub.remove(chat) }
    hub.disconnect
    assert_empty hub.inbox.restorable
    connect.call
    assert_empty hub.inbox.visible
    assert_equal chats.map(&:key).sort, hub.inbox.restorable.map(&:key).sort
    messenger = chats.find { |c| c.account.network == "messenger" }
    hub.configure(NETWORKS.keys, true, true, routes: { "messenger" => "beeper" })
    api = FixtureAPI.new
    api.data["accounts"].first["accountID"] = messenger.account.id
    row = api.chat.merge("accountID" => messenger.account.id, "id" => messenger.id, "title" => messenger.title)
    api.data["chats?accountIDs=#{messenger.account.id}&limit=40"] = { "items" => [row] }
    hub.connect(Beeper.new(api))
    assert_equal [messenger.key], hub.inbox.visible.map(&:key)
    assert_equal %w[telegram whatsapp], hub.inbox.restorable.map { |c| c.account.network }.sort
    hub.inbox.restore(hub.inbox.hidden.first)
    assert_equal 2, hub.inbox.visible.length
  ensure
    hub&.disconnect
  end
end
