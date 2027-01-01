class WhatsAppPipeTest
  def test_plain_commands_and_idle_calls_wipe_raw_bytes_without_changing_results
    chunks = []
    @bridge.define_singleton_method(:read) { |size| chunks << @output.slice!(0, size); chunks.last }
    @bridge.handler = proc { @bridge.reply("ok" => true, "preview" => "Poufna treść") }
    assert_equal "Poufna treść", request("chats")["preview"]
    @bridge.reply("event" => "call", "name" => "Prywatna nazwa")
    assert_equal "Prywatna nazwa", next_call["name"]
    assert_operator chunks.size, :>=, 2
    assert chunks.all?(&:empty?)
  end

  def next_call
    Timeout.timeout(2) do
      loop do
        batch = @pipe.drain_calls
        return batch.first unless batch.empty?
        sleep(0.01)
      end
    end
  end

  def test_call_during_download_while_idle_and_split_between_commands
    @bridge.handler = nil
    download = async { request("download", timeout: 4) }
    assert_equal "download", @bridge.requests.pop(timeout: 1)["op"]
    event = { "event" => "call", "name" => "Żółć", "state" => "incoming" }
    @bridge.reply(event)
    assert_equal event, next_call
    assert download.alive?
    @bridge.reply("ok" => true, "data" => "ABC")
    assert_equal "ABC", download.value["data"]
    @bridge.reply(event.merge("state" => "answered"))
    assert_equal "answered", next_call["state"]
    @bridge.raw('{"event":"ca')
    @bridge.handler = proc do
      @bridge.raw("ll\"}\n")
      @bridge.reply("ok" => true, "event" => { "@type" => "updateUser" })
    end
    assert_equal "updateUser", request("receive").dig("event", "@type")
    assert_equal [{ "event" => "call" }], @pipe.drain_calls
    assert_equal 1, @pipe.starts
  end

  def test_multiple_calls_and_reply_in_one_read
    def @bridge.read(size) = @output.slice!(0, size)
    @bridge.handler = proc do
      64.times { |id| @bridge.reply("event" => "call", "id" => id) }
      @bridge.reply("ok" => true, "event" => nil)
      @bridge.reply("event" => "call", "id" => 64)
    end
    assert request["ok"]
    assert_equal (1..64).to_a, @pipe.drain_calls.map { |c| c["id"] }
    assert_empty @pipe.drain_calls
  end

  def test_call_cannot_serve_as_an_acknowledgement
    @bridge.handler = proc { @bridge.reply("event" => "call", "ok" => true) }
    failure(:format) { request }
    assert_empty @pipe.drain_calls
  end

  def test_unrelated_event_never_becomes_a_reply
    @bridge.handler = proc { @bridge.reply("event" => "sensitive") }
    failure(:format) { request }
    assert_empty @pipe.drain_calls
  end
end

module EltenAPI::UI
  class << self
    attr_accessor :calls_muted
    def calls_muted? = calls_muted == true
  end
end

