class MessengerProbeTest < Minitest::Test
  include Communicator

  # In-memory protocol peer. Retain the original references to test erasure,
  # but never copy the submitted credentials into the simulated session.
  class Pipe
    METHODS = %w[device email sms totp whatsapp].freeze
    attr_reader :closed, :requests, :channel
    attr_accessor :account, :challenge, :needs_pin, :login_failure, :retry_channel
    attr_accessor :reaction_events
    attr_reader :message

    def initialize(storage)
      @storage, @requests = storage, []
      @account, @challenge, @needs_pin = "test-owner", "method", true
      @unread = 1
      @message = { "id" => "recent", "time" => 1_720_000_010, "text" => "Próba", "sender" => "Jan",
        "unread" => true, "mine" => false, "reply_to" => "older", "can_react" => true }
    end

    def close = @closed = true
    def drain_calls = []
    def ops = @requests.map { |r| r.fetch("op") }

    def call(request, token, **)
      token.raise_if_cancelled!
      raise "closed" if @closed
      @requests << request
      case request.fetch("op")
      when "hello"
        { "ok" => true, "library" => "messagix", "protocol" => 1, "version" => Communicator::MessengerBuild::VERSION,
          "live" => true, "e2ee" => true }
      when "start"
        @profile = request.fetch("profile")
        { "step" => "credentials" }
      when "resume"
        @profile = request.fetch("profile")
        raise Communicator::Failure.new(:browser_required) if @challenge == "browser"
        raise Communicator::Failure.new(:expired) unless @storage[@profile] == @account
        { "step" => "ready" }
      when "credentials"
        raise Communicator::Failure.new(@login_failure) if @login_failure
        unless request["username"] == "sample@example.test" && request["password"] == "discard-secret"
          raise Communicator::Failure.new(:credentials)
        end
        raise Communicator::Failure.new(:browser_required) if @challenge == "browser"
        { "step" => @challenge, "methods" => METHODS }
      when "method"
        @channel = request.fetch("method").dup
        case @channel
        when "device" then { "step" => "device", "number" => "42" }
        when "browser" then { "step" => "browser" }
        when "choice" then { "step" => "choice", "choices" => %w[19 42 73] }
        else { "step" => "code", "channel" => @channel }
        end
      when "poll", "code"
        if request["op"] == "code"
          expected = "004136"
          if @retry_channel && request["code"] != expected
            return { "step" => "code", "retry" => true, "channel" => @retry_channel }
          end
          raise Communicator::Failure.new(:invalid_code) unless request["code"] == expected
        end
        @storage[@profile] = @account
        { "step" => "ready" }
      when "snapshot"
        raise "no session" unless @storage.key?(@profile)
        events, @reaction_events = @reaction_events, []
        { "account" => @account, "needs_pin" => @needs_pin, "reaction_events" => events, "items" => [
          { "id" => "chat", "title" => "Rozmowa", "time" => @message["time"], "preview" => @message["id"],
            "last_sender" => "Jan", "last_mine" => false, "preview_text" => @message["text"], "unread" => @unread }
        ] }
      else
        raise "wrong owner" unless request["account"] == @account
        if request["op"] == "restore_history"
          raise Communicator::Failure.new(:history_pin) unless request.fetch("pin") == "012379"
          @needs_pin = false
          return { "restored" => true }
        end
        raise "wrong chat" unless request["chat"] == "chat"
        case request["op"]
        when "history"
          history = [@message]
          history << { "id" => "older", "sender" => "Ja", "text" => "Test", "time" => 1_720_000_000,
            "mine" => true, "status" => "READ" } unless @needs_pin
          { "items" => history }
        when "read"
          @unread = 0
          @message["unread"] = false
          { "unread" => 0 }
        when "info" then { "message" => @message }
        when "send" then { "id" => "sent" }
        when "react" then { "id" => request["id"] }
        else raise "Unexpected operation"
        end
      end
    end
  end

  def test_messenger_diagnostics_distinguish_credentials_from_beeper_tokens
    log = Communicator::Diagnostics.new
    log.record(:ms_login, :credentials)
    log.record(:download, :media_network)
    report = log.report
    assert_includes report, "stage=ms_login result=credentials"
    refute_includes report, "module=beeper"
    refute_includes report, "module=whatsapp"
  end

  def test_messenger_call_actions_follow_the_account_and_last_encrypted_snapshot
    pipe = CallTest::HandoffPipe.new
    pipe.voice_codec = "pcm48"
    token = EltenAPI::Tasks::CancellationToken.new
    client = Messenger.new(pipe, Diagnostics.new)
    client.start("f" * 64, true, token)
    refresh = proc { client.snapshot(["messenger"], 40, token).chats.first }
    chat = refresh.call
    now = Time.now.to_i
    invite = CallHistory.new.receive("messenger", { "event" => "call", "state" => "incoming", "time" => now,
      "id" => "b" * 64, "chat" => chat.id, "video" => false, "voice" => true, "rejectable" => true }, now)
    invite.chat_key = chat.key
    assert client.voice_target?(chat, invite)
    assert client.call_handoff?(chat, invite)
    { chat_key: ["messenger", "other", chat.id], network: "whatsapp", outgoing: true, state: "ended",
      id: nil, group: true }.each do |field, value|
      invalid = invite.dup.tap { |call| call[field] = value }
      refute client.voice_target?(chat, invalid), field
      refute client.call_handoff?(chat, invalid), field
      assert_raises(Failure) { client.reject_voice(chat, invalid, token) }
      assert_raises(Failure) { client.call_handoff(chat, invalid, token) }
    end
    video = invite.dup.tap { |call| call.video = true }
    assert client.voice_target?(chat, video)
    video.voice = false
    refute client.voice_target?(chat, video)
    assert client.call_handoff?(chat, video)
    pipe.encrypted = false
    refresh.call
    refute client.call_handoff?(chat, invite)
    refute client.voice_target?(chat, invite)
    pipe.encrypted = true
    pipe.group = true
    group = refresh.call
    refute client.call_handoff?(chat, invite)
    refute client.call_handoff?(group, invite)
    refute client.voice_target?(group, nil)
    assert client.call_handoff?(group, nil)
    client.close
    refute client.call_handoff?(group, nil)
    refute client.call_handoff?(chat, invite)
    assert_empty pipe.requests
  end

  def test_messenger_browser_requires_a_matching_group_for_an_invitation_outside_the_page
    pipe = CallTest::HandoffPipe.new
    token = EltenAPI::Tasks::CancellationToken.new
    client = Messenger.new(pipe, Diagnostics.new)
    client.start("f" * 64, true, token)
    client.snapshot(["messenger"], 40, token)
    now = Time.now.to_i
    invite = CallHistory.new.receive("messenger", { "event" => "call", "state" => "incoming", "time" => now,
      "id" => "b" * 64, "chat" => "251", "video" => true, "group" => true }, now)
    invite.chat_key = ["messenger", client.account.id, invite.chat]
    pipe.reply = { "chat" => "251", "group" => false }
    assert_equal :unavailable, assert_raises(Failure) { client.call_handoff(nil, invite, token) }.reason
    pipe.reply["group"] = true
    assert_equal "/messages/e2ee/t/42/", client.call_handoff(nil, invite, token)
    pipe.during_lookup = proc { client.close }
    assert_equal :unavailable, assert_raises(Failure) { client.call_handoff(nil, invite, token) }.reason
  end

  def test_messenger_poll_requires_current_membership_and_an_explicit_unencrypted_group
    row = { "id" => "20", "group" => true, "title" => "Grupa", "time" => 1, "unread" => 0,
      "poll_chat" => true, "e2ee" => false }
    items = [row]
    reply = { "ok" => true, "chat" => "20", "account" => "10" }
    sent = []
    pipe = Object.new
    pipe.define_singleton_method(:call) do |request, _, **|
      next({ "account" => "10", "items" => items }) if request["op"] == "snapshot"
      sent << request
      reply
    end
    pipe.define_singleton_method(:close) {}
    source = Messenger.new(pipe, Diagnostics.new)
    refresh = proc { source.snapshot(["messenger"], 40, nil).chats.first }
    chat = refresh.call
    assert source.poll_supported?(chat)
    refute source.poll_supported?(chat.with(account: chat.account.with(id: "11")))
    refute source.poll_supported?(chat.with(readonly: true))
    options = ["Łódź", "Kraków"]
    assert source.send_poll(chat, "Dokąd?", options, nil)
    assert_equal [{ "op" => "send_poll", "account" => "10", "chat" => "20", "text" => "Dokąd?", "options" => options }], sent
    assert_equal :format, assert_raises(Failure) { source.send_poll(chat, "a" * 201, options, nil) }.reason
    assert_equal :format, assert_raises(Failure) { source.send_poll(chat, "?", options, nil, multiple: false) }.reason
    assert_equal :format, assert_raises(Failure) { source.send_poll(chat, "?", ["Łódź", " łódź"], nil) }.reason
    [[row, row], [row.except("e2ee")], [row.merge("e2ee" => true)], [row.merge("group" => false)],
     [row.except("poll_chat")], [row.merge("readonly" => true)], []].each do |bad|
      items = bad
      refresh.call
      refute source.poll_supported?(chat)
      assert_equal :unavailable, assert_raises(Failure) { source.send_poll(chat, "Dokąd?", options, nil) }.reason
    end
    assert_equal 1, sent.size
    items = [row]
    refresh.call
    reply["chat"] = "21"
    assert_equal :uncertain, assert_raises(Failure) { source.send_poll(chat, "Dokąd?", options, nil) }.reason
    assert_equal 2, sent.size
    source.close
    refute source.poll_supported?(chat)
  end

  def setup
    Session.token = "sample-session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = MessengerVerificationTest::Screen.new(@host)
    @storage = storage = {}
    @hub.define_singleton_method(:saved_messenger?) { storage.key?(Messenger.profile) }
    @hub.define_singleton_method(:saved_whatsapp?) { false }
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    Form.steps = []
  end

  def teardown
    @hub.disconnect
    Form.steps = []
  end

  def test_messenger_typed_attachments_keep_the_account_and_propagate_misclassification
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    original = pipe.method(:call)
    sent = []
    pipe.define_singleton_method(:call) do |frame, token, **options|
      next original.call(frame, token, **options) unless frame["op"] == "document"
      sent << frame.slice("chat", "account", "media_kind", "name")
      raise Communicator::Failure.new(:media_kind_unsupported) if sent.size == 4
      { "ok" => true, "id" => "accepted" }
    end
    image = Document.new("Sample.jpeg", "simulated")
    @hub.send_document(chat, image.as_media(:image))
    @hub.send_document(chat, image)
    @hub.send_document(chat, Document.new("Clip.mp4", "simulated").as_media(:video))
    error = assert_raises(Failure) { @hub.send_document(chat, image) }
    assert_equal :media_kind_unsupported, error.reason
    assert_equal :media_kind_unsupported, MessengerPipe::ERRORS["media_kind_unsupported"]
    assert_equal %w[image document video document], sent.map { |request| request.fetch("media_kind", "document") }
    assert_equal [chat.id], sent.map { |request| request["chat"] }.uniq
    assert_equal [chat.account.id], sent.map { |request| request["account"] }.uniq
    assert_match(/Nie wysłano wiadomości/, View.new(@host).error_text(error.reason))
    refute_match(/Sample\.jpeg|Clip\.mp4|simulated/, @hub.diagnostics.report)
  end

  def test_messenger_timer_and_receipt_share_one_trace_without_polling_noise
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    clock = 0.0
    thread = ThreadView.new(@hub, View.new(@host), chat)
    thread.define_singleton_method(:now) { clock }
    @hub.define_singleton_method(:monotonic) { clock }
    Form.steps = [proc do |form|
      form.fields.first.trigger(:focus)
      12.times { clock += 0.25; form.timer.call }
      assert_equal 1, @hub.diagnostics.report.lines.grep(/point=read_timer /).size
      refute pipe.requests.any? { |request| request["op"] == "read" }
      8.times { clock += 0.25; form.timer.call }
      form.cancel_button.press
    end]
    thread.run
    assert_equal 1, pipe.requests.count { |request| request["op"] == "read" && request["single"] }
    log = @hub.diagnostics
    start = log.report.lines.find { |line| line.include?("result=start point=read_timer") }
    trace = log.operation(start[/ op=(\S+)/, 1]).join("\n")
    assert_match(/reason=focus delay_ms=3000/, trace)
    assert_match(/trigger=timer reason=threshold elapsed_ms=3250 remaining_ms=0/, trace)
    %w[read_check read_queue read_apply read_display].each { |name| assert_includes trace, "point=#{name}" }
    refute_includes trace, chat.title
    refute_includes trace, "sample-session"
  end

  def unread_group_with_older_row
    pipe = login_with("device")
    pipe.define_singleton_method(:call) do |request, token, **options|
      result = super(request, token, **options)
      result.fetch("items").first.merge!("group" => true) if request["op"] == "snapshot"
      result["cursor"] = "private-cursor" if request["op"] == "history"
      result
    end
    @hub.refresh
    chat = @hub.inbox.visible.first
    assert chat.group
    @hub.diagnostics.mark_fragment
    [pipe, chat]
  end

  def with_group_timer(chat)
    clock = 0.0
    @hub.define_singleton_method(:monotonic) { clock }
    thread = ThreadView.new(@hub, @view, chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      assert_equal "recent", list.keys.fetch(list.index)
      list.trigger(:focus)
      assert list.options_menu.shortcuts.key?("w")
      tick = proc { |count| count.times { clock += 0.25; form.timer.call } }
      yield list, tick
      form.cancel_button.press
    end]
    thread.run
    trial = @hub.diagnostics.fragment.rows.join("\n")
    assert_match(/result=start point=read_timer .*reason=focus .*unread=true .*group=true latest=true newest_first=/, trial)
    refute_match(/private-cursor|CRITICAL/, trial)
    trial
  end

  def test_group_refocus_keeps_the_first_start_and_requires_more_than_three_seconds
    pipe, chat = unread_group_with_older_row
    trial = with_group_timer(chat) do |list, tick|
      tick.call(4)
      list.trigger(:focus)
      tick.call(8)
      refute_includes pipe.ops, "read"
      tick.call(1)
      assert_equal 1, pipe.ops.count("read")
      tick.call(1)
    end
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    assert_equal 1, trial.lines.grep(/result=start point=read_timer /).size
    assert_match(/result=resumed point=read_timer .*reason=focus elapsed_ms=1000 remaining_ms=2000/, trial)
    assert_includes trial, "reason=threshold elapsed_ms=3250 remaining_ms=0"
  end

  def test_group_older_row_preserves_elapsed_time_but_only_the_message_can_send_a_receipt
    pipe, chat = unread_group_with_older_row
    trial = with_group_timer(chat) do |list, tick|
      tick.call(2)
      list.index = list.keys.index(:older)
      list.trigger(:move)
      list.trigger(:focus)
      tick.call(14)
      assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
      refute_includes pipe.ops, "read"
      list.index = list.keys.index("recent")
      list.trigger(:move)
      refute_includes pipe.ops, "read"
      tick.call(1)
      assert_equal 1, pipe.ops.count("read")
      tick.call(1)
    end
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    assert_equal 1, pipe.requests.count { |r| r["op"] == "read" && r["single"] && r["id"] == "recent" }
    assert_match(/result=pending point=read_timer .*reason=older_row elapsed_ms=500 remaining_ms=2500 .*read_event=move group=true/, trial)
    assert_match(/result=pending point=read_timer .*reason=older_row .*read_event=focus group=true/, trial)
    refute_match(/reason=older_row .*read_event=timer/, trial)
    assert_match(/result=resumed point=read_timer .*reason=move elapsed_ms=4000 remaining_ms=0/, trial)
    assert_includes trial, "reason=threshold elapsed_ms=4250 remaining_ms=0"
    timers = trial.lines.grep(/result=(start|pending|resumed|completed) point=read_timer /)
    trace = timers.first[/ trace=(\S+)/, 1]
    assert trace
    assert_equal [trace], timers.map { |line| line[/ trace=(\S+)/, 1] }.uniq
  end

  def test_group_focus_return_before_threshold_keeps_the_time_until_close
    pipe, chat = unread_group_with_older_row
    trial = with_group_timer(chat) do |list, tick|
      tick.call(2)
      list.index = list.keys.index(:older)
      list.trigger(:move)
      tick.call(2)
      list.index = list.keys.index("recent")
      list.trigger(:focus)
      tick.call(2)
    end
    refute_includes pipe.ops, "read"
    assert_equal 1, @hub.inbox.chats.fetch(chat.key).unread
    assert_match(/result=resumed point=read_timer .*reason=focus elapsed_ms=1000 remaining_ms=2000/, trial)
    assert_includes trial, "reason=thread_closed elapsed_ms=1500 remaining_ms=1500"
  end

  def test_group_selecting_another_message_discards_the_time_saved_on_the_older_row
    pipe, chat = unread_group_with_older_row
    pipe.needs_pin = false # The fixture now also has an actual message with the string key "older".
    trial = with_group_timer(chat) do |list, tick|
      tick.call(2)
      list.index = list.keys.index(:older)
      list.trigger(:move)
      tick.call(14)
      list.index = list.keys.index("older")
      list.trigger(:move)
      tick.call(1)
      list.index = list.keys.index("recent")
      list.trigger(:move)
      tick.call(12)
      refute_includes pipe.ops, "read"
      tick.call(1)
      assert_equal 1, pipe.ops.count("read")
      tick.call(1)
    end
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    assert_match(/result=start point=read_timer .*reason=move .*group=true latest=false/, trial)
    assert_match(/result=start point=read_timer .*reason=move .*group=true latest=true/, trial)
    assert_includes trial, "reason=threshold elapsed_ms=3250 remaining_ms=0"
  end

  def test_group_enter_sends_a_single_receipt_immediately_even_after_older_row
    pipe, chat = unread_group_with_older_row
    thread = ThreadView.new(@hub, @view, chat)
    thread.define_singleton_method(:now) { 0.0 }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      list.index = list.keys.index(:older)
      list.trigger(:move)
      refute_includes pipe.ops, "read"
      list.index = list.keys.index("recent")
      list.trigger(:move)
      list.trigger(:select)
      assert_equal 1, pipe.requests.count { |r| r["op"] == "read" && r["single"] }
      @hub.tick
      assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
      form.cancel_button.press
      form.cancel_button.press
    end]
    thread.run
    assert_equal 1, pipe.ops.count("read")
    trial = @hub.diagnostics.fragment.rows.join("\n")
    assert_match(/point=read_timer .*trigger=enter reason=explicit_read elapsed_ms=0/, trial)
    assert_match(/point=read_check trigger=enter .*through=1/, trial)
    refute_match(/reason=threshold|private-cursor|CRITICAL/, trial)
  end

  def test_group_ctrl_w_on_a_message_sends_one_message_receipt_without_waiting
    pipe, chat = unread_group_with_older_row
    trial = with_group_timer(chat) do |list, tick|
      list.options_menu.shortcuts.fetch("w").call
      tick.call(1)
      assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
      tick.call(14)
    end
    reads = pipe.requests.select { |r| r["op"] == "read" }
    assert_equal [["recent", true]], reads.map { |r| r.values_at("id", "single") }
    assert_match(/point=read_check trigger=menu_or_shortcut .*through=1/, trial)
  end

  def test_group_ctrl_w_in_the_inbox_and_widget_sends_a_whole_thread_receipt
    pipe, chat = unread_group_with_older_row
    [:inbox, :widget].each do |surface|
      if surface == :widget
        pipe.instance_variable_set(:@unread, 1)
        pipe.message["unread"] = true
        @hub.refresh
      end
      menu = TestMenu.new
      InboxView.new(@view, @host).context_menu(menu, chat.key, widget: surface == :widget) do |command, trigger|
        @view.dispatch(command, surface: surface, trigger: trigger)
      end
      menu.shortcuts.fetch("w").call
      assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
      trial = @hub.diagnostics.fragment.rows.join("\n")
      assert_includes trial, "result=start action=read surface=#{surface} trigger=menu_or_shortcut"
      refute_match(/private-cursor|CRITICAL/, trial)
    end
    reads = pipe.requests.select { |r| r["op"] == "read" }
    assert_equal 2, reads.size
    assert reads.all? { |r| r["id"] == "recent" && !r["single"] }
  end

  def test_group_read_sync_traces_reappearing_unread_on_the_same_messenger_boundary
    pipe = login_with("device")
    pipe.define_singleton_method(:call) do |request, token, **options|
      result = super(request, token, **options)
      if request["op"] == "snapshot"
        result.fetch("items").first.merge!("group" => true, "unread" => 1)
      end
      result
    end
    @hub.refresh
    chat = @hub.inbox.visible.first
    assert chat.group
    message = @hub.history(chat).items.fetch(0)
    log = @hub.diagnostics
    log.mark_fragment
    @hub.visit_message(chat, message) { |ok| assert ok }
    @hub.tick
    assert_equal 0, @hub.inbox.chats.fetch(chat.key).unread
    @hub.refresh
    assert_equal chat, @hub.inbox.chats.fetch(chat.key)
    rows = log.fragment.rows
    applied = rows.find { |row| row.match?(/result=ok point=read_apply .*remaining=0 applied=true/) }
    assert applied
    sync = rows.find { |row| row.match?(/result=unconfirmed point=read_sync .*reason=unread_again/) }
    assert sync
    trace = applied[/ trace=(\S+)/, 1]
    assert trace
    assert_equal trace, sync[/ trace=(\S+)/, 1]
    refute_includes sync, chat.title
    refute_includes sync, message.id
  end

  def choose(index)
    Form.steps << proc do |form|
      list = form.fields.first
      list.index = index
      list.trigger(:select)
    end
  end

  def confirm_step
    Form.steps << proc { |form| form.accept_button.press }
  end

  def login_form(*pipes)
    @hub.define_singleton_method(:connect_messenger) do |&block|
      pipe = pipes.shift || raise("Unexpected connection attempt")
      super(Communicator::Messenger.new(pipe, diagnostics), &block)
    end
    login = MessengerLoginTest::Login.new(@hub, @view)
    login.confirmations << true
    login.confirmations << true unless @hub.saved_messenger?
    login.confirmations << false
    login.inputs.push(+"sample@example.test", +"discard-secret") unless @hub.saved_messenger?
    login
  end

  def test_remote_read_reaches_older_pages_when_the_chat_revision_is_unchanged
    login_with("device")
    chat = @hub.inbox.visible.first.with(revision: 1, unread: 2)
    last = @hub.history(chat).items.fetch(0).with(mine: false, unread: true)
    older = last.with(id: "earlier", time: last.time - 1)
    watch = LiveHistory.new(chat, [older, last], "cursor")
    client = @hub.thread_source(chat.key)
    client.define_singleton_method(:history) { |*| Page.new([last.with(unread: false)], "page") }
    sources = Connections.new(messenger: client)
    token = EltenAPI::Tasks::CancellationToken.new
    partial = watch.fetch(sources, Snapshot.new([chat.with(unread: 1)], [], false), token)
    assert_equal [true, false], partial.items.map(&:unread)
    read = watch.fetch(sources, Snapshot.new([chat.with(unread: 0)], [], false), token)
    assert_equal [false, false], read.items.map(&:unread)
    assert_equal "cursor", read.cursor
  end

  def login_with(channel, code = +"004136")
    pipe = Pipe.new(@storage)
    login = login_form(pipe)
    choose(Pipe::METHODS.index(channel))
    choose(0) if channel == "email"
    if channel == "device"
      confirm_step
    else
      @view.inputs << code
    end
    login.run
    assert @hub.messenger?
    assert_equal channel, pipe.channel
    assert_empty Form.steps
    pipe
  end

  def assert_no_secrets(pipe)
    pipe.requests.each do |request|
      %w[username password code pin].each { |key| assert_empty request[key] if request.key?(key) }
    end
    report = @hub.diagnostics.report
    %w[sample@example.test discard-secret 004136 456789 012379].each { |secret| refute_includes report, secret }
    refute_includes report, Messenger.profile
  end

  def test_login_via_each_offered_method_clears_inputs_and_protects_diagnostics
    Pipe::METHODS.each do |method|
      @storage.clear
      code = +"004136"
      pipe = login_with(method, code)
      assert_equal ["hello", "start", "credentials", "method", method == "device" ? "poll" : "code", "snapshot"], pipe.ops
      assert_empty code unless method == "device"
      assert_no_secrets(pipe)
      assert_empty @view.urls
      assert @hub.saved_messenger?
      @hub.detach("messenger")
      assert pipe.closed
    end
  end

  def test_rejected_code_is_cleared_even_on_failure
    pipe = Pipe.new(@storage)
    login = login_form(pipe)
    choose(Pipe::METHODS.index("sms"))
    @view.inputs << +"456789"
    assert_equal :invalid_code, assert_raises(Failure) { login.run }.reason
    refute @hub.messenger?
    assert pipe.closed
    assert_empty @storage
    assert_no_secrets(pipe)
  end

  def test_rejected_credentials_and_network_failure_go_back_to_the_selected_login
    first, second, third = Array.new(3) { Pipe.new(@storage) }
    second.login_failure = :offline
    login = login_form(first, second, third)
    login.inputs[1] = +"typo"
    login.inputs.push(+"sample@example.test", +"password2", +"sample@example.test", +"discard-secret")
    choose(Pipe::METHODS.index("device"))
    confirm_step
    login.run
    assert @hub.messenger?
    assert_equal 1, login.prompts.grep(/nieoficjalny/).size
    assert_equal 1, login.prompts.grep(/próbę włamania/).size
    assert_match(/odrzuciła dane logowania/, login.notices[0])
    assert_match(/nie odpowiada/, login.notices[1])
    assert_equal 6, login.fields.size
    login.fields.each_slice(2).with_index do |(user, pass), index|
      assert_equal index > 0, user.last[:select_all]
      assert_equal index.zero? ? "" : "sample@example.test", user.last[:text]
      refute pass.last.key?(:text)
      assert pass.last[:secret]
    end
    assert_empty login.inputs
    [first, second].each do |pipe|
      assert_equal %w[hello start credentials], pipe.ops
      assert pipe.closed
      assert_no_secrets(pipe)
    end
    assert_equal %w[hello start credentials method poll snapshot], third.ops
    assert_no_secrets(third)
    assert_equal [:credentials, :offline], @hub.diagnostics.entries.select { |e| e.stage == :ms_login }.map(&:result) - [:ok, :start]
  end

  def test_escape_from_reopened_login_never_resubmits_credentials
    first, second = Array.new(2) { Pipe.new(@storage) }
    first.login_failure = :timeout
    login = login_form(first, second)
    login.inputs << nil
    login.run
    assert_empty login.inputs
    assert_equal %w[hello start], second.ops
    assert first.closed
    assert second.closed
    assert_empty @storage
    refute @hub.messenger?
  end

  def test_terminal_errors_do_not_restart_the_login
    %i[rate_limited account_suspended sms_unavailable interrupted storage denied busy encryption expired].each do |reason|
      pipe = Pipe.new(@storage)
      pipe.login_failure = reason
      login = login_form(pipe)
      assert_equal reason, assert_raises(Failure) { login.run }.reason
      assert_equal %w[hello start credentials], pipe.ops
      assert pipe.closed
      assert_no_secrets(pipe)
    end
  end

  def test_error_after_credentials_cannot_reopen_them_when_the_session_was_saved
    pipe = Pipe.new(@storage)
    pipe.login_failure = :offline
    login = login_form(pipe)
    login.inputs[1] = proc { @storage[Messenger.profile] = "test-owner"; +"discard-secret" }
    assert_equal :offline, assert_raises(Failure) { login.run }.reason
    assert pipe.closed
    assert @hub.saved_messenger?
    assert_no_secrets(pipe)
  end

  def test_account_change_at_error_message_stops_the_retry
    pipe = Pipe.new(@storage)
    pipe.login_failure = :credentials
    login = login_form(pipe)
    login.define_singleton_method(:alert) { |_| Session.token = "changed" }
    login.run
    assert pipe.closed
    assert_equal 2, login.fields.size
    refute @hub.messenger?
    assert_empty @storage
  end

  def test_retry_requested_by_messenger_asks_only_for_a_fresh_code
    pipe = Pipe.new(@storage)
    pipe.retry_channel = "email"
    login = login_form(pipe)
    choose(Pipe::METHODS.index("email"))
    choose(0)
    @view.inputs.push(+"456789", +"004136")
    login.run
    assert @hub.messenger?
    assert_equal %w[hello start credentials method code code snapshot], pipe.ops
    assert_equal ["Messenger. Kod z e-maila"] * 2, @view.prompts.map(&:first)
    assert_equal 1, @view.alerts.grep(/Nieprawidłowy kod/).size
    assert_equal [:invalid_code, :ok], @hub.diagnostics.entries.select { |e| e.stage == :ms_confirm }.map(&:result).last(4) - [:start]
    assert_empty @view.inputs
    assert_no_secrets(pipe)
  end

  def test_escape_from_a_repeated_code_closes_the_attempt
    pipe = Pipe.new(@storage)
    pipe.retry_channel = "totp"
    login = login_form(pipe)
    choose(Pipe::METHODS.index("totp"))
    @view.inputs.push(+"456789", nil)
    login.run
    assert_equal %w[hello start credentials method code], pipe.ops
    assert_empty @view.inputs
    assert pipe.closed
    assert_empty @storage
    assert_no_secrets(pipe)
  end

  def test_retry_on_a_different_channel_is_rejected
    pipe = Pipe.new(@storage)
    pipe.retry_channel = "email"
    login = login_form(pipe)
    choose(Pipe::METHODS.index("sms"))
    @view.inputs << +"456789"
    assert_equal :format, assert_raises(Failure) { login.run }.reason
    assert_equal %w[hello start credentials method code], pipe.ops
    assert pipe.closed
    assert_no_secrets(pipe)
  end

  def test_session_change_between_prompt_and_submission_blocks_credentials_and_code
    %w[credentials code].each do |at|
      pipe = Pipe.new(@storage)
      user, password, code = +"sample@example.test", +"discard-secret", +"004136"
      failure = assert_raises(Failure) do
        @hub.connect_messenger(Messenger.new(pipe, @hub.diagnostics)) do |step|
          Session.token = "changed-#{at}" if step["step"] == at
          case step["step"]
          when "credentials" then { "username" => user, "password" => password }
          when "method" then +"sms"
          when "code" then code
          end
        end
      end
      assert_equal :interrupted, failure.reason
      refute_includes pipe.ops, at
      assert_empty user
      assert_empty password
      assert_empty code if at == "code"
      assert pipe.closed
      assert_empty @storage
      refute @hub.messenger?
    end
  end

  def test_browser_confirmation_requires_retry_and_never_polls_as_success
    pipe = Pipe.new(@storage)
    pipe.challenge = "browser"
    second = Pipe.new(@storage)
    login = login_form(pipe, second)
    login.inputs << nil
    confirm_step
    login.run
    assert_equal %w[hello start credentials], pipe.ops
    assert_match(/module=messenger .*result=pending point=auth_browser auth_field=credentials phase=response handled=true/, @hub.diagnostics.report)
    assert_equal %w[hello start], second.ops
    assert second.closed
    assert_equal "sample@example.test", login.fields.last.last[:text]
    assert_empty @view.urls
    refute @hub.messenger?
    assert pipe.closed
    assert_empty @storage
    assert_no_secrets(pipe)
  end

  def test_facebook_confirmation_retries_only_the_saved_session_on_request
    @storage[Messenger.profile] = "test-owner"
    first, second = Array.new(2) { Pipe.new(@storage) }
    first.challenge = "browser"
    login = login_form(first, second)
    Form.steps << proc do |form|
      assert_equal "Wznów połączenie", form.accept_button.label
      assert_empty second.ops
      form.accept_button.press
    end
    login.run
    assert first.closed
    assert_equal %w[hello resume], first.ops
    assert_includes @hub.diagnostics.report, "point=auth_browser auth_field=browser restored=true phase=response handled=true"
    assert_equal %w[hello resume snapshot], second.ops
    assert @hub.messenger?
    assert_empty login.fields
    assert_empty login.prompts.grep(/próbę włamania/)
  end

  def test_first_message_after_transport_failure_is_uncertain_without_retry
    pipe = Object.new
    calls = 0
    pipe.define_singleton_method(:call) do |*, **|
      calls += 1
      raise Communicator::Failure.new(:offline)
    end
    client = Messenger.new(pipe, @hub.diagnostics)
    client.instance_variable_set(:@account, Account.new("messenger", "private-account", ""))
    recipient = Struct.new(:network, :id).new("messenger", "private-recipient")
    failure = assert_raises(Failure) { client.start_chat(recipient, "private-text", EltenAPI::Tasks::CancellationToken.new) }
    assert_equal :uncertain, failure.reason
    assert_equal 1, calls
    report = @hub.diagnostics.report
    assert_match(/module=messenger .*result=uncertain point=send_result action=new_chat phase=response reason=offline handled=true retry=false/, report)
    refute_match(/private-account|private-recipient|private-text/, report)
  end

  def test_cancelled_facebook_confirmation_does_not_retry_the_saved_session
    @storage[Messenger.profile] = "test-owner"
    first = Pipe.new(@storage)
    first.challenge = "browser"
    login = login_form(first)
    Form.steps << proc { |form| form.cancel_button.press }
    login.run
    assert_equal %w[hello resume], first.ops
    assert first.closed
    refute @hub.messenger?
    assert_empty login.fields
    assert @hub.saved_messenger?
  end

  def test_rejected_session_after_facebook_confirmation_never_requests_a_password
    @storage[Messenger.profile] = "expired"
    first, second = Array.new(2) { Pipe.new(@storage) }
    first.challenge = "browser"
    login = login_form(first, second)
    confirm_step
    assert_equal :expired, assert_raises(Failure) { login.run }.reason
    assert_equal %w[hello resume], second.ops
    assert second.closed
    refute @hub.messenger?
    assert_empty login.fields
  end

  def test_resume_uses_only_the_saved_profile_and_a_rejected_resume_does_not_prompt_for_passwords
    first = login_with("email")
    @hub.detach("messenger")
    assert first.closed
    assert_equal({ Messenger.profile => "test-owner" }, @storage)
    pipe = Pipe.new(@storage)
    login = login_form(pipe)
    login.run
    assert @hub.messenger?
    assert_empty login.fields
    assert_equal %w[hello resume snapshot], pipe.ops
    assert_equal Messenger.profile, pipe.requests[1]["profile"]
    @hub.detach("messenger")
    @storage[Messenger.profile] = "expired"
    pipe = Pipe.new(@storage)
    login = login_form(pipe)
    assert_equal :expired, assert_raises(Failure) { login.run }.reason
    assert_empty login.fields
    assert_equal %w[hello resume], pipe.ops
    refute @hub.messenger?
    assert pipe.closed
  end

  def test_messenger_group_sent_confirmation_and_recovery
    pipe = login_with("device")
    pipe.define_singleton_method(:call) do |request, token, **options|
      result = super(request, token, **options)
      case request["op"]
      when "snapshot"
        result["items"].first.merge!("group" => true, "e2ee" => false)
      when "history"
        if ops.include?("send")
          result["items"] << { "id" => "sent", "time" => 1_720_000_011, "mine" => true,
            "text" => "Test wiadomości grupowej", "sender" => "Ja", "status" => "SENT" }
        end
        result["recent_failed"] = true if request["refresh"]
      end
      result
    end
    @hub.refresh
    chat = @hub.inbox.visible.first
    assert chat.group
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    Form.steps = [proc do |form|
      list, editor, voice = form.fields
      editor.set_text("Test wiadomości grupowej")
      submit = form.fields.fetch(form.fields.index(voice) + 1)
      assert_equal "Wyślij", submit.header
      submit.press
      assert_equal "Wysłano.", screen.notice
      assert_equal "", editor.text
      assert_equal 1, list.options.grep(/Test wiadomości grupowej/).size
      assert_equal 0, pipe.requests.count { |r| r["refresh"] }
      list.options_menu.choose(/^Odśwież wiadomości$/)
      assert_includes screen.notice, "lokalną historię"
      assert_equal 1, pipe.requests.count { |r| r["refresh"] && r["op"] == "history" }
      assert_equal 1, list.options.grep(/Test wiadomości grupowej/).size
      assert_equal 1, pipe.ops.count("send")
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
    log = @hub.diagnostics
    (Diagnostics::LIMIT + 1).times { log.record(:poll, :ok) }
    report = log.report
    assert_includes report, "stage=ms_text"
    assert_includes report, "stage=ms_visible"
    assert_includes report, "stage=ms_recent"
    refute_includes report, "Test wiadomości grupowej"
    log.clear
    refute_includes log.report, "stage=ms_text"
  end

  def test_messenger_send_without_confirmation_keeps_text_without_retry
    pipe = login_with("device")
    pipe.define_singleton_method(:call) do |request, token, **options|
      result = super(request, token, **options)
      request["op"] == "send" ? { "id" => "" } : result
    end
    chat = @hub.inbox.visible.first
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    Form.steps = [proc do |form|
      list, editor, voice = form.fields
      editor.set_text("Brak potwierdzenia")
      submit = form.fields.fetch(form.fields.index(voice) + 1)
      assert_equal "Wyślij", submit.header
      submit.press
      assert_includes screen.notice, "Nie można potwierdzić"
      list.options_menu.choose(/^Odśwież wiadomości$/)
      assert_equal "Brak potwierdzenia", editor.text
      assert_equal 1, pipe.ops.count("send")
      assert_equal 1, pipe.requests.count { |r| r["refresh"] }
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
  end

  def test_messenger_private_refresh_only_claims_success_after_retrieving_the_latest_page
    pipe = login_with("device")
    status = "cached"
    pipe.define_singleton_method(:call) do |request, token, **options|
      result = super(request, token, **options)
      case request["op"]
      when "snapshot"
        result["items"].first.merge!("group" => false, "e2ee" => true)
      when "history"
        result["recent_status"] = status if status
        if status == "fresh" && request["refresh"]
          result["items"] << message.merge("id" => "newest", "time" => 1_720_000_021, "text" => "Treść testowa")
        end
      end
      result
    end
    @hub.refresh
    chat = @hub.inbox.visible.first
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    Form.steps = [proc do |form|
      list, editor = form.fields
      assert_equal true, pipe.requests.last["opening"]
      refute pipe.requests.last.key?("refresh")
      assert_equal ["recent"], list.keys
      assert_equal :ms_cached, @hub.diagnostics.entries.last.result
      editor.set_text("Mój szkic")
      [
        ["cached", :ms_cached, /lokalną historię/], ["pin", :ms_pin, /PIN-u kopii/],
        ["local", :ms_local, /tylko lokalną/], [nil, :ms_local, /tylko lokalną/],
        ["fresh", :ms_fresh, /Odświeżono wiadomości/]
      ].each do |value, expected, notice|
        status = value
        list.options_menu.shortcuts.fetch("r").call
        assert_equal true, pipe.requests.last["refresh"]
        refute pipe.requests.last.key?("opening")
        assert_equal expected, @hub.diagnostics.entries.last.result
        assert_match notice, screen.notice
        assert_equal "recent", list.keys.fetch(list.index)
        assert_equal "Mój szkic", editor.text
      end
      assert_equal %w[newest recent], list.keys
      status = "pin"
      @hub.history(chat)
      assert_equal :ms_pin, @hub.diagnostics.entries.last.result
      assert_equal 1, @hub.diagnostics.entries.count { |entry| entry.stage == :ms_recent && entry.result == :ms_pin }
      refute pipe.requests.last.key?("opening")
      refute pipe.requests.last.key?("refresh")
      @hub.history(chat, "123")
      refute pipe.requests.last.key?("opening")
      refute pipe.requests.last.key?("refresh")
      assert_equal 1, pipe.requests.count { |r| r["opening"] }
      refute_includes @hub.diagnostics.report, "Treść testowa"
      refute_includes @hub.diagnostics.report, "Mój szkic"
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
  end

  def test_history_pin_read_receipts_replies_and_reactions_reach_the_same_chat
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    assert @hub.direct_messenger?(chat)
    assert_equal "Rozmowa", chat.title
    assert_equal 1, chat.unread
    assert @hub.messenger_needs_pin?
    assert_equal ["recent"], @hub.history(chat).items.map(&:id)
    wrong = +"456789"
    assert_equal :history_pin, assert_raises(Failure) { @hub.restore_messenger_history(wrong) }.reason
    assert_empty wrong
    assert @hub.messenger_needs_pin?
    pin = +"012379"
    assert @hub.restore_messenger_history(pin)
    assert_empty pin
    @hub.refresh
    refute @hub.messenger_needs_pin?
    older, recent = @hub.history(chat).items
    assert_equal "READ", older.status
    assert_equal older.id, recent.reply_to
    assert_equal "Jan", recent.sender
    assert recent.unread
    @hub.mark_read(chat, recent.id)
    assert_equal 0, @hub.inbox.visible.first.unread
    refute @hub.history(chat).items.last.unread
    @hub.react(chat, recent, "👍")
    assert_includes pipe.ops, "react"
    @hub.send_text(chat, "Test", reply_to: recent.id)
    assert_equal recent.id, pipe.requests.find { |request| request["op"] == "send" }["reply_to"]
    assert_no_secrets(pipe)
  end

  def test_returning_to_the_open_messenger_list_does_not_repeat_the_background_notice
    pipe = login_with("device")
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "direct" })
    chat = @hub.inbox.visible.first
    clock = 0.0
    @hub.define_singleton_method(:monotonic) { clock }
    screen = ThreadView.new(@hub, @view, chat)
    screen.define_singleton_method(:now) { clock }
    speech = []
    screen.define_singleton_method(:alert) { |text| speech << text }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      tick = proc { |n| n.times { clock += 0.25; form.timer.call } }
      tick.call(10)
      EltenWindow.active = false
      pipe.message.merge!("id" => "newer", "text" => "Prywatna treść", "time" => 1_720_000_011)
      tick.call(20)
      assert_equal ["newer"], list.keys
      assert_equal ["Jan, Prywatna treść"], @host.notices.map(&:body)
      pipe.message.merge!("id" => "latest", "text" => "Druga", "time" => 1_720_000_012)
      @hub.refresh
      @hub.instance_variable_set(:@live_page, @hub.history(@hub.inbox.visible.first))
      EltenWindow.active = true
      tick.call(13)
      assert_empty speech
      assert_equal 2, @host.notices.size
      refute_includes pipe.ops, "read"
      tick.call(3)
      assert_equal ["latest"], pipe.requests.filter_map { |r| r["id"] if r["op"] == "read" }
      assert_equal 0, @hub.inbox.visible.first.unread
      form.cancel_button.press
    end]
    screen.run
  ensure
    EltenWindow.active = true
  end

  def test_direct_messenger_link_is_read_and_copied_as_plain_text
    pipe = login_with("device")
    link = "https://example.test/article?a=1&b=2#part"
    text = "Przeczytaj też\n#{link}"
    pipe.message["text"] = text
    @hub.refresh
    chat = @hub.inbox.visible.fetch(0)
    assert_includes chat.preview_text, link
    item = @hub.history(chat).items.fetch(0)
    assert_equal text, item.text
    refute item.attachment

    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    Form.steps = [proc do |form|
      list = form.fields.first
      assert_includes list.options.fetch(list.index), "#{link}\r\n\r\n"
      menu = list.options_menu
      refute menu.options.key?("Zapisz jako")
      menu.shortcuts.fetch("c").call
      assert_equal text.gsub("\n", Communicator.mac? ? "\n" : "\r\n"), screen.copied
      list.trigger(:select)
      detail = form.fields.fetch(form.index)
      assert_includes detail.text.gsub("\r\n", "\n"), text
      assert_equal 1, detail.text.scan(link).size
      form.cancel_button.press
      assert_same list, form.fields.first
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
    assert_includes pipe.ops, "info"
    refute_includes pipe.ops, "download"
  end

  def test_switching_messenger_to_beeper_preserves_whatsapp_and_does_not_reuse_drafts
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "direct" })
    wa = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(wa, @hub.diagnostics)) { true }
    original = @hub.inbox.visible.first
    @hub.save_draft(original.key, "keep")
    pipe = login_with("totp")
    direct = @hub.inbox.visible.find { |chat| @hub.direct_messenger?(chat) }
    @hub.save_draft(direct.key, "drop")
    @hub.configure(@hub.configured, false, false, routes: { "messenger" => "beeper" })
    assert pipe.closed
    refute @hub.messenger?
    assert @hub.saved_messenger?
    @hub.connect(Beeper.new(FixtureAPI.new))
    assert @hub.beeper?
    assert @hub.whatsapp?
    refute wa.closed
    assert_equal original, @hub.inbox.chats[original.key]
    assert_equal({ original.key => "keep" }, @hub.drafts)
    refute @hub.inbox.chats.key?(direct.key)
  end

  def test_direct_account_widget_translates_without_waiting_for_new_messages
    login_with("device")
    routes = { "messenger" => "direct" }
    @hub.configure(["messenger"], true, false, routes: routes, interface_language: "pl")
    chat = @hub.inbox.visible.fetch(0)
    widget = InboxWidget.new(View.new(@host), @host)
    context = Struct.new(:state, :current_control).new({}, nil)
    list = context.current_control = widget.control(context)
    assert_includes list.options.first, "Połączenie bezpośrednie"
    @hub.configure(["messenger"], true, false, routes: routes, interface_language: "en")
    assert_same list, widget.control(context)
    assert_includes list.options.first, "Direct connection"
    @hub.refresh
    assert @hub.messenger?
    assert chat.same_thread?(@hub.inbox.chats.fetch(chat.key))
    assert_equal "Direct connection", chat.account.name
  ensure
    Language.select("auto")
  end

  def test_changed_messenger_account_drops_only_its_connection_and_refuses_a_stale_reply
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "direct" })
    pipe = login_with("device")
    chat = @hub.inbox.visible.first
    wa = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(wa, @hub.diagnostics)) { true }
    @hub.save_draft(chat.key, "old account")
    pipe.account = "different"
    @hub.refresh
    refute @hub.messenger?
    assert pipe.closed
    assert @hub.whatsapp?
    refute wa.closed
    assert_equal :expired, @hub.connection_failure("messenger")
    refute @hub.drafts.key?(chat.key)
    assert_equal :unavailable, assert_raises(Failure) { @hub.send_text(chat, "Test") }.reason
    refute_includes pipe.ops, "send"
    refute_includes wa.requests.map { |r| r["op"] }, "send"
  end

  def test_a_pin_is_never_transmitted_if_the_session_changes_before_restore
    pipe = login_with("email")
    pin = +"012379"
    Session.token = "another-session"
    assert_equal :unavailable, assert_raises(Failure) { @hub.restore_messenger_history(pin) }.reason
    assert_empty pin
    assert pipe.closed
    refute_includes pipe.ops, "restore_history"
  end

  def test_probe_rejects_an_unrecognised_build
    pipe = Object.new
    def pipe.call(*) = { "ok" => true, "version" => "unknown" }
    assert_equal :binary, assert_raises(Failure) { MessengerProbe.new(pipe, Diagnostics.new).check(nil) }.reason
  end
end
