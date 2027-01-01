class WhatsAppTest < Minitest::Test
  include Communicator

  class Pipe
    attr_reader :requests, :pair_number
    attr_accessor :reaction_events, :can_observe
    attr_accessor :summary, :messages, :closed, :state, :account, :preview, :unread

    def initialize
      @requests = []
      @state = "ready"
      @account = "trial-account"
      @preview = "m1"
      @unread = 1
      @can_observe = true
    end

    def call(data, token, **)
      token.raise_if_cancelled!
      @requests << transfer_copy(data)
      message = { "id" => "m1", "sender" => "Jan", "time" => 1720000000, "text" => "Cześć",
        "mine" => false, "unread" => unread.positive? }
      case data.fetch("op")
      when "hello" then { "protocol" => 1 }
      when "pair"
        @pair_number = data["phone"].dup
        { "code" => +"ABCD-1234" }
      when "status" then { "state" => state }
      when "snapshot"
        events, @reaction_events = @reaction_events, []
        { "account" => account, "items" => [{ "id" => "test-thread", "title" => "Próba", "unread" => unread,
          "preview" => preview, "time" => 1720000000, "can_observe" => can_observe }.merge(summary || {})], "reaction_events" => events }
      when "history" then { "items" => messages || [message] }
      when "typing", "recording" then {}
      when "presence" then { "ok" => true, "online" => data.fetch("value") }
      when "schedule_target"
        { "ok" => true, "account" => account, "chat" => "test-thread", "group" => false, "title" => "Próba",
          "can_observe" => can_observe }
      when "played" then { "sent" => true }
      when "react", "edit" then { "id" => data.fetch("id") }
      when "info" then { "message" => messages ? messages.fetch(0) : message, "readers" => [{ "name" => "Ala", "time" => 1720000020 }] }
      when "read_message", "read_empty"
        @unread = 0
        { "unread" => 0 }
      when "send" then { "id" => "m2" }
      when "document" then { "id" => "m3" }
      when "pin"
        @summary["pinned"] = data.fetch("value")
        {}
      when "read" then { "unread" => 0 }
      when "mute", "unread", "logout", "remember", "restore", "forget" then {}
      else raise "Unexpected operation"
      end
    end

    # Each bridge frame owns its media strings. Keep credentials by
    # reference so the separate erasure tests can inspect their lifetime.
    def transfer_copy(frame)
      return frame unless frame && (frame.key?("data") || frame.key?("audio"))
      copy = frame.dup
      %w[data audio].each { |key| copy[key] = frame[key].dup if frame[key].is_a?(String) }
      copy
    end

    def close = @closed = true
    def drain_calls = []
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["whatsapp"], false, true)
    @pipe = Pipe.new
    @client = WhatsApp.new(@pipe, @hub.diagnostics)
  end

  def test_contact_presence_and_scheduled_target_use_the_right_account
    chat = connect
    token = EltenAPI::Tasks::CancellationToken.new
    @client.verify_schedule_target(chat, token)
    assert_raises(Failure) { @client.verify_schedule_target(chat.with(title: "Renamed"), token) }
    assert @client.contact_online?(chat, token)
    assert_equal chat.account.id, @pipe.requests.last["account"]
    refute @client.contact_online?(chat, token, stop: true)
    @pipe.summary = { "self_chat" => true }
    @client.snapshot(["whatsapp"], 40, token)
    refute @client.presence_available?(chat)
    assert_raises(Failure) { @client.contact_online?(chat, token) }
  end

  def test_online_menu_requires_positive_support_for_this_chat
    @pipe.can_observe = false
    chat = connect
    thread = Object.new.extend(ThreadSchedule)
    thread.instance_variable_set(:@hub, @hub)
    thread.instance_variable_set(:@edit, Object.new)
    labels = []
    menu = Object.new
    menu.define_singleton_method(:option) { |label| labels << label }
    watch = Language.text("Notify me when this contact is online")
    [false, nil, "true", true, false].each do |available|
      @pipe.can_observe = available
      @client.snapshot(["whatsapp"], 40, EltenAPI::Tasks::CancellationToken.new)
      labels.clear
      thread.send(:schedule_options, menu, chat)
      assert_equal available == true, labels.include?(watch)
      assert_includes labels, Language.text("Schedule message")
    end
    assert_equal :unsupported, assert_raises(Failure) { @hub.schedule_message(chat, nil, nil) }.reason
    refute @pipe.requests.any? { |r| %w[presence schedule_target].include?(r["op"]) }
  end

  def with_restored_watch(text)
    Dir.mktmpdir do |dir|
      @host.define_singleton_method(:data_path) { |name| File.join(dir, name) }
      original = @hub.schedule_message(connect, text, nil)
      @hub.disconnect
      @hub = @host.hub = Hub.new(@host)
      @pipe = Pipe.new
      @pipe.summary = { "id" => "other", "title" => "Inna rozmowa" }
      @client = WhatsApp.new(@pipe, @hub.diagnostics)
      connect
      refute @hub.inbox.chats.key?(original.key)
      previous = @hub.schedules.fetch(0)
      assert_equal original, previous
      yield previous, @hub.scheduled_chat(previous)
    ensure
      @hub.disconnect
    end
  end

  def tick_watch(count)
    count.times do
      @hub.instance_variable_set(:@next_schedule_check, nil)
      @hub.send(:tick_schedule)
    end
  end

  def test_restored_alert_without_rescheduling_works_beyond_first_page
    with_restored_watch(nil) do |item, _chat|
      tick_watch(3)
      assert_empty @hub.schedules
      checks = @pipe.requests.select { |r| r["op"] == "presence" }
      assert_equal [true, false], checks.map { |r| r["value"] }
      refute @pipe.requests.any? { |r| r["op"] == "send" }
      assert_equal [item.key.last], checks.map { |r| r["chat"] }.uniq
    end
  end

  def test_restored_online_watch_outside_current_page_rechecks_the_target
    with_restored_watch("Później") do |previous, chat|
      refute @hub.online_option?(chat)
      @pipe.can_observe = false
      refute @hub.online_option?(chat, previous: previous)
      assert_raises(Failure) { @hub.schedule_message(chat, previous.text, nil, previous: previous) }
      @pipe.can_observe = true
      assert @hub.online_option?(chat, previous: previous)
      @hub.schedule_message(chat, previous.text, nil, previous: previous)
      refute @pipe.requests.any? { |r| r["op"] == "presence" }
      tick_watch(4)
      assert_empty @hub.schedules
      checks = @pipe.requests.select { |r| %w[presence send].include?(r["op"]) }
      assert_equal %w[presence send presence], checks.map { |r| r["op"] }
      assert_equal [true, nil, false], checks.map { |r| r["value"] }
      assert_equal [previous.key.last], checks.map { |r| r["chat"] }.uniq
    end
  end

  def connect
    assert @hub.pair_whatsapp("+1 202 555 0143", @client) { |code| code == "ABCD1234" }
    @hub.inbox.visible.find { |chat| chat.account.network == "whatsapp" }
  end

  def test_automatic_read_retries_only_the_chat_marker_and_preserves_partial_success
    chat = connect
    message = @hub.history(chat).items.first
    answers = [{ "unread" => 0, "sync_failed" => true, "retry_marker" => true },
      { "unread" => 0, "sync_failed" => true, "retry_marker" => true },
      { "unread" => 0, "sync_failed" => true, "retry_marker" => true }, { "unread" => 0 }]
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read_message"
      @requests << data
      answers.shift
    end
    alerts = []
    @hub.define_singleton_method(:revoke) { |key| alerts << key }
    results = []
    @hub.visit_message(chat, message) { |ok| results << ok }
    @hub.tick
    assert_equal [:sync_failed], results
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    assert_empty alerts
    assert_equal 2, answers.size
    assert_includes @hub.diagnostics.report, "result=sync_failed point=read_apply"
    @hub.visit_message(chat, message) { |ok| results << ok }
    @hub.tick
    assert_equal [:sync_failed, true], results
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    assert_equal [chat.key], alerts
    read = { "op" => "read_message", "chat" => chat.id, "id" => message.id }
    assert_equal [read, read.merge("value" => true)] * 2, @pipe.requests.select { |r| r["op"] == "read_message" }
  end

  def test_failed_marker_without_a_retry_target_does_not_repeat_the_read
    chat = connect
    message = @hub.history(chat).items.first
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read_message"
      @requests << data
      { "unread" => 0, "sync_failed" => true }
    end
    results = []
    @hub.visit_message(chat, message) { |ok| results << ok }
    @hub.tick
    assert_equal [:sync_failed], results
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    assert_equal 1, @pipe.requests.count { |r| r["op"] == "read_message" }
  end

  def empty_read_command
    @pipe.preview = nil
    @pipe.messages = []
    @pipe.summary = { "revision" => 1, "can_request_older" => false, "empty_read_token" => "A" * 26 }
    chat = connect
    @view = View.new(@host)
    @view.confirmation = true
    alerts = @alerts = []
    @view.define_singleton_method(:alert) { |text| alerts << text }
    ChatCommand.new(:read, chat, @hub.generation)
  end

  def test_empty_read_rejects_malformed_handles_and_changed_history
    command = empty_read_command
    @view.define_singleton_method(:confirm) { |_| raise "Unexpected confirmation" }
    [1, "A" * 25, "A" * 27, "a" * 26, "1" * 26, "A" * 26 + "\n"].each do |bad|
      @pipe.summary["empty_read_token"] = bad
      @hub.refresh
      @view.chat_action(command)
      assert_includes @alerts.last, "Nie oznaczono"
    end
    @pipe.summary["empty_read_token"] = "B" * 26
    @hub.refresh
    @pipe.messages = [{ "id" => "mine", "mine" => true, "time" => 1720000000, "text" => "Tekst" }]
    assert_equal :unavailable, assert_raises(Failure) { @view.chat_action(command) }.reason
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next { "items" => [], "cursor" => "earlier" } if data["op"] == "history"
      super(data, token, **options)
    end
    assert_equal :unavailable, assert_raises(Failure) { @view.chat_action(command) }.reason
    refute @pipe.requests.any? { |request| request["op"].start_with?("read") }
  end

  def test_empty_read_cannot_follow_a_rotated_token_or_a_new_arrival_during_confirmation
    command = empty_read_command
    pipe, hub = @pipe, @hub
    @view.define_singleton_method(:confirm) do |_|
      pipe.summary["empty_read_token"] = "B" * 26
      hub.refresh
      true
    end
    @view.chat_action(command)
    assert_equal command.chat, @hub.inbox.chats.fetch(command.chat.key)
    assert_includes @alerts.last, "zmieniła się"
    @view.define_singleton_method(:confirm) do |_|
      pipe.preview = "m2"
      pipe.unread = 2
      hub.refresh
      true
    end
    assert_equal :unavailable, assert_raises(Failure) { @view.chat_action(command) }.reason
    assert_equal 2, @hub.inbox.chats.fetch(command.chat.key).unread
    refute @pipe.requests.any? { |request| request["op"].start_with?("read") }
    report = @hub.diagnostics.report
    assert_includes report, "result=changed point=read_response"
    assert_includes report, "result=changed point=inbox_check current=false expected_unread=1 actual_unread=2"
    assert_includes report, "result=unavailable action=read"
    refute_match(/A{26}|B{26}|test-thread|trial-account|Próba/, report)
  end

  def test_empty_read_requires_confirmed_zero_for_the_same_revision
    command = empty_read_command
    inbox, chat = @hub.inbox, command.chat
    replies = [{ "changed" => true }, {}, { "unread" => 2 }, { "unread" => 0, "sync_failed" => true }]
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read_empty"
      next replies.shift unless replies.empty?
      inbox.replace(Communicator::Snapshot.new([chat.with(revision: 2)], [], false))
      { "unread" => 0 }
    end
    ["zmieniła się", "Brak potwierdzenia", "Brak potwierdzenia", "zsynchronizować", "zmieniła się"].each do |message|
      @view.chat_action(command)
      assert_includes @alerts.last, message
      assert_equal 1, inbox.chats.fetch(chat.key).unread
    end
  end

  def test_empty_read_for_manual_reminder_survives_an_unchanged_refresh_but_not_another_account
    command = empty_read_command
    @pipe.summary["marked_unread"] = true
    @hub.refresh
    chat = @hub.inbox.chats.fetch(command.chat.key)
    history = @client.empty_history(chat)
    other = chat.with(account: chat.account.with(id: "another"))
    assert_equal :unavailable, assert_raises(Failure) { @client.read_empty(other, history, nil) }.reason
    assert_equal :changed, @hub.mark_read(chat, "message", empty: history)
    refute @pipe.requests.any? { |request| request["op"].start_with?("read") }
    prompts, hub = [], @hub
    @view.define_singleton_method(:confirm) do |text|
      prompts << text
      hub.refresh
      true
    end
    @view.chat_action(command.with(chat: chat))
    assert_equal 1, prompts.size
    refute_includes prompts.first, "z telefonu"
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    refute @hub.inbox.chats.fetch(chat.key).reminder
  end

  def test_empty_read_service_failure_preserves_the_unread_count_without_retries
    command = empty_read_command
    attempts = 0
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read_empty"
      attempts += 1
      raise Communicator::Failure.new(:service)
    end
    assert_equal :service, assert_raises(Failure) { @view.chat_action(command) }.reason
    assert_equal 1, attempts
    assert_equal 1, @hub.inbox.chats.fetch(command.chat.key).unread
    assert_includes @hub.diagnostics.report, "result=service point=read_response expected_unread=1 actual_unread=1"
  end

  def test_repeated_messages_replace_preview_with_count_in_both_privacy_modes
    chat = connect
    @hub.configure(["whatsapp"], false, true, previews: NETWORKS.keys)
    @pipe.summary = { "preview_text" => "Private body", "last_sender" => "Private name" }
    @pipe.preview = "m2"
    @hub.refresh
    first = @host.notices.last
    assert_includes first.body, "Private body"
    @pipe.preview, @pipe.unread = "m3", 2
    @hub.refresh
    assert first.revoked
    assert_equal "Próba, Nieprzeczytane wiadomości. 2.", @host.notices.last.body
    assert_equal chat.key, @hub.notification_target(@host.notices.last.options[:action])
    @hub.configure(["whatsapp"], false, true, previews: [])
    @pipe.preview, @pipe.unread = "m4", 3
    @hub.refresh
    assert_equal "Nieprzeczytane wiadomości. 3.", @host.notices.last.body
    @pipe.unread = 1
    @hub.refresh
    assert_equal "Nowa wiadomość.", @host.notices.last.body
    assert @host.notices.last.default_suppressed?
  end

  def test_wake_merges_only_eligible_chats_and_retains_action_until_last_read
    chat = connect
    @hub.active = chat.key
    second = chat.with(id: "other", preview: "m2", time: chat.time + 1)
    silent = second.with(id: "quiet", muted: true)
    @hub.instance_variable_get(:@notice_polls)["whatsapp"] -= 120
    first = chat.with(preview: "new-one")
    @hub.send(:apply, Snapshot.new([first, second, silent], [], false))
    assert_equal 1, @host.notices.length
    notice = @host.notices.first
    assert_equal "Masz nowe wiadomości.", notice.body
    assert @hub.notified_in_background?(first.preview)
    assert_equal :inbox, @hub.notification_target(notice.options[:action], notice)
    @hub.send(:apply, Snapshot.new([first.with(unread: 0), second, silent], [], false))
    refute notice.revoked
    @hub.send(:apply, Snapshot.new([first.with(unread: 0), second.with(unread: 0), silent], [], false))
    assert notice.revoked
    assert_nil @hub.notification_target(notice.options[:action], notice)
  end

  def test_reconnect_does_not_repeat_old_unread_alerts
    chat = connect
    @hub.send(:remember_notice_boundaries, ["whatsapp"], :offline)
    @hub.inbox.enable(["whatsapp"])
    @hub.send(:apply, Snapshot.new([chat], [], false))
    assert_empty @host.notices
  end

  def test_reconnect_filters_other_account
    chat = connect
    @hub.send(:remember_notice_boundaries, ["whatsapp"], :offline)
    @hub.inbox.enable(["whatsapp"])
    @hub.send(:apply, Snapshot.new([chat.with(preview: "m2", unread: 2)], [], false))
    assert_equal ["Masz nowe wiadomości."], @host.notices.map(&:body)
    @hub.send(:remember_notice_boundaries, ["whatsapp"], :offline)
    @hub.inbox.enable(["whatsapp"])
    other = chat.with(account: chat.account.with(id: "another"), preview: "m3", unread: 4)
    @hub.send(:apply, Snapshot.new([other], [], false))
    assert_equal 1, @host.notices.size
    assert @host.notices.first.revoked
  end

  def test_logout_failure_prevents_resume_even_after_restart
    connect
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    @client.define_singleton_method(:logout) { |_| raise Communicator::Failure.new(:offline) }
    assert_equal :offline, assert_raises(Failure) { @hub.leave_whatsapp }.reason
    refute @hub.whatsapp?
    refute @hub.resuming_whatsapp?
    refute @hub.wa_auto
    refute Hub.new(@host).wa_auto
    assert @pipe.closed
  end

  def test_read_only_settings_dont_prevent_logout
    connect
    saved = true
    @hub.define_singleton_method(:saved_whatsapp?) { saved }
    @host.define_singleton_method(:write_json) { |*, **| raise IOError }
    @client.define_singleton_method(:logout) { |_| saved = false }
    @hub.leave_whatsapp
    refute saved
    refute @hub.whatsapp?
    refute @hub.resuming_whatsapp?
  end

  def test_logout_only_restores_auto_resume_after_local_deletion
    connect
    saved = true
    @hub.define_singleton_method(:saved_whatsapp?) { saved }
    hub = @hub
    @client.define_singleton_method(:logout) do |_|
      raise "Resume must be suspended during logout" if hub.wa_auto
      saved = false
    end
    @hub.leave_whatsapp
    assert Hub.new(@host).wa_auto
    refute @hub.whatsapp?
    refute @hub.resuming_whatsapp?
  end

  def test_cancel_or_failure_during_login_keeps_connections_unchanged
    version = @hub.generation
    refute @hub.pair_whatsapp("12025550143", @client) { false }
    assert @pipe.closed
    failing = Pipe.new
    failing.state = "expired"
    assert_raises(Failure) do
      @hub.pair_whatsapp("12025550143", WhatsApp.new(failing, @hub.diagnostics)) { true }
    end
    assert failing.closed
    assert_equal version, @hub.generation
    refute @hub.whatsapp?
  end

  def test_pairing_from_module_settings_until_the_code_is_accepted
    view = View.new(@host)
    dialog = WhatsAppLogin.new(@hub)
    prompts = []
    dialog.define_singleton_method(:confirm) { |text| prompts << text; true }
    dialog.define_singleton_method(:alert) { |text| prompts << text }
    number = +"00 1 (202) 555-0143"
    dialog.define_singleton_method(:input_text) { |*, **| number }
    pair = @hub.method(:pair_whatsapp)
    client = @client
    @hub.define_singleton_method(:pair_whatsapp) { |phone, **options, &block| pair.call(phone, client, **options, &block) }
    view.define_singleton_method(:dispatch) { |key| raise unless key == :pair_whatsapp; dialog.run }
    field = nil
    Form.steps = [
      proc do |form|
        list = form.fields.first
        list.index = list.options.index("WhatsApp")
        list.trigger(:move)
        form.enter
        assert_equal "Włącz WhatsApp", form.fields[form.index].label
        assert form.fields[form.index].checked
        assert_equal "Sparuj WhatsApp numerem telefonu", form.fields[3].header
        form.fields[3].press
      end,
      proc do |form|
        field = form.fields.first
        assert_equal "A B C D 1 2 3 4", field.text
        refute @hub.whatsapp?
        form.fields[1].press
      end,
      proc do |form|
        assert @hub.whatsapp?
        assert_includes form.fields.map(&:header), "Odłącz urządzenie od WhatsAppa"
        form.cancel_button.press
      end
    ]
    ModuleSettings.new(@host, view).run
    assert_empty Form.steps
    assert_match(/Meta może czasowo lub trwale zablokować konto.*na własną odpowiedzialność/, prompts.first)
    assert_match(/automatycznie wznowić/, prompts.first)
    assert_match(/nie widzi zapisanej sesji/, prompts.last)
    assert_empty field.text
    assert_empty number
    assert_equal "12025550143", @pipe.pair_number
    assert_equal %w[hello pair status snapshot remember], @pipe.requests.map { |r| r["op"] }
  end

  def test_disabled_module_can_be_enabled_from_pair_button_or_cancelled
    @hub.configure([], false, [])
    view = View.new(@host)
    settings = ModuleSettings.new(@host, view)
    actions = []
    view.define_singleton_method(:dispatch) { |key| actions << key }
    decisions = [false, true]
    settings.define_singleton_method(:confirm) { |_| decisions.shift }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.index = list.options.index("Połączenia")
      list.trigger(:move)
      form.fields[1].press
      assert_empty @hub.configured
      assert_empty actions
      form.fields[1].press
    end, proc { |form| form.cancel_button.press }]
    settings.run
    assert_equal ["whatsapp"], @hub.configured
    assert_equal [:pair_whatsapp], actions
    refute @hub.whatsapp?
  end

  def test_ok_offers_pairing_once_when_enabling_whatsapp
    @hub.configure([], false, [])
    view = View.new(@host)
    actions = []
    view.define_singleton_method(:dispatch) { |key| actions << key }
    2.times do
      Form.steps = [proc do |form|
        list = form.fields.first
        list.index = list.options.index("WhatsApp")
        list.trigger(:move)
        form.fields[1].toggle unless form.fields[1].checked
        form.fields[-2].press
      end]
      ModuleSettings.new(@host, view).run
    end
    assert_equal [:pair_whatsapp], actions
    assert_equal ["whatsapp"], @hub.configured
    refute @hub.ready?
  end

  def test_cancelling_consent_or_number_leaves_client_disconnected
    dialog = WhatsAppLogin.new(@hub)
    decisions = [false, true]
    dialog.define_singleton_method(:confirm) { |_| decisions.shift }
    inputs = []
    dialog.define_singleton_method(:input_text) { |*, **| inputs << true; nil }
    @hub.define_singleton_method(:pair_whatsapp) { |*| raise "Unexpected pairing" }
    2.times { dialog.run }
    assert_equal [true], inputs
    assert_includes @hub.diagnostics.report, "result=declined point=auth_dialog auth_field=consent"
    assert_includes @hub.diagnostics.report, "result=cancelled point=auth_dialog auth_field=phone"
    refute_includes @hub.diagnostics.report, "point=auth_submit"
    refute @hub.whatsapp?
  end

  def test_phone_format_failure_is_reported_before_requesting_a_pairing_code
    dialog = WhatsAppLogin.new(@hub)
    dialog.define_singleton_method(:confirm) { |_| true }
    dialog.define_singleton_method(:input_text) { |*, **| +"private-phone" }
    dialog.define_singleton_method(:alert) { |_| nil }
    @hub.define_singleton_method(:pair_whatsapp) { |*| raise "Unexpected pairing" }
    dialog.run
    report = @hub.diagnostics.report
    assert_match(/module=whatsapp .*point=auth_validation auth_field=phone auth_issue=invalid_format/, report)
    refute_match(/private-phone|point=auth_submit/, report)
  end

  def test_saved_session_asks_only_about_resuming
    @hub.define_singleton_method(:saved_whatsapp?) { true }
    prompts = []
    dialog = WhatsAppLogin.new(@hub)
    dialog.define_singleton_method(:confirm) { |text| prompts << text; false }
    dialog.run
    assert_equal 1, prompts.size
    assert_includes prompts.first, "Wznowić WhatsApp"
    refute_match(/odpowiedzialność|zablokować konto/, prompts.first)
    assert_empty @pipe.requests
  end

  def test_restore_and_cancel_use_only_the_account_profile
    assert @hub.pair_whatsapp(nil, @client, restore: true) { flunk }
    assert_equal %w[hello restore status snapshot], @pipe.requests.map { |r| r["op"] }
    assert_equal({ "op" => "restore", "profile" => WhatsApp.profile }, @pipe.requests[1])
    refute_match(/#{WhatsApp.profile}/, @hub.diagnostics.report + @host.state.inspect)
    @hub.disconnect
    assert @pipe.closed
    refute @pipe.requests.any? { |request| request["op"] == "logout" }
    pipe = Pipe.new
    refute @hub.pair_whatsapp("12025550143", WhatsApp.new(pipe, @hub.diagnostics), remember: true) { false }
    assert_equal %w[hello pair], pipe.requests.map { |r| r["op"] }
  end

  def test_direct_account_language_changes_preserve_open_thread_and_draft
    @hub.configure(["whatsapp"], false, true, interface_language: "en")
    @pipe.unread = 0
    chat = connect
    assert_equal "Direct connection", chat.account.name
    routed = BeeperWhatsAppAccount.new("whatsapp", chat.account.id, chat.account.name)
    refute chat.same_thread?(chat.with(account: routed))
    @hub.save_draft(chat.key, "Initial draft")
    Form.steps = [proc do |form|
      list, editor = form.fields
      assert_equal "Initial draft", editor.text
      editor.set_text("Mój szkic")
      { "pl" => "Połączenie bezpośrednie", "en" => "Direct connection", "auto" => "Połączenie bezpośrednie" }.each do |choice, label|
        @hub.configure(["whatsapp"], false, true, interface_language: choice)
        @hub.instance_variable_set(:@next_poll, 0)
        2.times { @hub.tick }
        form.timer.call
        assert @hub.whatsapp?
        assert_nil @hub.connection_failure("whatsapp")
        assert chat.same_thread?(@hub.inbox.chats.fetch(chat.key))
        assert_equal label, chat.account.name
        assert_equal "m1", list.keys[list.index]
        assert_equal "Mój szkic", editor.text
      end
      form.cancel_button.press
    end]
    ThreadView.new(@hub, View.new(@host), chat).run
    assert_equal "Mój szkic", @hub.drafts.fetch(chat.key)
  ensure
    Language.select("auto")
    Form.steps = []
  end

  def test_live_receipts_and_last_sender_keep_selection_and_draft
    message = { "mine" => true, "id" => "m1", "sender" => "", "time" => 1720000000, "text" => "Test" }
    @pipe.unread = 0
    @pipe.preview = nil
    @pipe.messages = [message.merge("status" => "SUCCESS")]
    @pipe.summary = { "last_mine" => true, "last_status" => "SUCCESS", "revision" => 1 }
    chat = connect
    view = View.new(@host)
    inbox = InboxView.new(view, @host)
    assert_match(/Ostatnia wiadomość. Ja. Wysłano.*\d\d:\d\d\z/, inbox.entries[chat.key])
    @hub.configure(["whatsapp"], true, true)
    widget = InboxWidget.new(view, @host).control(Struct.new(:state, :current_control).new({}, nil))
    assert widget.options_menu.shortcuts.key?("r")
    assert_equal inbox.entries[chat.key], widget.options.first
    Form.steps = [proc do |form|
      list, editor = form.fields
      assert_match(/\ATy Test\r\n\r\n\d{2}\.\d{2}\.\d{4}, \d\d:\d\d\z/, list.options.first)
      assert list.options_menu.shortcuts.key?("r")
      editor.set_text("Mój szkic")
      list.options_menu.choose(/^Odpowiedz$/)
      poll = proc do
        @hub.instance_variable_set(:@next_poll, 0)
        2.times { @hub.tick }
        form.timer.call
      end
      { "DELIVERED" => "Dostarczono", "READ" => "Wyświetlono" }.each do |status, label|
        @pipe.messages = [message.merge("status" => status)]
        @pipe.summary.merge!("states" => @pipe.messages, "last_status" => status)
        poll.call
        assert_includes list.options.first, label
        assert_includes inbox.entries[chat.key], label
        assert_match(/\d\d:\d\d #{label}\z/, list.options.first)
      end
      @pipe.messages << message.merge("id" => "m2", "sender" => "Marta", "mine" => false, "time" => 1720000021)
      @pipe.preview = "m2"
      @pipe.summary.merge!("last_mine" => false, "last_sender" => "Marta", "revision" => 2)
      poll.call
      assert_equal %w[m2 m1], list.keys
      assert_equal "m1", list.keys[list.index]
      assert_equal "Mój szkic", editor.text
      assert_same editor, form.fields[form.index]
      assert_includes list.options.fetch(list.index), "Odpowiadasz na tę wiadomość"
      assert_match(/Ostatnia wiadomość. Marta.*\d\d:\d\d\z/, inbox.entries[chat.key])
      refute_includes inbox.entries[chat.key], "Wyświetlono"
      @pipe.messages.delete_at(0)
      @pipe.summary["revision"] = 3
      poll.call
      assert_equal ["m2"], list.keys
      form.cancel_button.press
    end]
    ThreadView.new(@hub, view, chat).run
    assert_equal "Mój szkic", @hub.drafts[chat.key]
  end

  def test_last_sender_does_not_expose_transport_ids_or_invent_names
    @pipe.summary = { "last_sender" => "7777777@lid", "group" => true, "last_mine" => false }
    chat = connect
    view = View.new(@host)
    assert_includes view.last_author(chat), "Nieznany nadawca"
    assert_includes view.last_author(chat.with(group: false)), "Próba"
    assert_nil view.last_author(chat.with(last_mine: nil))
    assert_match(/co najmniej/, view.delivery_label(chat, "READ"))
    @pipe.summary.merge!("title" => "123456789", "last_sender" => "987654321@s.whatsapp.net")
    @hub.refresh
    label = InboxView.new(view, @host).entries[chat.key]
    assert_includes label, "Grupa bez nazwy"
    refute_match(/123456789|987654321/, label)
  end

  def test_whatsapp_edits_reactions_and_refusal_on_stale_data
    chat = connect
    entry = { "id" => "both", "time" => 1720000000, "text" => "Before", "mine" => true, "can_edit" => true, "can_react" => true }
    @pipe.messages = [entry]
    message = @hub.history(chat).items.first
    assert_equal %w[👍 ❤️ 😂 😮 😢 🙏], @hub.available_reactions(chat, message)
    assert_raises(Failure) { @hub.react(chat, message, "😡") }
    refute_includes @pipe.requests.map { |r| r["op"] }, "react"
    @hub.edit_message(chat, message, "After")
    assert_equal({ "op" => "edit", "chat" => chat.id, "id" => "both", "text" => "After" }, @pipe.requests.last)
    @hub.react(chat, message, "👍")
    assert_equal({ "op" => "react", "chat" => chat.id, "id" => "both", "emoji" => "👍" }, @pipe.requests.last)
    entry.merge!("edited" => true, "reaction" => "👍", "text" => "Changed elsewhere")
    assert_raises(Failure) { @hub.edit_message(chat, message, "Rejected") }
    assert_equal "info", @pipe.requests.last["op"]
    latest = @hub.history(chat).items.first
    assert latest.actions.edited
    @hub.react(chat, latest, "")
    assert_equal "", @pipe.requests.last["emoji"]
    refute_match(/Changed elsewhere|After|👍/, @hub.diagnostics.report)
  end

  def test_typing_is_opt_in_and_never_transmits_text
    chat = connect
    refute @hub.wa_typing
    @hub.active = chat.key
    @hub.typing(chat)
    refute @pipe.requests.any? { |request| request["op"] == "typing" }
    @hub.configure(["whatsapp"], false, false, wa_typing: true)
    assert Hub.new(@host).wa_typing
    @pipe.summary = { "typing" => true }
    Form.steps = [proc do |form|
      list, editor = form.fields
      form.index = editor
      editor.set_text("Draft not for transmission")
      form.timer.call
      assert_equal({ "op" => "typing", "chat" => chat.id, "value" => true }, @pipe.requests.last)
      editor.set_text("Still typing")
      form.timer.call
      assert_equal 1, @pipe.requests.count { |r| r["op"] == "typing" }
      2.times { @hub.tick }
      assert @hub.typing?(chat)
      form.index = list
      form.timer.call
      assert_equal({ "op" => "typing", "chat" => chat.id, "value" => false }, @pipe.requests.last)
      refute_match(/Draft not for transmission|Still typing/, @pipe.requests.inspect)
      form.cancel_button.press
    end]
    ThreadView.new(@hub, View.new(@host), chat).run
    refute @hub.typing?(chat)
    refute @hub.typing(chat)
    assert_equal 2, @pipe.requests.count { |r| r["op"] == "typing" }
    trace = @hub.diagnostics.report
    assert_match(/result=skipped point=typing_state reason=disabled/, trace)
    assert_match(/result=ok point=typing_state .*phase=execute cancelled=false/, trace)
    assert_match(/result=ok point=typing_state .*phase=execute cancelled=true/, trace)
    refute_match(/Draft not for transmission|Still typing/, trace)
  end

  def test_whatsapp_recording_uses_typing_consent_and_the_active_account_only
    chat = connect
    @hub.active = chat.key
    refute @hub.typing(chat, recording: true)
    @hub.configure(["whatsapp"], false, false, wa_typing: true)
    refute @hub.typing(chat.with(readonly: true), recording: true)
    refute @hub.typing(chat.with(account: Account.new("whatsapp", "other", "Other")), recording: true)
    refute @pipe.requests.any? { |request| request["op"] == "recording" }
    assert @hub.typing(chat, recording: true)
    assert @hub.typing(chat, recording: true, cancel: true)
    assert_equal [true, false].map { |value| { "op" => "recording", "account" => chat.account.id, "chat" => chat.id, "value" => value } },
      @pipe.requests.last(2)
    @hub.active = nil
    refute @hub.typing(chat, recording: true)
  end

  def test_incoming_recording_is_distinct_from_typing_and_uses_the_same_notice_preferences
    chat = connect
    @hub.configure(["whatsapp"], false, ["whatsapp"])
    @hub.active = chat.key
    screen = ThreadView.new(@hub, View.new(@host), chat)
    notices = []
    screen.define_singleton_method(:notify) { |text| notices << text }
    update = proc do |typing, recording|
      @pipe.summary = { "typing" => typing, "recording" => recording }
      @client.snapshot(["whatsapp"], 10, EltenAPI::Tasks::CancellationToken.new, active: chat.key)
      screen.send(:check_typing)
    end
    update.call(true, false)
    update.call(false, true)
    update.call(false, true)
    refute @hub.typing?(chat)
    assert @hub.recording_voice?(chat)
    refute @hub.recording_voice?(chat.with(id: "other"))
    update.call(false, false)
    refute @hub.recording_voice?(chat)
    update.call(false, true)
    assert_equal [Language.text("Someone is typing.")] + [Language.text("Someone is recording a voice message.")] * 2, notices
    @hub.configure(["whatsapp"], false, ["whatsapp"], thread_updates: "messages")
    update.call(false, false)
    update.call(false, true)
    assert_equal 3, notices.size
  end

  def test_typing_checkbox_is_independent_of_notifications
    Form.steps = [proc do |form|
      list = form.fields.first
      list.index = list.options.index("WhatsApp")
      list.trigger(:move)
      check = form.fields.find { |field| field.header.start_with?("Informuj rozmówców") }
      assert_instance_of CheckBox, check
      refute check.checked
      check.checked = true
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, View.new(@host)).run
    assert @hub.wa_typing
    assert_equal ["whatsapp"], @hub.notifying
  end

  def test_direct_pair_and_actions
    chat = connect
    assert @hub.whatsapp?
    refute @hub.beeper?
    assert_equal %w[hello pair status snapshot], @pipe.requests.map { |r| r["op"] }
    assert_equal "12025550143", @pipe.pair_number
    assert_empty @pipe.requests[1]["phone"]
    assert_equal "Cześć", @hub.history(chat).items.first.text
    assert_equal "Ala", @hub.message_info(chat, "m1").readers.first.name
    @hub.send_text(chat, "Moja treść", reply_to: "m1")
    assert_equal({ "op" => "send", "chat" => chat.id, "text" => "Moja treść", "reply_to" => "m1" }, @pipe.requests.last)
    @hub.mark_read(chat, "m1")
    assert_equal 0, @hub.inbox.chats[chat.key].unread
    @hub.mark_unread(chat)
    assert_equal 1, @hub.inbox.chats[chat.key].unread
    chat = @hub.inbox.chats.fetch(chat.key)
    assert chat.reminder
    assert_equal :unsupported, assert_raises(Failure) { @hub.set_muted(chat, true, seconds: 900) }.reason
    @hub.set_muted(chat, true, seconds: 28_800)
    assert_equal 28_800, @pipe.requests.last["seconds"]
    assert @hub.inbox.chats[chat.key].muted
    @hub.leave_whatsapp
    assert @pipe.closed
    assert_equal "logout", @pipe.requests.last["op"]
    refute @hub.connected?
    refute_match(/12025550143|ABCD|Moja treść|trial-account|test-thread/, @hub.diagnostics.report + @host.state.inspect)
  end

  def test_cancel_never_exposes_a_session
    refute @hub.pair_whatsapp("12025550143", @client) { false }
    assert @pipe.closed
    refute @hub.ready?
    assert_empty @hub.inbox.chats
  end

  def test_changed_session_cancels_pending_pair
    error = assert_raises(Failure) do
      @hub.pair_whatsapp("12025550143", @client) { Session.token = "other" }
    end
    assert_equal :interrupted, error.reason
    assert @pipe.closed
    refute @hub.ready?
  end

  def test_invalid_phone_and_expiry
    assert_equal :format, assert_raises(Failure) { @client.request_code("123?", nil) }.reason
    assert_empty @pipe.requests
    @pipe.state = "expired"
    assert_equal :expired, assert_raises(Failure) { connect }.reason
    assert @pipe.closed
    refute @hub.connected?
  end

  def test_dual_sources_stay_separate
    @hub.configure(%w[whatsapp messenger], false, true, routes: { "messenger" => "beeper" })
    api = FixtureAPI.new
    @hub.connect(Beeper.new(api))
    chat = connect
    assert @hub.whatsapp?
    assert @hub.beeper?
    @hub.refresh
    assert_equal %w[messenger whatsapp], @hub.inbox.visible.map { |c| c.account.network }.sort
    @hub.send_text(chat, "Test")
    assert_empty api.requests.filter_map(&:last)
    @hub.leave_whatsapp
    assert_equal ["messenger"], @hub.inbox.visible.map { |c| c.account.network }
    refute api.closed
    @hub.disconnect
    assert api.closed
  end

  def test_both_general_checkboxes_persist_independently
    registration = Struct.new(:calls) do
      def refresh_ui! = self.calls += 1
    end.new(0)
    @host.define_singleton_method(:registration) { registration }
    Form.steps = [proc do |form|
      widget, sound = form.fields[1, 2]
      assert_instance_of CheckBox, widget
      assert_instance_of CheckBox, sound
      refute widget.checked
      assert sound.checked
      widget.checked = true
      sound.checked = false
      form.fields[-3].press
      assert_equal 1, registration.calls
      assert Hub.new(@host).visible?
      refute Hub.new(@host).unread_sound?
      sound.checked = true
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, View.new(@host)).run
    assert_equal 1, registration.calls
    assert Hub.new(@host).unread_sound?
    assert Hub.new(@host).visible?
  end

  def test_pairing_code_control_clears_after_accept_and_cancel
    dialog = WhatsAppLogin.new(@hub)
    [true, false].each do |accept|
      field = nil
      Form.steps = [proc do |form|
        field = form.fields.first
        assert_equal EditBox::Flags::ReadOnly, field.type
        assert_equal "A B C D 1 2 3 4", field.text
        (accept ? form.fields[1] : form.cancel_button).press
      end]
      assert_equal accept, dialog.send(:show_code, "ABCD1234", @hub.generation)
      assert_empty field.text
    end
  end

  def test_pairing_timer_does_not_consult_the_next_session_or_announce_its_saved_login
    initial = @hub.check_session
    previous_token = Session.token
    checks, alerts = [], []
    client = @client
    @hub.define_singleton_method(:new_whatsapp_client) { client }
    @hub.define_singleton_method(:saved_whatsapp?) { checks << generation; generation != initial }
    dialog = WhatsAppLogin.new(@hub)
    dialog.define_singleton_method(:confirm) { |_| true }
    number = +"12025550143"
    dialog.define_singleton_method(:input_text) { |*, **| number }
    dialog.define_singleton_method(:alert) { |message| alerts << message }
    field = nil
    Form.steps = [proc do |form|
      field = form.fields.first
      Session.token = "another-session"
      form.timer.call
    end]
    dialog.run
    refute_equal initial, @hub.generation
    assert_equal [initial], checks
    assert_empty alerts
    assert_empty field.text
    assert_empty number
    assert @pipe.closed
    refute_includes @hub.diagnostics.report, "point=auth_flow"
  ensure
    Session.token = previous_token
  end

  def test_pairing_cancel_in_the_same_session_still_reports_the_local_confirmation
    [true, false].each do |confirmed|
      saved = false
      alerts = []
      @hub.define_singleton_method(:saved_whatsapp?) { saved }
      @hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(Pipe.new, diagnostics) }
      dialog = WhatsAppLogin.new(@hub)
      dialog.define_singleton_method(:confirm) { |_| true }
      dialog.define_singleton_method(:input_text) { |*, **| +"12025550143" }
      dialog.define_singleton_method(:alert) { |message| alerts << message }
      Form.steps = [proc do |form|
        saved = confirmed
        form.cancel_button.press
      end]
      dialog.run
      assert_equal 1, alerts.size
      assert_match(confirmed ? /potwierdzić parowanie/ : /Anulowano parowanie/, alerts.first)
    end
  end

  def test_direct_notifications_and_widget_status
    chat = connect
    @hub.configure(["whatsapp"], true, true)
    tab = InboxWidget.new(View.new(@host), @host)
    context = Struct.new(:state, :current_control).new({}, nil)
    list = context.current_control = tab.control(context)
    status = ListBox.item_status("listbox_itemnew", "", "")
    assert list.item_state?(0, status)
    assert_empty @host.notices
    @pipe.preview = "m2"
    @hub.refresh
    assert_equal 1, @host.notices.size
    assert_equal "notification_groupmessage", @host.notices.first.options[:sound]
    @hub.configure(["whatsapp"], true, true, unread_sound: false, sounds: { "whatsapp" => nil })
    tab.control(context)
    refute list.item_state?(0, status)
    @pipe.preview = "m3"
    @hub.refresh
    assert_nil @host.notices.last.options[:sound]
    @hub.configure(["whatsapp"], true, true, unread_sound: true)
    @hub.mark_read(chat, "m1")
    tab.control(context)
    assert list.item_state?(0, status)
    refute @host.notices.last.revoked
    @hub.mark_read(chat, "m3")
    tab.control(context)
    refute list.item_state?(0, status)
    assert @host.notices.last.revoked
    refute Hub.new(@host).sounds.choices.fetch("whatsapp")
  end
end

class BridgeMessagesTest < Minitest::Test
  include Communicator

  def each_bridge
    @token = EltenAPI::Tasks::CancellationToken.new
    [WhatsApp, Messenger].each do |provider|
      pipe = WhatsAppTest::Pipe.new
      log = Diagnostics.new
      client = provider.new(pipe, log)
      chat = client.snapshot(NETWORKS.keys, 40, @token).chats.fetch(0)
      yield client, chat, pipe, log
    end
  end

  def test_invalid_confirmation_is_uncertain_without_retrying_or_losing_diagnostics
    each_bridge do |client, chat, pipe, log|
      result = {}
      pipe.define_singleton_method(:call) { |request, *, **| requests << request; result }
      stage = client.is_a?(Messenger) ? :ms_text : :reply
      ["", "a\nb", "ę" * 2049, 1, nil].each do |id|
        result["id"] = id
        count = pipe.requests.size
        assert_equal :uncertain, assert_raises(Failure) { client.send_text(chat, "Test", @token) }.reason
        assert_equal count + 1, pipe.requests.size
        assert_equal [stage, :uncertain], [log.entries.last.stage, log.entries.last.result]
      end
      result["id"] = "ę" * 2048
      assert_equal result["id"], client.send_text(chat, "OK", @token, reply_to: "m1")
      assert_equal [stage, :ok], [log.entries.last.stage, log.entries.last.result]
      assert_equal "m1", pipe.requests.last["reply_to"]
      assert_equal client.is_a?(Messenger), pipe.requests.last.key?("account")
      count = pipe.requests.size
      assert_equal :format, assert_raises(Failure) { client.send_text(chat.with(id: ""), "Test", @token) }.reason
      assert_equal count, pipe.requests.size
    end
  end

  def test_shared_body_filter_and_voice_decoder_keep_the_provider_envelope
    each_bridge do |client, chat, pipe, _|
      pipe.messages = [{ "time" => 1720000000, "id" => "m", "text" => "Ł\tA\r\n\u202E\u0000B\u2069",
        "voice" => true, "duration" => 5 }]
      message = client.history(chat, nil, @token).items.fetch(0)
      assert_equal "Ł\tA\r\nB", message.text
      field = client.is_a?(Messenger) ? "data" : "audio"
      bytes = "\x00\xFF\x01".b
      result = { "id" => message.id, field => [bytes].pack("m0") }
      transfer = nil
      pipe.define_singleton_method(:call) { |*, **| transfer = transfer_copy(result) }
      assert_equal bytes, client.voice(chat, message, @token)
      assert_empty transfer[field]
      assert_equal [bytes].pack("m0"), result[field]
      result[field] = "!!!!"
      assert_equal :format, assert_raises(Failure) { client.voice(chat, message, @token) }.reason
      assert_empty transfer[field]
      result["id"] = "other"
      assert_equal :unavailable, assert_raises(Failure) { client.voice(chat, message, @token) }.reason
      assert_empty transfer[field]
    end
  end

  def test_messenger_voice_requires_an_acknowledged_identifier
    each_bridge do |client, chat, pipe, _|
      next unless client.is_a?(Messenger)
      clip = "OggS\x00\x02".b + "\0" * 20 + "\x01\x13OpusHead" + "\x01\x01" + "\0" * 9
      note = VoiceNote.new(clip, 3)
      result = { "id" => "voice-ack" }
      pipe.define_singleton_method(:call) { |*, **| result }
      assert_equal "voice-ack", client.send_voice(chat, note, @token)
      result.clear
      assert_equal :uncertain, assert_raises(Failure) { client.send_voice(chat, note, @token) }.reason
    end
  end

  def test_upload_erases_only_the_wire_copy_on_success_or_failure
    each_bridge do |client, chat, pipe, _|
      clip = "OggS\x00\x02".b + "\0" * 20 + "\x01\x13OpusHead" + "\x01\x01" + "\0" * 9
      transfer = nil
      reject = false
      pipe.define_singleton_method(:call) do |payload, *, **|
        transfer = payload.fetch("data")
        requests << transfer_copy(payload)
        raise Communicator::Failure.new(:offline) if reject
        { "id" => "out" }
      end
      { send_document: Document.new("Test.pdf", +"synthetic"), send_voice: VoiceNote.new(clip, 3) }.each do |method, item|
        original = item.bytes.dup
        [false, true].each do |error|
          reject = error
          if reject
            assert_raises(Failure) { client.public_send(method, chat, item, @token) }
          else
            client.public_send(method, chat, item, @token)
          end
          assert_empty transfer
          assert_equal original, pipe.requests.last.fetch("data").unpack1("m0")
          assert_equal original, item.bytes
        end
      end
    end
  end

  def test_document_reply_is_erased_after_decode_failure_and_cancellation
    each_bridge do |client, chat, pipe, _|
      item = client.history(chat, nil, @token).items.first.with(attachment: DownloadableMedia.build("document", "Sample.pdf", 3, nil))
      source = { "id" => item.id, "name" => "Sample.pdf", "size" => 3, "data" => "YWJj" }
      transfer = nil
      pipe.define_singleton_method(:call) { |*, **| transfer = transfer_copy(source) }
      file = client.download(chat, item, @token)
      assert_equal "abc", file.bytes
      assert_empty transfer.fetch("data")
      source["data"] = "!!!!"
      assert_equal :format, assert_raises(Failure) { client.download(chat, item, @token) }.reason
      assert_empty transfer.fetch("data")
      source["data"] = "YWJj"
      token = EltenAPI::Tasks::CancellationToken.new
      token.cancel
      assert_raises(EltenAPI::Tasks::Cancelled) { client.download(chat, item, token) }
      assert_empty transfer.fetch("data")
      assert_equal "YWJj", source.fetch("data")
    end
  end

  def test_invalid_forward_confirmation_is_never_retried
    each_bridge do |client, chat, pipe, log|
      pipe.messages = [{ "time" => 1720000000, "id" => "m", "text" => "Test", "forwardable" => true }]
      item = client.history(chat, nil, @token).items.fetch(0).with(forwardable: true)
      target = chat.with(id: "target")
      client.define_singleton_method(:end_to_end) { |_| true } if client.is_a?(Messenger)
      pipe.define_singleton_method(:call) { |request, *, **| requests << request; { "id" => "invalid\n" } }
      count = pipe.requests.size
      error = assert_raises(Failure) { client.forward_message(chat, item, target, @token) }
      assert_equal :uncertain, error.reason
      assert_equal count + 1, pipe.requests.size
      assert_equal ["forward", "target"], pipe.requests.last.values_at("op", "target")
      assert_equal [:forward, :uncertain], [log.entries.last.stage, log.entries.last.result]
    end
  end
end