class CallTest < Minitest::Test
  include Communicator

  def test_same_second_calls_put_the_newer_entry_first
    history = CallHistory.new
    first = history.outgoing(@chat)
    last = history.outgoing(@chat)
    first.time = last.time
    first.state = last.state = "ended"
    last.duration = 0
    assert_equal [last.key, first.key], history.list.map(&:key)
    assert_equal [0, nil], history.list.map(&:duration)
  end

  class Client
    attr_reader :events, :requests
    def initialize
      @events, @requests = [], []
    end
    def drain_calls = @events.shift(@events.length)
    def reject_call(id, token)
      token.raise_if_cancelled!
      @requests << id
      true
    end
    def close = nil
  end

  class Screen < Communicator::CallView
    def p_(_, value) = { "Answer" => "Odbierz", "Reject" => "Odrzuć" }.fetch(value)
    attr_reader :message, :url, :shown
    def bring_to_front = @shown = true
    def alert(text) = @message = text
    def platform_open_url(url) = @url = url
    attr_accessor :consent
    def confirm(text)
      @message = text
      @consent
    end
  end

  class HandoffPipe < Client
    attr_accessor :reply, :capable, :group, :encrypted, :during_lookup, :desktop_chat, :voice_codec, :group_dial, :group_ref
    attr_reader :openings
    def initialize
      super
      @openings = []
      @capable = @encrypted = true
      @group = false
      @reply = {}
    end

    def call(data, token, **)
      token.raise_if_cancelled!
      case data.fetch("op")
      when "hello"
        { "protocol" => 1, "library" => "messagix", "version" => Communicator::MessengerBuild::VERSION,
          "live" => true, "e2ee" => true, "call_thread" => capable, "desktop" => capable,
          "voice_call" => voice_codec, "voice_group_dial" => group_dial, "voice_group_join" => group_dial }
      when "resume" then { "step" => "ready" }
      when "snapshot"
        { "account" => "a" * 32, "items" => [{ "id" => "c", "title" => "Anna", "unread" => 0,
          "time" => 1720000000, "group" => group, "e2ee" => encrypted, "desktop_chat" => desktop_chat,
          "voice_group_id" => group_ref, "voice_join" => group_ref, "voice_chat" => voice_codec == "pcm48" }.compact] }
      when "history"
        @openings << data
        { "items" => [], "recent_status" => "local" }
      when "call_thread", "call_desktop"
        requests << data
        during_lookup&.call
        { "account" => "a" * 32, "chat" => "c", "group" => group, "thread_path" => "/messages/e2ee/t/42/",
          "opened" => true }.merge(reply)
      else raise "Unexpected operation"
      end
    end
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(NETWORKS.keys, false, false, newest_first: false, call_notifications: NETWORKS.keys,
      wa_auto: false, routes: NETWORKS.keys.to_h { |key| [key, "direct"] })
    @wa, @ms = Client.new, Client.new
    @chat = Chat.new(Account.new("whatsapp", "a", ""), "c", "Maria", 1, 0, nil, false, false,
      nil, false, nil, nil, "", nil, nil)
    sources = Connections.new(whatsapp: @wa, messenger: @ms)
    @hub.send(:attach, sources, Snapshot.new([@chat], [], false), NETWORKS.keys)
    @screen = Screen.new(View.new(@host), @hub)
    @alerts = @hub.instance_variable_get(:@call_alerts)
    def @alerts.readconfig(*) = "0"
    def @alerts.call_window_active? = false
    def @alerts.modal_interaction_active? = false
    def @alerts.scene_restart_requested? = false
    def @alerts.keyboard_input_idle? = true
    @now = Time.now.to_i
  end

  def teardown
    Form.steps = []
    EltenAPI::UI.muted = EltenAPI::UI.calls_muted = false
    @hub.disconnect
  end

  def event(state = "incoming", id = "a" * 32)
    { "event" => "call", "state" => state, "time" => @now, "id" => id, "chat" => "c",
      "name" => "Anna", "video" => false, "rejectable" => true }
  end

  def test_call_when_foreground_busy_and_answered_on_another_device
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: ["whatsapp"])
    @wa.events << event << event
    @hub.instance_variable_set(:@operation, EltenAPI::Tasks::CancellationToken.new)
    @hub.tick
    assert_equal 1, @host.notices.size
    notice = @host.notices.first
    assert_equal ["call", @hub.calls.list.first.key], notice.options[:action]
    assert_includes notice.body, "Maria"
    refute_includes notice.options.inspect, "Maria"
    @wa.events << event("answered") << event("ended") << event
    @hub.tick
    assert notice.revoked
    assert_equal ["answered"], @hub.calls.list.map(&:state)
    assert_empty @wa.requests
    assert_empty @hub.diagnostics.entries.select { |line| line.stage == :calls }
  end

  def test_group_prompt_tracks_both_elten_settings_after_unrelated_saves
    old_group, old_window = Configuration.incominggroupcalls, Configuration.showwindowonincomingcall
    Configuration.incominggroupcalls, Configuration.showwindowonincomingcall = :notification, true
    @hub.configure(NETWORKS.keys, false, false, wa_typing: true)
    restored = Hub.new(@host)
    assert restored.restore_window?("whatsapp")
    assert_equal "elten", restored.group_calls["whatsapp"]
    opened, tones = [], []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    @alerts.define_singleton_method(:sound) { |networks| tones << networks }
    @wa.events << event.merge("group" => true)
    @hub.tick_calls
    call = @hub.calls.list.first
    assert_empty tones.last
    assert_empty opened
    assert_equal 1, @host.notices.size
    EltenWindow.active = false
    Configuration.incominggroupcalls, Configuration.showwindowonincomingcall = :ring, false
    refute restored.restore_window?("whatsapp")
    @hub.tick_calls
    assert_equal ["whatsapp"], tones.last
    assert_empty opened
    assert_equal 1, @host.notices.size
    EltenWindow.active = true
    @hub.tick_calls
    assert_equal [["incoming", call.key]], opened
    assert @host.notices.first.revoked
    Form.steps = [proc { |form| form.cancel_button.press }]
    @screen.run(key: call.key, automatic: true)
    refute @screen.shown
  ensure
    Configuration.incominggroupcalls, Configuration.showwindowonincomingcall = old_group, old_window
    EltenWindow.active = true
  end

  def test_explicit_group_choices_override_defaults_but_do_not_affect_private_or_muted_calls
    old = Configuration.incominggroupcalls
    Configuration.incominggroupcalls = :ring
    @hub.configure(NETWORKS.keys, false, false, group_calls: { "whatsapp" => "notification", "messenger" => "ring" })
    Configuration.incominggroupcalls = :notification
    groups = Hub.new(@host).group_calls
    assert_equal "ring", groups["messenger"]
    assert_equal "notification", groups["whatsapp"]
    opened, tones = [], []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    @alerts.define_singleton_method(:sound) { |networks| tones << networks }
    @wa.events << event.merge("group" => true) << event("incoming", "b" * 32)
    @ms.events << event("incoming", "c" * 64).merge("group" => true)
    @hub.tick_calls
    assert_equal %w[messenger whatsapp], tones.last
    assert_equal ["messenger"], opened.map { |_, key| @hub.calls.find(key).network }
    assert_equal 2, @host.notices.size
    EltenAPI::UI.calls_muted = true
    @hub.tick_calls
    assert_empty tones.last
    refute @host.notices.any?(&:revoked)
  ensure
    Configuration.incominggroupcalls = old
  end

  def test_legacy_foreground_array_is_preserved_including_explicit_no
    old = Configuration.showwindowonincomingcall
    @host.state = { "foreground_calls" => ["whatsapp"] }
    hub = Hub.new(@host)
    hub.configure(NETWORKS.keys, false, false)
    restored = Hub.new(@host)
    Configuration.showwindowonincomingcall = true
    refute restored.restore_window?("messenger")
    Configuration.showwindowonincomingcall = false
    assert restored.restore_window?("whatsapp")
  ensure
    Configuration.showwindowonincomingcall = old
  end

  def test_same_id_on_different_accounts_and_reject_only_once
    @wa.events << event
    @ms.events << event
    @hub.tick_calls
    assert_equal 2, @host.notices.size
    wa = @hub.calls.list.find { |call| call.network == "whatsapp" }
    ms = @hub.calls.list.find { |call| call.network == "messenger" }
    assert_raises(Failure) { @hub.call_action(ms.key, :reject) }
    @hub.call_action(wa.key, :reject)
    assert_raises(Failure) { @hub.call_action(wa.key, :reject) }
    assert_equal ["a" * 32], @wa.requests
    assert_equal "declined", wa.state
    assert ms.incoming?
    log = @hub.diagnostics
    wa_trace = log.operation(wa.diagnostic_context.operation).join
    ms_trace = log.operation(ms.diagnostic_context.operation).join
    assert_includes wa_trace, "point=call_offer call_state=incoming"
    assert_includes wa_trace, "stage=reject_call result=ok"
    assert_includes wa_trace, "call_block=stale_invitation"
    assert_includes ms_trace, "call_block=unsupported"
    refute_match(/module=messenger|Anna|Maria|a{32}/, wa_trace)
    refute_match(/module=whatsapp|Anna|Maria|a{32}/, ms_trace)
    @hub.detach("whatsapp")
    assert_nil @hub.calls.find(wa.key)
    assert_equal [ms], @hub.calls.list
    Session.token = "other"
    @hub.check_session
    assert_empty @hub.calls.list
    assert @host.notices.all?(&:revoked)
  end

  def test_stale_expired_and_terminal_signals
    @wa.events << event.merge("time" => @now - 61) << event.merge("time" => @now + 90)
    @wa.events << event.merge("id" => "bad") << event.merge("time" => "12")
    @wa.events << event("ended") << event << event("missed")
    @hub.tick_calls
    assert_empty @host.notices
    assert_equal ["missed"], @hub.calls.list.map(&:state)
    @wa.events << event("incoming", "b" * 32)
    @hub.tick_calls
    assert_equal 1, @host.notices.size
    @hub.calls.expire(@now + 60)
    @hub.tick_calls
    assert @host.notices.first.revoked
    refute @hub.calls.list.any?(&:incoming?)
  end

  def test_messenger_missed_after_ringing_uses_report_time_and_respects_preview_policy
    prefs = NotificationPreferences.new(["messenger"], "messenger" => %w[missed])
    @hub.configure(NETWORKS.keys, false, false, preferences: prefs)
    @ms.events << event.merge("time" => @now - 50, "voice" => true)
    @hub.tick_calls
    call = @hub.calls.list.first
    assert call.voice
    call.time = call.reported_at = @now - 90
    @hub.calls.expire(@now)
    assert_equal "ended", call.state
    assert_empty @host.notices
    @ms.events << event("missed") << event("missed")
    @hub.tick_calls
    assert_equal 1, @host.notices.size
    notice = @host.notices.first
    assert_equal "Anna. Nieodebrane połączenie głosowe", notice.body
    assert_equal ["call", call.key], notice.options[:action]
    refute call.voice
    assert_equal @now - 90, call.time
    @hub.configure(NETWORKS.keys, false, false, preferences: prefs, previews: [])
    @hub.tick_calls
    assert notice.revoked
    @ms.events << event("missed", "b" * 64).merge("video" => true)
    @hub.tick_calls
    assert_equal 2, @host.notices.size
    assert_equal "Nieodebrane połączenie wideo", @host.notices.last.body
    @ms.events << event("missed", "c" * 64).merge("time" => @now - 90)
    @hub.tick_calls
    assert_equal 3, @hub.calls.list.size
    assert_equal 2, @host.notices.size
  end

  def test_messenger_answered_elsewhere_keeps_duration_and_rejects_late_missed
    @ms.events << event << event("answered")
    @hub.tick_calls
    call = @hub.calls.list.first
    assert_equal "answered", call.state
    assert_nil call.duration
    @ms.events << event("ended").merge("duration" => 3671) << event("missed")
    @hub.tick_calls
    assert_equal [call], @hub.calls.list
    assert_equal "answered", call.state
    assert_equal 3671, call.duration
    assert_match(/Odebrane na innym urządzeniu.*1 godzina, 1 minuta i 11 sekund/, @screen.send(:label, call))
    assert_empty @host.notices
  end

  def test_messenger_call_duration_needs_an_ended_call_and_matching_chat
    @ms.events << event.merge("duration" => 53)
    @ms.events << event("ended").merge("chat" => "unknown", "duration" => 40)
    @hub.tick_calls
    call = @hub.calls.list.first
    assert call.incoming?
    assert_nil call.duration
    [0, -1, 86_401, "22", true, 1.5].each do |bad|
      @ms.events << event("ended").merge("duration" => bad)
      @hub.tick_calls
      assert_nil call.duration
    end
    @ms.events << event("ended").merge("duration" => 54)
    @ms.events << event("missed").merge("duration" => 52)
    @hub.tick_calls
    assert_equal "ended", call.state
    assert_equal 54, call.duration
  end

  def test_messenger_callback_requires_a_current_supported_private_chat
    chat = handoff_chat("messenger")
    source = @hub.live_source("messenger")
    source.define_singleton_method(:voice_available?) { |item, invitation| item == chat && invitation.nil? }
    @pipe.events << event("missed", "b" * 64)
    @hub.tick_calls
    missed = @hub.calls.list.first
    assert_equal "Oddzwoń głosowo w EGK", @screen.send(:actions, missed)[:redial]
    outgoing = @hub.calls.outgoing(chat)
    refute @screen.send(:actions, outgoing).key?(:redial)
    outgoing.state = "ended"
    assert_equal "Zadzwoń ponownie głosowo w EGK", @screen.send(:actions, outgoing)[:redial]
    source.define_singleton_method(:voice_available?) { |*| false }
    refute @screen.send(:actions, missed).key?(:redial)
    assert_empty @pipe.requests
  end

  def test_whatsapp_callback_excludes_groups_and_busy_microphone
    chat = handoff_chat("whatsapp")
    source = @hub.live_source("whatsapp")
    source.define_singleton_method(:voice_available?) { |item, invitation| item == chat && invitation.nil? }
    @pipe.events << event("missed")
    @hub.tick_calls
    missed = @hub.calls.list.first
    assert @screen.send(:actions, missed).key?(:redial)
    missed.group = true
    refute @screen.send(:actions, missed).key?(:redial)
    missed.group = false
    prior, $recording = $recording, true
    refute @screen.send(:actions, missed).key?(:redial)
    assert_empty @pipe.requests
  ensure
    $recording = prior
  end

  def test_messenger_call_log_card_is_not_a_file_or_voice_note
    client = Messenger.new(Client.new, @hub.diagnostics)
    row = { "id" => "id", "sender" => "Jan", "time" => @now, "mine" => false, "last_mine" => false,
      "e2ee" => false, "call" => { "video" => false, "state" => "missed", "duration" => 40 } }
    summary = client.send(:message, row)
    assert_equal "Nieodebrane połączenie głosowe", summary.text
    refute summary.attachment
    assert_nil summary.voice_seconds
    refute summary.forwardable
    assert_equal summary.text, client.send(:chat_preview, row)
    assert_equal "missed", client.send(:chat_notice, row)
    assert_equal "silent", client.send(:chat_notice, row.merge("e2ee" => true))
    assert_equal "silent", client.send(:chat_notice, row.merge("last_mine" => true))
    assert_equal "Połączenie głosowe bez odpowiedzi", client.send(:message, row.merge("mine" => true)).text
    row["call"] = { "video" => true, "state" => "ended", "duration_text" => "10 min" }
    assert_equal "Połączenie wideo. 10 min", client.send(:message, row).text
    row["call"]["duration_text"] = "10 min\nhttps://invalid.invalid"
    assert_equal "Połączenie wideo", client.send(:message, row).text
    row["call"]["duration"] = 602
    assert_equal "Połączenie wideo. 10 minut i 2 sekundy", client.send(:message, row).text
    assert_equal "silent", client.send(:chat_notice, row)
  end

  def test_messenger_missed_call_card_follows_call_preferences_instead_of_messages
    chat = handoff_chat("messenger", encrypted: false)
    chat = chat.with(notice_kind: "missed", preview_text: "Nieodebrane połączenie głosowe", preview: "1", unread: 1)
    private_messages = NotificationPreferences.new(["messenger"], "messenger" => %w[private])
    @hub.configure(NETWORKS.keys, false, false, preferences: private_messages)
    refute @hub.notify_chat?(chat)
    missed = NotificationPreferences.new(["messenger"], "messenger" => %w[missed])
    @hub.configure(NETWORKS.keys, false, false, preferences: missed, previews: [])
    assert @hub.notify_chat?(chat)
    EltenAPI::UI.calls_muted = true
    @hub.send(:update_notices, [chat], [], {})
    assert_equal 1, @host.notices.size
    assert @host.notices.first.default_suppressed?
    assert_nil @host.notices.first.options[:sound]
    assert_equal "Nieodebrane połączenie.", @host.notices.first.body
  end

  def test_newest_history_stays_bounded_without_evicting_ringing_call
    @wa.events << event
    120.times { |i| @wa.events << event("ended", "%032x" % i) }
    @hub.tick_calls
    assert_equal CallHistory::LIMIT, @hub.calls.list.length
    assert @hub.calls.list.first.incoming?
    assert_empty @hub.drafts
  end

  def test_silence_from_context_menu_and_focus_on_new_signal
    @wa.events << event
    Form.steps = [
      proc do |form|
        list = form.fields.first
        key = list.keys.first
        assert_match(/Maria, Dzwoni, Połączenie głosowe, WhatsApp, \d\d\.\d\d \d\d:\d\d$/, list.options.first)
        @ms.events << event.merge("video" => true)
        form.timer.call
        assert_equal key, list.keys[list.index]
        list.options_menu.choose(/Wycisz dzwonek/)
      end,
      proc do |form|
        list = form.fields.first
        assert_match(/Wyciszono/, list.options[list.index])
        refute list.options_menu.options.keys.any? { |key| key.include?("Wycisz") }
        form.cancel_button.press
      end
    ]
    @screen.run
    assert_empty @wa.requests
    assert_equal 1, @host.notices.count(&:revoked)
  end

  def test_notification_off_does_not_remove_history_or_use_browser
    @hub.configure(NETWORKS.keys, false, false, call_notifications: ["whatsapp"])
    @ms.events << event.merge("thread_path" => "/messages/e2ee/t/42/?untrusted")
    @hub.tick_calls
    assert_empty @host.notices
    assert_nil @hub.calls.list.first.path
    assert_nil @screen.url
    assert_equal ["whatsapp"], Hub.new(@host).call_notifications
    refute_includes @host.state.inspect, "Anna"
  end

  def handoff_chat(network, capable: true, group: false, encrypted: true, desktop_chat: true,
      voice_codec: nil, group_dial: false, group_ref: nil)
    @pipe = HandoffPipe.new
    @pipe.group_dial = group_dial
    @pipe.group_ref = group_ref
    @pipe.voice_codec = voice_codec
    @pipe.desktop_chat = desktop_chat
    @pipe.capable, @pipe.group, @pipe.encrypted = capable, group, encrypted
    token = EltenAPI::Tasks::CancellationToken.new
    if network == "messenger"
      client = Messenger.new(@pipe, @hub.diagnostics)
      client.start("f" * 64, true, token)
    else
      client = WhatsApp.new(@pipe, @hub.diagnostics)
      client.verify_binary(token)
    end
    result = client.snapshot([network], 40, token)
    @hub.send(:attach, Connections.new(**{ network.to_sym => client }), result, NETWORKS.keys)
    @view = View.new(@host)
    result.chats.fetch(0)
  end

  def test_only_explicit_messenger_action_opens_matching_thread
    handoff_chat("messenger")
    @pipe.events << event("incoming", "b" * 64).merge("thread_path" => "/messages/e2ee/t/42/")
    @hub.tick_calls
    assert_nil @screen.url
    key = @host.notices.first.options[:action].last
    Form.steps = [proc do |form|
      assert_instance_of Static, form.fields.first
      buttons = form.fields.grep(Button)
      refute buttons.any? { |b| b.label.match?(/Odrzuć|Odbierz/) }
      buttons.find { |b| b.label.include?("przeglądarce") }.press
    end]
    @screen.run(key: key)
    assert_equal "https://www.facebook.com/messages/e2ee/t/42/", @screen.url
    trace = @hub.diagnostics.operation(@hub.calls.list.first.diagnostic_context.operation).join
    assert_includes trace, "result=ok action=call_handoff surface=call incoming=true"
    refute_match(%r{facebook|/messages/|a{32}|b{64}|Anna}, trace)
    refute @host.notices.first.revoked
    assert_equal [{ "op" => "call_thread", "account" => "a" * 32, "id" => "b" * 64, "chat" => "c" }], @pipe.requests
  end

  def test_handoff_requires_new_helper_and_eligible_thread
    %w[messenger whatsapp].each do |network|
      chat = handoff_chat(network, capable: false)
      assert_empty @view.live_call_options(chat)
      assert_empty @pipe.requests
    end
    chat = handoff_chat("messenger", encrypted: false)
    assert_empty @view.live_call_options(chat)
    chat = handoff_chat("whatsapp", group: true)
    assert_empty @view.live_call_options(chat)
    chat = handoff_chat("whatsapp", desktop_chat: false)
    assert_empty @view.live_call_options(chat)
  end

  def test_messenger_handoff_checks_owner_group_and_safe_numeric_path
    chat = handoff_chat("messenger", group: true)
    assert_equal [:call_handoff], @view.live_call_options(chat).keys
    @screen.handoff(chat)
    assert_empty @pipe.requests
    assert_nil @screen.url
    @screen.consent = true
    [{ "account" => "b" * 32 }, { "chat" => "other" }, { "group" => false }, { "group" => nil },
      { "thread_path" => "/messages/e2ee/t/42/?extra" }, { "thread_path" => "//example.org" },
      { "thread_path" => "/messages/e2ee/t/9223372036854775808/" }].each do |invalid|
      @pipe.reply = invalid
      assert_equal :unavailable, assert_raises(Failure) { @screen.handoff(chat) }.reason
      assert_nil @screen.url
    end
    @pipe.reply = {}
    @screen.handoff(chat)
    assert_equal "https://www.facebook.com/messages/e2ee/t/42/", @screen.url
    refute @pipe.requests.last.key?("id")
  end

  def test_messenger_handoff_rejects_changed_or_answered_invitation
    chat = handoff_chat("messenger")
    id = "b" * 64
    @pipe.events << event("incoming", id).merge("thread_path" => "/messages/e2ee/t/42/")
    @hub.tick_calls
    invitation = @hub.calls.list.first
    @pipe.reply = { "thread_path" => "/messages/e2ee/t/43/" }
    assert_raises(Failure) { @screen.handoff(chat, invitation) }
    @pipe.reply = {}
    @pipe.during_lookup = proc { @pipe.events << event("answered", id) }
    assert_raises(Failure) { @screen.handoff(chat, invitation) }
    assert_raises(Failure) { @screen.handoff(chat, invitation) }
    assert_equal 2, @pipe.requests.length
    assert_nil @screen.url
  end

  def test_whatsapp_handoff_uses_chat_or_invitation_id_and_no_browser
    chat = handoff_chat("whatsapp")
    unless Communicator.binary_target.start_with?("windows-")
      assert_empty @view.live_call_options(chat)
      return
    end
    assert_equal [:call_handoff], @view.live_call_options(chat).keys
    assert_empty @view.live_call_options(chat.with(title: "Nowy kontakt"))
    @screen.handoff(chat)
    assert_empty @pipe.requests
    @screen.consent = true
    @screen.handoff(chat)
    assert_equal({ "op" => "call_desktop", "account" => "a" * 32, "chat" => "c" }, @pipe.requests.last)
    @pipe.events << event
    @hub.tick_calls
    @screen.handoff(chat, @hub.calls.list.first)
    assert_equal({ "op" => "call_desktop", "account" => "a" * 32, "id" => "a" * 32 }, @pipe.requests.last)
    @pipe.reply = { "opened" => false }
    assert_equal :desktop, assert_raises(Failure) { @screen.handoff(chat) }.reason
    assert_nil @screen.url
  end

  def test_answer_can_become_available_while_ringing_without_stealing_focus
    @ms.events << event("incoming", "d" * 64).merge("voice" => true)
    @hub.tick_calls
    available = false
    @hub.define_singleton_method(:live_available?) { |**| available }
    key = @hub.calls.list.first.key
    Form.steps = [proc do |form|
      silence = form.fields[1]
      assert_equal "Wycisz dzwonek w Eltenie", silence.label
      form.index = silence
      available = true
      form.timer.call
      assert_equal "Odbierz w EGK", form.fields[1].label
      assert_same silence, form.fields[form.index]
      form.index = form.fields[1]
      available = false
      form.timer.call
      assert_equal 0, form.index
      assert_same silence, form.fields[1]
      form.cancel_button.press
    end]
    @screen.run(key: key)
    assert_empty @ms.requests
  end

  def test_live_end_cancels_detail_screen_without_reject
    @wa.events << event
    @hub.tick_calls
    key = @hub.calls.list.first.key
    Form.steps = [proc do |form|
      @wa.events << event("answered")
      form.timer.call
    end]
    @screen.run(key: key)
    assert_equal "Odebrano na innym urządzeniu.", @screen.message
    assert_empty @wa.requests
    assert @host.notices.first.revoked
  end

  def test_muted_calls_keep_local_entries_and_never_announce_a_finished_call
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    EltenAPI::UI.calls_muted = true
    @wa.events << event
    @hub.tick_calls
    key = @hub.calls.list.first.key
    @screen.run(key: key, automatic: true)
    refute @screen.shown
    @wa.events << event("missed")
    @hub.tick_calls
    EltenAPI::UI.calls_muted = false
    @hub.tick_calls
    refute_empty @host.notices
    assert @host.notices.all?(&:default_suppressed?)
    assert @host.notices.first.revoked
    assert_equal "missed", @hub.calls.find(key).state
    assert_empty @wa.requests
    assert_empty @hub.diagnostics.entries.select { |line| [:calls, :ringtone].include?(line.stage) }
  end

  def test_switching_to_dnd_suppresses_speech_in_open_details
    @wa.events << event
    @hub.tick_calls
    key = @hub.calls.list.first.key
    Form.steps = [proc do |form|
      EltenAPI::UI.calls_muted = true
      @wa.events << event("answered")
      form.timer.call
    end]
    @screen.run(key: key)
    assert_nil @screen.message
    assert @host.notices.first.revoked
    assert_equal "answered", @hub.calls.find(key).state
  end

  def test_foreground_once_with_no_double_notice_and_dnd_dismisses_window
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: ["whatsapp"])
    restored = Hub.new(@host)
    assert_equal ["whatsapp"], NETWORKS.keys.select { |key| restored.restore_window?(key) }
    EltenAPI::UI.muted = true
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent; hub.tick_calls }
    @wa.events << event << event
    2.times { @hub.tick_calls }
    key = @hub.calls.list.first.key
    assert_equal [["incoming", key]], opened
    assert_empty @host.notices
    @ms.events << event
    @hub.tick_calls
    assert_equal 1, @host.notices.size
    assert_equal "Messenger", @host.notices.first.options[:title]
    Form.steps = [proc do |form|
      EltenAPI::UI.calls_muted = true
      form.timer.call
    end]
    @screen.run(key: key, automatic: true)
    assert @screen.shown
    refute @host.notices.first.revoked
    assert @host.notices.first.default_suppressed?
    assert_nil @screen.message
    assert_empty @wa.requests
    assert @hub.calls.find(key).incoming?
  end

  def test_closing_one_window_does_not_block_another_still_ringing
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    @wa.events << event
    @hub.tick_calls
    key = opened.first.last
    Form.steps = [proc do |form|
      @ms.events << event
      form.timer.call
      assert_equal 1, opened.size
      form.cancel_button.press
    end]
    @screen.run(key: key, automatic: true)
    2.times { @hub.tick_calls }
    assert @hub.calls.find(key).incoming?
    assert_equal %w[whatsapp messenger], opened.map { |_, k| @hub.calls.find(k).network }
    assert @host.notices.first.revoked
  end

  def test_foreground_scene_skipped_during_pairing_retries_after_pairing
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    @ms.events << event
    @hub.tick_calls
    @hub.instance_variable_set(:@pairing, true)
    @screen.run(key: opened.first.last, automatic: true)
    refute @screen.shown
    @hub.instance_variable_set(:@pairing, nil)
    2.times { @hub.tick_calls }
    assert_equal 2, opened.size
    assert_equal opened.first, opened.last
  end

  def test_busy_or_failed_window_falls_back_to_actionable_notice
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    def @alerts.modal_interaction_active? = true
    @wa.events << event
    @hub.tick_calls
    assert_equal 1, @host.notices.size
    assert_empty @hub.diagnostics.entries.select { |line| line.stage == :calls }
    def @alerts.modal_interaction_active? = false
    attempts = []
    @host.define_singleton_method(:open) { |intent| attempts << intent; raise "fixture" }
    @ms.events << event
    2.times { @hub.tick_calls }
    assert_equal 2, @host.notices.size
    # One failed opening per invitation, including the deferred WhatsApp call.
    assert_equal @hub.calls.list.map(&:key).sort, attempts.map(&:last).sort
    assert_equal 2, @hub.diagnostics.entries.count { |line| line.stage == :calls }
    %w[whatsapp messenger].each do |network|
      assert_match(/module=#{network} .*result=open_failed point=call_window .*exception=RuntimeError/, @hub.diagnostics.report)
    end
    refute_match(/fixture|Anna|Maria|a{32}/, @hub.diagnostics.report)
    refute @host.notices.any?(&:revoked)
  end

  def test_both_bridges_promote_a_single_notice_when_input_and_dialogs_are_free
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent; hub.tick_calls }
    idle = modal = false
    @alerts.define_singleton_method(:keyboard_input_idle?) { idle }
    @alerts.define_singleton_method(:modal_interaction_active?) { modal }
    [@wa, @ms].each_with_index do |client, i|
      client.events << event
      idle = false
      @hub.tick_calls
      notice = @host.notices.last
      key = notice.options[:action].last
      idle = modal = true
      @hub.tick_calls
      modal = false
      @hub.instance_variable_set(:@operation, EltenAPI::Tasks::CancellationToken.new)
      @hub.tick_calls
      @hub.instance_variable_set(:@operation, nil)
      assert_equal i, opened.length
      refute notice.revoked
      3.times { @hub.tick_calls }
      assert_equal ["incoming", key], opened.last
      assert_equal i + 1, opened.length
      assert_equal i + 1, @host.notices.size
      assert notice.revoked
      client.events << event("ended")
      @hub.tick_calls
    end
  end

  def test_manual_details_cancel_deferred_window_even_if_dnd_is_toggled
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    def @alerts.keyboard_input_idle? = false
    @ms.events << event
    @hub.tick_calls
    key = @host.notices.first.options[:action].last
    def @alerts.keyboard_input_idle? = true
    Form.steps = [proc { |form| form.timer.call; form.cancel_button.press }]
    @screen.run(key: key)
    @hub.tick_calls
    EltenAPI::UI.calls_muted = true
    @hub.tick_calls
    EltenAPI::UI.calls_muted = false
    @hub.tick_calls
    assert_empty opened
    assert_equal 1, @host.notices.size
    refute @host.notices.first.revoked
    assert @hub.calls.find(key).incoming?
  end

  def test_viewing_one_deferred_call_does_not_block_another_with_the_same_bridge_id
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    def @alerts.call_window_active? = true
    @wa.events << event
    @ms.events << event
    @hub.tick_calls
    wa = @hub.calls.list.find { |call| call.network == "whatsapp" }
    ms = @hub.calls.list.find { |call| call.network == "messenger" }
    @hub.call_viewed(wa.key)
    def @alerts.call_window_active? = false
    2.times { @hub.tick_calls }
    assert_equal [["incoming", ms.key]], opened
    assert_equal 2, @host.notices.size
    assert_equal [ms.key], @host.notices.select(&:revoked).map { |notice| notice.options[:action].last }
    @ms.events << event("ended")
    2.times { @hub.tick_calls }
    assert_equal 1, opened.size
  end

  def test_delayed_window_skips_silenced_or_expired_calls_and_respects_conferences
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    opened = []
    @host.define_singleton_method(:open) { |intent| opened << intent }
    Conference.active = true
    @wa.events << event
    @ms.events << event
    @hub.tick_calls
    assert_empty opened
    assert_equal 2, @host.notices.size
    wa = @hub.calls.list.find { |call| call.network == "whatsapp" }
    ms = @hub.calls.list.find { |call| call.network == "messenger" }
    @hub.call_action(wa.key, :silence)
    ms.time = @now - CallHistory::LIFETIME
    Conference.active = false
    2.times { @hub.tick_calls }
    assert_empty opened
    assert @host.notices.all?(&:revoked)
    assert_equal "ended", ms.state
    @wa.events << event("incoming", "c" * 32)
    @hub.tick_calls
    assert_equal [["incoming", @hub.calls.list.first.key]], opened
  ensure
    Conference.active = false
  end

  def test_reentrant_open_defers_the_replacement_invitation_until_the_next_tick
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    wa, ms, opened = @wa, @ms, []
    ended, incoming = event("answered"), event
    @host.define_singleton_method(:open) do |intent|
      opened << intent
      if opened.one?
        wa.events << ended
        ms.events << incoming
        hub.tick_calls
      end
    end
    @wa.events << event
    @hub.tick_calls
    assert_equal 1, opened.size
    assert_equal 1, @host.notices.size
    replacement = @hub.calls.list.find(&:incoming?)
    assert_equal "messenger", replacement.network
    assert_equal ["call", replacement.key], @host.notices.first.options[:action]
    2.times { @hub.tick_calls }
    assert_equal 2, opened.size
    assert_equal ["incoming", replacement.key], opened.last
    assert @host.notices.first.revoked
  end

  def test_reentrant_notice_delivery_revokes_the_handle_if_the_call_ends_during_delivery
    @hub.configure(NETWORKS.keys, false, false, foreground_calls: NETWORKS.keys)
    def @alerts.keyboard_input_idle? = false
    wa, ended = @wa, event("answered")
    @host.define_singleton_method(:notify_local) do |body, **options|
      notice = super(body, **options)
      if notices.one?
        hub.tick_calls
        wa.events << ended
        hub.tick_calls
      end
      notice
    end
    @wa.events << event
    @hub.tick_calls
    assert_equal 1, @host.notices.size
    assert @host.notices.first.revoked
    assert_equal "answered", @hub.calls.list.first.state
    assert_empty @hub.diagnostics.entries.select { |line| line.stage == :calls }
  end

  def test_upgrading_copies_existing_notification_choices_only_once
    @host.state = { "enabled" => NETWORKS.keys, "notifying" => ["whatsapp"] }
    hub = Hub.new(@host)
    assert_equal ["whatsapp"], hub.call_notifications
    hub.configure(NETWORKS.keys, false, true, call_notifications: [])
    assert_empty Hub.new(@host).call_notifications
  end

  def test_one_ringtone_for_two_calls_stops_on_last_silence_and_disconnect
    player = Struct.new(:volume, :starts, :stops) do
      def opened? = true
      def play = self.starts += 1
      def close = self.stops += 1
    end.new(nil, 0, 0)
    alerts = @hub.instance_variable_get(:@call_alerts)
    def alerts.readconfig(*) = "100"
    def alerts.getsound(name) = name == "ringing" ? "sample" : nil
    alerts.define_singleton_method(:open_call_sound) { |_, _| player }
    @ms.events << event
    @wa.events << event
    3.times { @hub.tick_calls }
    assert_equal 1, player.starts
    @hub.call_action(@hub.calls.list.first.key, :silence)
    assert_equal 0, player.stops
    @hub.call_action(@hub.calls.list.last.key, :silence)
    assert_equal 1, player.stops
    @wa.events << event("incoming", "f" * 32)
    @hub.tick_calls
    assert_equal 2, player.starts
    @hub.disconnect
    assert_equal 2, player.stops
    assert @host.notices.all?(&:revoked)
  end

  def test_dnd_stops_ringing_but_message_mute_does_not_and_silent_call_cannot_mask_another
    @hub.configure(NETWORKS.keys, false, false, sounds: { "whatsapp_ring" => nil, "messenger_ring" => "new" })
    player = Struct.new(:volume, :starts, :stops) do
      def opened? = true
      def play = self.starts += 1
      def close = self.stops += 1
    end.new(nil, 0, 0)
    def @alerts.readconfig(*) = "60"
    def @alerts.getsound(name) = name == "new" ? "sample" : nil
    @alerts.define_singleton_method(:open_call_sound) { |_, _| player }
    EltenAPI::UI.muted = true
    @wa.events << event
    @hub.tick_calls
    assert_equal 0, player.starts
    @ms.events << event
    2.times { @hub.tick_calls }
    assert_equal 1, player.starts
    assert_in_delta 0.3, player.volume
    EltenAPI::UI.calls_muted = true
    @hub.tick_calls
    assert_equal 1, player.stops
    assert @host.notices.all?(&:default_suppressed?)
    refute @host.notices.any?(&:revoked)
    @wa.events << event("answered")
    @ms.events << event("ended")
    @hub.tick_calls
    EltenAPI::UI.calls_muted = false
    @hub.tick_calls
    assert_equal 1, player.starts
  end

  def test_failed_sound_device_does_not_close_the_session
    alerts = @hub.instance_variable_get(:@call_alerts)
    def alerts.readconfig(*) = "80"
    def alerts.getsound(*) = raise("fixture")
    @wa.events << event
    @hub.tick_calls
    assert @hub.connected?
    assert_equal 1, @host.notices.size
    assert_equal :ringtone, @hub.diagnostics.entries.last.stage
    assert_match(/module=whatsapp .*point=call_ringtone audio_stage=open_output .*exception=RuntimeError/, @hub.diagnostics.report)
    refute_includes @hub.diagnostics.report, "fixture"
  end

  def test_failed_outgoing_ringback_and_cleanup_preserve_both_causes_once
    ringback = CallRingback.new(@hub.diagnostics, nil)
    player = Object.new
    def player.volume=(_value)
      raise IOError, "private-level"
    end
    def player.close = raise(ArgumentError, "private-close")
    ringback.instance_variable_set(:@player, player)
    2.times { ringback.update }
    report = @hub.diagnostics.report
    assert_match(/point=call_ringback audio_stage=volume .*exception=IOError/, report)
    assert_match(/point=call_ringback audio_stage=close .*exception=ArgumentError/, report)
    assert_equal 1, @hub.diagnostics.entries.count { |entry| entry.stage == :ringtone }
    refute_match(/private-level|private-close/, report)
  end

  def test_hidden_chat_does_not_ring
    @hub.remove(@chat)
    @wa.events << event
    @hub.tick_calls
    assert_empty @host.notices
    call = @hub.calls.list.first
    assert_equal @chat, @hub.call_chat(call)
    refute_includes @screen.send(:actions, call), :thread
    @hub.inbox.restore(@chat)
    assert_includes @screen.send(:actions, call), :thread
  end
end
