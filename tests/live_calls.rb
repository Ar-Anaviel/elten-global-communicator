module RingbackFixture
  def with_ringback
    events = []
    volume, theme, muted = Configuration.volume, Configuration.soundthemeactivation, EltenAPI::UI.calls_muted?
    Configuration.volume, Configuration.soundthemeactivation, EltenAPI::UI.calls_muted = 100, true, false
    devices, queries = Communicator::Sound.devices, Communicator::Sound.queries
    headset = AudioDevicesTest::Device.new("Headset", "test", [:on])
    Communicator::Sound.devices, Communicator::Sound.queries = [headset], 0
    Communicator::CallRingback.define_method(:getsound) { |name| "theme-#{name}" }
    Communicator::Sound.define_singleton_method(:new) do |**options|
      events << options
      player = Struct.new(:volume).new
      def player.opened? = true
      player.define_singleton_method(:play) { events << [:play, self.volume] }
      player.define_singleton_method(:close) { events << :close }
      player
    end
    yield events, headset
  ensure
    Communicator::Sound.singleton_class.remove_method(:new)
    Communicator::CallRingback.remove_method(:getsound)
    Communicator::Sound.devices, Communicator::Sound.queries = devices, queries
    Configuration.volume, Configuration.soundthemeactivation, EltenAPI::UI.calls_muted = volume, theme, muted
  end
end

class CallTest
  include RingbackFixture

  %w[whatsapp messenger].each do |network|
    define_method("test_#{network}_live_history_links_belong_only_to_the_selected_message") do
      with_invitation_thread(network, group: true) do |_, list|
        @live.answers = [true]
        Form.steps << proc do |form|
          history, input = form.fields[1, 2]
          url = "https://example.org/chat"
          @items << Message.new(id: "m1", time: Time.at(@now + 1), text: url, mine: false,
            sender: "Ewa", attachment: nil, reply_to: nil, unread: false, status: nil, actions: nil, voice_seconds: nil)
          2.times { form.timer.call }
          links = form.fields[2]
          assert_equal "Linki", links.header
          form.index = links
          form.enter
          assert_equal [url], @live.opened
          form.index = history
          history.index = history.keys.index([:call, @invitation.key])
          history.trigger(:move)
          assert_same input, form.fields[2]
          history.index = history.keys.index("m1")
          history.trigger(:move)
          links.trigger(:select)
          assert_equal [url], @live.opened
          @transport.state = "ended"
          2.times { form.timer.call }
        end
        list.trigger(:select)
      end
    end
  end

  def test_ringback_one_loop_for_dialling_and_ringing_stops_before_media
    with_voice_support do
      %w[whatsapp messenger].each do |network|
        chat = handoff_chat(network, voice_codec: "pcm48")
        transport = LiveSessionTimeoutTest::Transport.new
        @hub.live_source(network).define_singleton_method(:voice_stream) { |_| transport }
        with_ringback do |events, headset|
          @hub.instance_variable_set(:@voice_output, AudioDevices.outputs.key(headset))
          @hub.with_live_call(chat, nil) do |session|
            transport.state = "ringing"
            4.times { session.poll }
            assert_equal [{ loop: true, stream: "theme-calling", output_device: headset }, [:play, 0.5]], events
            transport.state = "connecting"
            2.times { session.poll }
            assert_equal :close, events.last
            %w[connected connecting ringing ended].each do |state|
              transport.state = state
              2.times { session.poll }
            end
          end
          assert_equal 3, events.size
          assert_equal 1, transport.ends
          log = @hub.diagnostics
          first = log.report(network: network).lines.find { |line| line.include?("result=start action=audio_call") }
          rows = log.operation(first[/ op=(\S+)/, 1])
          assert_equal %w[dialling ringing connecting connected connecting ringing ended],
            rows.filter_map { |line| line[/point=call_state .*call_state=(\w+)/, 1] }
          assert rows.any? { |line| line.match?(/point=call_finish .*elapsed_ms=\d+ .*connected=true/) }
          refute_match(/Headset|Anna|theme-calling|a{32}/, rows.join)
        end
      end
    end
  end

  def test_ringback_reacts_to_mute_and_stops_on_cancel_failure_or_decline
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      transport = LiveSessionTimeoutTest::Transport.new
      @hub.live_source("whatsapp").define_singleton_method(:voice_stream) { |_| transport }
      with_ringback do |events|
        Configuration.soundthemeactivation = false
        @hub.with_live_call(chat, nil) do |session|
          assert_empty events
          Configuration.soundthemeactivation = true
          session.poll
          assert_equal [:play, 0.5], events.last
          EltenAPI::UI.calls_muted = true
          session.poll
          assert_equal :close, events.last
          EltenAPI::UI.calls_muted = false
          session.poll
          assert_equal [:play, 0.5], events.last
        end
        assert_equal :close, events.last
        %w[failed declined missed].each do |state|
          transport.state = "ringing"
          @hub.with_live_call(chat, nil) do |session|
            assert_equal [:play, 0.5], events.last
            transport.state = state
            2.times { session.poll }
            assert_equal :close, events.last
          end
        end
        assert_equal 5, events.count(:close)
      end
    end
  end

  def test_ringback_never_plays_for_accepted_invitation_or_unavailable_output
    with_voice_support do
      chat = handoff_chat("messenger", voice_codec: "pcm48")
      transport = LiveSessionTimeoutTest::Transport.new
      transport.state = "ringing"
      @hub.live_source("messenger").define_singleton_method(:voice_stream) { |_| transport }
      @pipe.events << event("incoming", "b" * 64).merge("voice" => true)
      @hub.tick_calls
      with_ringback do |events|
        @hub.with_live_call(chat, @hub.calls.list.first) { |session| 2.times { session.poll } }
        assert_empty events
        @hub.instance_variable_set(:@voice_output, "f" * 64)
        @hub.with_live_call(chat, nil) do |session|
          4.times { session.poll }
          refute session.ended?
        end
        assert_empty events
        assert_equal 1, @hub.diagnostics.entries.count { |e| e.stage == :ringtone && e.result == :error }
      end
    end
  end
end

class LiveSessionTimeoutTest < Minitest::Test
  include Communicator

  class Transport
    attr_accessor :state
    attr_reader :ends

    def configure_audio(preferences) = @preferences = preferences

    def initialize
      @state, @ends = "dialling", 0
    end

    def start_live(*) = { "state" => state }
    def control_live(*) = { "state" => state }
    def end_live(*) = @ends += 1
  end

  def start_session(network = "messenger", log: Diagnostics.new)
    @clock = 0
    clock = proc { @clock }
    account = Account.new(network, "10", "")
    chat = Chat.new(account, "20", "Ola", 1, 0, nil, false, false, nil, false, nil, nil, "", nil, nil)
    @transport = Transport.new
    source = Object.new
    transport = @transport
    source.define_singleton_method(:voice_stream) { |_output| transport }
    @session = LiveSession.new(source, nil, diagnostics: @log = log)
    @session.define_singleton_method(:monotonic) { clock.call }
    @session.start(chat, EltenAPI::Tasks::CancellationToken.new)
  end

  def with_busy_tasks
    tasks = EltenAPI::Tasks
    start = tasks.method(:start)
    tasks.define_singleton_method(:start) { |**| raise EltenAPI::Tasks::Busy }
    yield
  ensure
    tasks.define_singleton_method(:start, start)
  end

  def test_live_poll_gets_the_fourth_task_ahead_of_cache_expiry
    previous_session = Session.token
    Session.token = "sample"
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.check_session
    wa = WhatsAppTest::Pipe.new
    ms = MessengerResumeTest::Pipe.new({ Messenger.profile => "test-owner" }, nil)
    hub.define_singleton_method(:saved_whatsapp?) { true }
    hub.define_singleton_method(:saved_messenger?) { true }
    hub.define_singleton_method(:new_whatsapp_client) { WhatsApp.new(wa, diagnostics) }
    hub.define_singleton_method(:new_messenger_client) { Messenger.new(ms, diagnostics) }
    hub.define_singleton_method(:resume_interfaces) { [] }
    hub.configure(%w[whatsapp messenger], false, false, wa_auto: true, ms_auto: true)
    start_session("telegram", log: hub.diagnostics)
    clock = -> { @clock }
    hub.define_singleton_method(:monotonic) { clock.call }
    hub.instance_variable_set(:@live_session, @session)
    cache = Object.new
    def cache.available? = true
    def cache.stored? = true
    expired = 0
    cache.define_singleton_method(:expire) { expired += 1 }
    hub.instance_variable_set(:@media_cache, cache)
    tasks = EltenAPI::Tasks
    original = tasks.method(:start)
    occupied = []
    tasks.define_singleton_method(:start) do |**options, &work|
      raise EltenAPI::Tasks::Busy if occupied.size >= 4
      handle = original.call(**options, &work)
      occupied << handle
      if %i[wa_resume ms_resume].include?(options[:key]) || options[:timeout] == 35
        handle.define_singleton_method(:done?) { false }
      end
      handle.define_singleton_method(:close) { occupied.delete_if { |entry| entry.equal?(self) } }
      handle
    end
    fetch = VoiceFetch.new(timeout: 35) { +"synthetic" }
    hub.send(:tick_resumes)
    assert hub.resuming_whatsapp?
    assert hub.resuming_messenger?
    assert_equal 3, occupied.size
    @transport.state = "connected"
    [0, 1, 16, 32].each do |second|
      @clock = second
      hub.tick
      assert_equal 4, occupied.size
      refute @session.ended?
      assert_equal 0, expired
    end
    assert_equal "connected", @session.status["state"]
    assert_includes hub.diagnostics.report, "result=busy point=media_evict"
    fetch.close
    @clock = 36
    hub.tick
    assert_equal 0, expired
    @clock = 37
    hub.tick
    assert_equal 1, expired
    @transport.define_singleton_method(:live_snapshot) { |_| { "state" => "connected" } }
    hub.tick
    assert_equal 1, expired
    hub.tick
    assert_equal 2, occupied.size
    assert_equal 1, expired
  ensure
    tasks.define_singleton_method(:start, original) if original
    fetch&.close
    hub&.cancel_whatsapp_resume
    hub&.cancel_messenger_resume
    @session&.close
    Session.token = previous_session
  end

  def test_busy_limit_counts_consecutive_scheduling_failures_only
    start_session
    with_busy_tasks do
      @session.poll
      @clock = 14
      @session.poll
    end
    refute @session.ended?
    @session.poll
    with_busy_tasks do
      @clock = 16
      @session.poll
      @clock = 30
      @session.poll
      refute @session.ended?
      @clock = 31
      @session.poll
    end
    assert_equal "failed", @session.status["state"]
    assert_equal :busy, @session.status["failure"]
    @session.poll
    @session.close
    Timeout.timeout(2) { Thread.pass while @session.cleanup_pending? }
    assert_equal 1, @transport.ends
  end

  def test_roster_replaced_between_ticks_uses_latest_menu_snapshot_even_when_labels_match
    start_session
    snapshot = { "state" => "connected", "participants" => ["Ada"], "participant_slots" => [6] }
    @transport.define_singleton_method(:live_snapshot) { |_| snapshot }
    @session.poll
    snapshot = snapshot.merge("participants" => ["Ada"])
    refute_same snapshot["participants"], @session.status["participants"]
    @session.poll
    assert_same snapshot["participants"], @session.status["participants"]
  ensure
    @session.close
  end

  def test_poll_task_preserves_original_failure_without_the_message
    [EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Cancelled, IOError].each do |type|
      start_session
      @session.poll
      task = @session.instance_variable_get(:@task)
      task.define_singleton_method(:take) { Struct.new(:error).new(type.new("hidden-poll-detail")) }
      @session.poll
      assert @session.ended?
      line = @log.report.lines.find { |entry| entry.include?("point=call_control") }
      assert_includes line, "timeout_ms=8000"
      assert_includes line, "exception=#{type.name}"
      refute_includes @log.report, "hidden-poll-detail"
      @session.close
    end
  end

  def test_visible_call_and_background_timer_share_one_poll_and_nested_forms_keep_control
    start_session("telegram")
    polls = 0
    @transport.define_singleton_method(:control_live) { |*| polls += 1; { "state" => "connected" } }
    21.times do |step|
      @clock = step / 10.0
      @session.poll(background: true) if step.positive? && step % 5 == 0
      @session.poll if step.even?
    end
    assert_equal 11, polls
    @clock += 0.5
    @session.poll(background: true)
    assert_equal 12, polls
  ensure
    @session.close
  end

  def test_messenger_setup_limit_spans_all_pre_connection_states
    start_session
    @clock = 70
    @transport.state = "ringing"
    @session.poll
    @clock = 75
    @transport.state = "connecting"
    @session.poll
    assert_equal "ringing", @session.status["state"]
    @session.poll
    assert_equal "failed", @session.status["state"]
    assert_equal :timeout, @session.status["failure"]
    assert_nil @session.duration
    assert_equal 1, @transport.ends
  end

  def test_poll_cannot_resume_a_muted_microphone
    %w[telegram messenger whatsapp].each do |network|
      start_session(network)
      reply = { "state" => "connected", "muted" => true }
      @transport.define_singleton_method(:control_live) { |*| reply.dup }
      2.times { @session.poll }
      assert_equal true, @session.status["muted"]
      reply.merge!("state" => "connecting", "muted" => false)
      2.times { @session.poll }
      assert_equal :capture_changed, @session.status["failure"]
      assert @session.ended?
      assert_equal 1, @transport.ends
    end
  end

  def test_lost_device_reason_is_preserved_when_the_peer_answers
    %i[recording voice_output].each do |reason|
      start_session("whatsapp")
      @transport.define_singleton_method(:control_live) { |*| raise Communicator::Failure.new(reason) }
      2.times { @session.poll }
      assert_equal reason, @session.status["failure"]
      assert_equal 1, @transport.ends
    end
  end

  def test_messenger_fresh_connection_wins_over_stale_poll_and_busy_tasks
    start_session
    @session.poll
    @clock = 80
    @transport.state = "connected"
    2.times { @session.poll }
    assert_equal "connected", @session.status["state"]
    with_busy_tasks do
      @session.poll
      @clock += 10
      @session.poll
    end
    @transport.state = "connecting"
    2.times { @session.poll }
    assert_equal "connecting", @session.status["state"]
    assert_equal 10, @session.duration
    assert_equal 0, @transport.ends
    @session.close
  end

  def test_messenger_terminal_status_wins_over_fallback_timeout
    start_session
    @clock = 76
    @transport.state = "missed"
    2.times { @session.poll }
    assert_equal "missed", @session.status["state"]
    refute @session.status.key?("failure")
    @session.close
  end

  def test_a_remote_control_that_cannot_poll_even_after_connecting_gets_a_bounded_deadline
    start_session("telegram")
    @transport.state = "connected"
    2.times { @session.poll }
    with_busy_tasks do
      @session.poll
      @clock += LiveSession::POLL_BUSY_LIMIT
      @session.poll
    end
    assert_equal :busy, @session.status["failure"]
    Timeout.timeout(2) { Thread.pass while @session.cleanup_pending? }
    assert_equal 1, @transport.ends
  end

  def test_close_releases_input_before_waiting_for_a_delayed_end_without_a_free_task_slot
    start_session
    entered, finish = Queue.new, Queue.new
    events = []
    @transport.define_singleton_method(:stop_capture) { |ticket| events << [:stopped, ticket] }
    @transport.define_singleton_method(:end_live) do |ticket|
      entered << true
      finish.pop(timeout: 3)
      events << [:finished, ticket]
    end
    with_busy_tasks do
      Timeout.timeout(1) { @session.close }
      assert entered.pop(timeout: 1)
      assert @session.cleanup_pending?
      assert_equal [:stopped], events.map(&:first)
      @session.close
      finish << true
      Timeout.timeout(2) { Thread.pass while @session.cleanup_pending? }
      assert_equal [:stopped, :finished], events.map(&:first)
      assert_equal events.first.last, events.last.last
    end
  ensure
    finish << true if finish
  end

  def test_failed_call_stops_capture_before_storage_and_preserves_its_trace_in_a_different_window
    log = Diagnostics.new
    log.action(:audio_call, network: "messenger") { start_session(log: log) }
    events = []
    ringback = Object.new
    ringback.define_singleton_method(:close) { log.detail(:call_ringback, :error, audio_stage: :close) }
    @session.instance_variable_set(:@ringback, ringback)
    @transport.define_singleton_method(:stop_capture) do |_ticket|
      events << :stop
      log.record(:ms_call_audio, :cleanup_failed, error: IOError.new("private input"))
    end
    store = Object.new
    store.define_singleton_method(:append) { |lines| events.concat(lines.lines) }
    log.action(:settings) do
      previous = Diagnostics.current
      log.instance_variable_set(:@store, store)
      @session.fail_call(:control_lost)
      assert_same previous, Diagnostics.current
    end
    log.flush
    assert_equal :stop, events.shift
    assert_equal 1, @transport.ends
    rows = events.grep(/point=call_state |point=call_ringback |stage=ms_call_audio /)
    assert_equal 3, rows.size
    assert rows.all? { |line| line.include?(" trace=#{@session.diagnostic_context.trace} ") }
    assert_includes rows.join, "exception=IOError"
    refute_match(/private input|started_by=settings/, rows.join)
  end

  def test_cleared_call_cannot_restart_a_trace_during_capture_or_transport_cleanup
    log = Diagnostics.new
    log.action(:audio_call, network: "messenger") { start_session(log: log) }
    events = []
    %i[stop_capture end_live].each do |method|
      @transport.define_singleton_method(method) do |_ticket|
        events << method
        log.record(:ms_call_audio, :cleanup_failed)
      end
    end
    log.clear
    @session.close
    assert_equal %i[stop_capture end_live], events
    refute_includes log.report, " op="
  end

  def test_slow_cleanup_reports_the_blocked_worker_once_in_the_call_trace
    log = Diagnostics.new
    entered, finish = Queue.new, Queue.new
    transport = Transport.new
    transport.define_singleton_method(:end_live) { |_| entered << true; finish.pop(timeout: 3) }
    cleanup = nil
    with_busy_tasks do
      log.action(:audio_call, network: "messenger") do
        cleanup = LiveSession::Cleanup.new(transport, "private-ticket", log, Diagnostics.current)
      end
    end
    assert entered.pop(timeout: 1)
    cleanup.instance_variable_set(:@start, Process.clock_gettime(Process::CLOCK_MONOTONIC) - 3)
    3.times { assert cleanup.pending? }
    rows = log.report.lines.grep(/result=cleanup_slow point=call_cleanup /)
    assert_equal 1, rows.size
    assert_match(/module=messenger .*timeout_ms=2000 .*worker_stack=.*live_calls.rb:/, rows.first)
    refute_match(/private-ticket|[A-Z]:[\\\/]/, log.report)
  ensure
    finish << true
    Timeout.timeout(2) { Thread.pass while cleanup&.pending? }
  end

  def test_messenger_setup_limit_does_not_apply_to_other_networks
    %w[telegram whatsapp].each do |network|
      start_session(network)
      @clock = 90
      2.times { @session.poll }
      refute @session.ended?
      @session.close
    end
  end
end

class TelegramAPITest
  class LivePipe < Pipe
    attr_reader :commands
    attr_accessor :invalid, :response_fields, :pcm, :group_audio, :group_channel, :group_create

    def close = @closed = true

    def initialize
      super
      @commands = []
    end

    def call(data, token, timeout: nil)
      if data["op"] == "hello"
        return super(data, token).merge("live_pcm" => pcm, "live_group_audio" => group_audio,
          "live_group_channel" => group_channel,
          "live_group_create" => group_create).compact
      end
      return super(data, token) unless data["op"] == "live"
      token.raise_if_cancelled!
      q = data.fetch("query")
      @commands << q
      { "ticket" => invalid && q["action"] != "end" ? "wrong" : q["ticket"],
        "state" => q["action"] == "end" ? "ended" : "connecting",
        "muted" => false }.merge(response_fields || {})
    end
  end

  def live_pipe(platform = "windows-x64", pcm: "pcm48")
    with_telegram_platform(platform) do
      @pipe = LivePipe.new
      @pipe.pcm = pcm
      @api = TelegramAPI.new(@pipe, @hub.diagnostics)
      connect
    end
    queue_call
    @api.drain_calls.first.fetch("id")
  end

  def test_live_pcm_negotiates_audio_only_for_all_platforms
    %w[windows-x64 windows-arm64 osx-arm64 linux-x64 linux-arm64].each do |target|
      live_pipe(target, pcm: "pcm48")
      assert @api.live_pcm?
      ticket = "b" * 32
      @api.start_live(ticket, 444, nil, @token)
      assert_equal true, @pipe.commands.last["pcm"]
      refute @pipe.commands.last.key?("video")
      assert_equal :unsupported, assert_raises(Failure) { @api.control_live(ticket, "cameras", @token) }.reason
      assert_equal :unsupported, assert_raises(Failure) { @api.control_live(ticket, "camera", @token, "index" => 0) }.reason
      @api.control_live(ticket, "audio", @token)
      assert_equal %w[dial audio], @pipe.commands.map { |q| q["action"] }
      @api.end_live(ticket)
      @hub.disconnect
    end
  ensure
    @hub.disconnect
  end

  def test_live_audio_requires_the_correct_pcm_format
    %w[windows-x64 windows-arm64 osx-arm64 linux-x64 linux-arm64].each do |target|
      live_pipe(target, pcm: "unknown")
      refute @api.live_pcm?
      assert_empty @pipe.commands
      @hub.disconnect
    end
  ensure
    @hub.disconnect
  end

  def test_live_accept_validates_invitation_and_excludes_duplicate_answer
    id = live_pipe
    ticket = "a" * 32
    assert_equal :unavailable, assert_raises(Failure) { @api.start_live(ticket, 555, id, @token) }.reason
    assert_empty @pipe.commands
    @api.start_live(ticket, 444, id, @token)
    assert_equal [{ "action" => "accept", "peer" => 444, "pcm" => true,
      "microphone" => true, "ticket" => ticket, "id" => 21 }], @pipe.commands
    assert_raises(Failure) { @api.reject_call(id, @token) }
    assert_raises(Failure) { @api.start_live(ticket, 444, id, @token) }
    @api.end_live(ticket)
    assert_equal "end", @pipe.commands.last["action"]
    refute_includes @hub.diagnostics.report, ticket
  ensure
    @hub.disconnect
  end

  def test_group_join_never_falls_back_to_private_dial
    live_pipe("windows-x64", pcm: "pcm48")
    ticket = "b" * 32
    join = ->(peer, id) { @api.start_live(ticket, peer, nil, @token, group_call_id: id) }
    assert_raises(Failure) { join.call(-5, 16) }
    @pipe.group_audio = true
    @api.verify_binary(@token)
    assert_raises(Failure) { join.call(5, 16) }
    assert_raises(Failure) { join.call(-5, 0) }
    assert_raises(Failure) { @api.start_live(ticket, -5, nil, @token, group_call_id: 16, channel: true) }
    assert_empty @pipe.commands
    join.call(-5, 16)
    assert_equal [{ "action" => "join", "peer" => -5, "pcm" => true,
      "microphone" => true, "ticket" => ticket, "id" => 16 }], @pipe.commands
    @api.end_live(ticket)
    assert_equal "end", @pipe.commands.last["action"]
    @pipe.group_channel = true
    @api.verify_binary(@token)
    assert_raises(Failure) { @api.start_live(ticket, -5, nil, @token, channel: true) }
    @api.start_live(ticket, -5, nil, @token, group_call_id: 16, channel: true)
    assert_equal true, @pipe.commands.last["channel"]
    assert_equal "join", @pipe.commands.last["action"]
    @api.end_live(ticket)
    assert_raises(Failure) { join.call(-5, :create) }
    @pipe.group_create = true
    @api.verify_binary(@token)
    join.call(-5, :create)
    assert_equal "create_room", @pipe.commands.last["action"]
    refute @pipe.commands.last.key?("id")
    @api.end_live(ticket)
  ensure
    @hub.disconnect
  end

  def test_live_invitation_answered_elsewhere_while_permission_dialog_open
    id = live_pipe
    queue_call("Ready")
    assert_raises(Failure) { @api.start_live("a" * 32, 444, id, @token) }
    assert_empty @pipe.commands
    assert_equal "answered", @api.drain_calls.first["state"]
  ensure
    @hub.disconnect
  end

  def test_live_old_hangup_does_not_close_the_next_telegram_call
    id = live_pipe
    first, second = "a" * 32, "b" * 32
    @api.start_live(first, 444, id, @token)
    @api.end_live(first)
    @api.start_live(second, 444, nil, @token)
    @api.end_live(first)
    assert_raises(Failure) { @api.control_live(first, "mute", @token, "enabled" => true) }
    assert_equal %w[accept end dial], @pipe.commands.map { |q| q["action"] }
    @api.end_live(second)
    assert_equal [first, second], @pipe.commands.select { |q| q["action"] == "end" }.map { |q| q["ticket"] }
  ensure
    @hub.disconnect
  end

  def test_live_wrong_acknowledgement_ends_attempt_immediately
    id = live_pipe
    @pipe.invalid = true
    assert_equal :format, assert_raises(Failure) { @api.start_live("a" * 32, 444, id, @token) }.reason
    assert_equal %w[accept end], @pipe.commands.map { |q| q["action"] }
  ensure
    @hub.disconnect
  end

  def test_live_telegram_hangup_must_acknowledge_release_of_media
    id = live_pipe
    ticket = "d" * 32
    @api.start_live(ticket, 444, id, @token)
    @pipe.response_fields = { "media_started" => true }
    @api.end_live(ticket)
    assert @pipe.closed
    assert_equal :cleanup_failed, @hub.diagnostics.entries.last.result
  ensure
    @hub.disconnect
  end

  def test_live_requires_capture_acknowledgement_and_leaves_playback_to_elten
    id = live_pipe
    ticket = "b" * 32
    @api.start_live(ticket, 444, id, @token)
    commands = @pipe.commands.size
    %w[mute_peer volume].each do |action|
      assert_equal :unsupported, assert_raises(Failure) { @api.control_live(ticket, action, @token) }.reason
    end
    assert_equal commands, @pipe.commands.size
    options = { "enabled" => true }
    assert_equal :format, assert_raises(Failure) { @api.control_live(ticket, "mute", @token, options) }.reason
    @pipe.response_fields = { "muted" => true }
    assert_equal true, @api.control_live(ticket, "mute", @token, options)["muted"]
    @pipe.response_fields = { "muted" => "false" }
    assert_equal :format, assert_raises(Failure) { @api.control_live(ticket, "poll", @token) }.reason
    @pipe.response_fields = {}
    @api.end_live(ticket)
  ensure
    @hub.disconnect
  end

  def test_old_telegram_helper_does_not_offer_live_calls
    connect
    refute @api.live_pcm?
    assert_equal :unsupported, assert_raises(Failure) { @api.start_live("a" * 32, 444, nil, @token) }.reason
    refute_includes @pipe.operations, "live"
  ensure
    @hub.disconnect
  end
end

class TelegramTest
  include RingbackFixture

  class CallAPI < API
    attr_accessor :can_call, :failure, :ended, :private_calls, :block_list, :initial_state
    attr_reader :operations

    def initialize
      super
      @operations, @can_call = [], true
    end

    def live_pcm? = !closed

    def request(query, token)
      return super unless query["@type"] == "getUserFullInfo"
      raise "wrong user" unless query["user_id"] == 2
      { "@type" => "userFullInfo", "can_be_called" => @can_call,
        "has_private_calls" => @private_calls, "block_list" => @block_list }
    end

    def start_live(ticket, peer, invitation, token)
      raise unless peer == 2
      @ticket = ticket
      @operations << [invitation ? "accept" : "dial"]
      @reply = { "state" => initial_state || "connecting", "muted" => false, "peer_muted" => false }
    end

    def control_live(ticket, action, token, options = {})
      raise unless ticket == @ticket
      @operations << [action, options]
      raise Communicator::Failure.new(:service) if action == failure
      @reply = @reply.merge("state" => @ended ? "ended" : "connected")
      case action
      when "mute" then @reply = @reply.merge("muted" => options.fetch("enabled"))
      when "mute_peer" then @reply = @reply.merge("peer_muted" => options.fetch("enabled"))
      when "volume" then @reply.merge("level" => options.fetch("level", 47))
      else @reply
      end
    end

    def end_live(ticket)
      raise unless ticket == @ticket
      @operations << ["end"]
    end
  end

  class LiveScreen < Communicator::LiveCallView
    attr_accessor :answers
    attr_reader :prompts, :spoken, :copied, :opened
    def platform_open_url(url) = (@opened ||= []) << url
    def write_clipboard(text) = @copied = text
    def p_(_, value) = value
    def alert(text) = (@spoken ||= []) << text
    alias speak alert
    def confirm(text)
      (@prompts ||= []) << text
      @answers.shift || false
    end
  end

  def with_live_screen(*answers)
    Session.token = "session"
    @api = CallAPI.new
    @api.users[2] = { "@type" => "user", "id" => 2, "first_name" => "Łukasz", "type" => { "@type" => "userTypeRegular" } }
    add_chat(2, "Łukasz", "@type" => "chatTypePrivate", "user_id" => 2)
    add_group
    @client = Telegram.new(@api, @log)
    # Keep the Telegram signalling checks, but simulate the PCM worker synchronously.
    @client.define_singleton_method(:live_audio?) { elten_audio? }
    @client.define_singleton_method(:voice_stream) { |_output| self }
    @client.define_singleton_method(:configure_audio) { |_preferences| }
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["telegram"], false, false, newest_first: false, routes: { "telegram" => "direct" })
    @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
    @view = View.new(@host)
    @screen = LiveScreen.new(@view, @hub)
    @screen.answers = answers
    @row = chat
    yield
    refute @hub.live_call?
  ensure
    Form.steps = []
    @hub&.disconnect
  end

  def test_live_menu_only_for_valid_peer_and_immediate_dial_without_camera
    with_live_screen(false) do
      assert_equal [:audio_call], @view.live_call_options(@row).keys
      assert_empty @view.live_call_options(snapshot.chats.last)
      assert_empty @view.live_call_options(@row.with(id: @row.account.id))
      Form.steps = [proc do |form|
        @api.ended = true
        2.times { form.timer.call }
      end]
      @screen.run(@row)
      assert_equal ["dial"], @api.operations.first
      refute @api.operations.any? { |op, _| op == "camera" }
      assert_nil @screen.prompts
    end
  end

  def test_live_telegram_blocked_peer_has_no_dial_or_callback_but_readonly_text_alone_is_not_a_call_ban
    with_live_screen do
      call = @hub.calls.outgoing(@row)
      call.state = "ended"
      menu = Communicator::CallView.new(@view, @hub)
      assert menu.send(:actions, call).key?(:redial)
      @api.chats[2]["block_list"] = { "@type" => "blockListMain" }
      @api.change(2)
      snapshot
      assert_empty @view.live_call_options(@row)
      refute menu.send(:actions, call).key?(:redial)
      @api.chats[2].delete("block_list")
      @api.chats[2]["permissions"]["can_send_basic_messages"] = false
      @api.change(2)
      snapshot
      assert menu.send(:actions, call).key?(:redial)
      assert_empty @api.operations
    end
  end

  def test_live_call_rechecks_peer_permissions_before_dial
    with_live_screen do
      @api.can_call = false
      assert_equal :call_denied, assert_raises(Failure) { @screen.run(@row) }.reason
      @api.can_call = @api.private_calls = true
      assert_equal :call_denied, assert_raises(Failure) { @screen.run(@row) }.reason
      @api.private_calls = false
      @api.block_list = { "@type" => "blockListMain" }
      assert_equal :call_denied, assert_raises(Failure) { @screen.run(@row) }.reason
      assert_empty @api.operations
    end
  end

  def test_live_audio_form_shortcuts_and_output_level
    with_live_screen(false, true) do
      @hub.save_draft(@row.key, "inne okno")
      Form.steps = [proc do |form|
        members, history, input, status, more, close = form.fields
        assert @hub.live_call?
        assert_empty @view.live_call_options(@row)
        assert_equal ["Użytkownicy kanału", "Historia czatu", "Wiadomość na czacie"], [members.header, history.header, input.header]
        assert_equal ["Więcej opcji", "Zamknij"], [more.label, close.label]
        assert_same close, form.cancel_button
        refute members.options_menu.shortcuts.key?("M")
        2.times { form.timer.call }
        refute_match(/kamera|wideo/i, status.label)
        assert_equal ["62", "63"], history.keys
        assert history.options_menu.shortcuts.key?("c")
        history.options_menu.shortcuts.fetch("c").call
        assert_nil @screen.copied
        @api.properties["can_be_copied"] = true
        history.options_menu.shortcuts.fetch("c").call
        assert_equal "Dzień dobry", @screen.copied
        refute input.options_menu.shortcuts.key?("c")
        input.set_text("nowa")
        input.enter
        assert_equal "nowa\n", input.text
        input.enter(0x10)
        assert_equal "nowa\n\n", input.text
        input.set_text("nowa")
        input.enter(0x11)
        assert_equal "", input.text
        assert_equal "inne okno", @hub.drafts[@row.key]
        input.options_menu.shortcuts.fetch("M").call
        assert_match(/Mikrofon wyciszony/, status.label)
        members.options_menu.shortcuts.fetch("u").call
        2.times { close.press }
      end, proc do |form|
        list, close = form.fields
        assert_equal 53, list.index
        list.index = 65
        list.trigger(:move)
        close.press
      end]
      @screen.run(@row)
      refute @api.operations.any? { |op, _| %w[camera cameras].include?(op) }
      assert_includes @api.operations, ["volume", { "level" => 35 }]
      assert_equal ["Czy chcesz się rozłączyć?"] * 2, @screen.prompts.last(2)
      assert_equal ["end"], @api.operations.last
      assert_equal "ended", @hub.calls.list.first.state
      assert @hub.calls.list.first.outgoing
      assert_empty @host.notices
      log = @hub.diagnostics
      start = log.report.lines.find { |line| line.include?("result=start action=audio_call") }
      trace = log.operation(start[/ op=(\S+)/, 1]).join
      assert_includes trace, "result=ok action=message_send surface=call trigger=shortcut"
      assert_includes trace, "call_action=mute surface=call enabled=true"
      assert_includes trace, "call_action=volume surface=call volume=35"
      assert_match(/result=declined point=call_request .*call_action=hangup/, trace)
      assert_match(/result=confirmed point=call_request .*call_action=hangup/, trace)
      refute_match(/Łukasz|nowa|inne okno|Dzień dobry/, trace)
    end
  end

  def test_live_history_links_recheck_permissions_and_open_only_the_selected_address
    with_live_screen(true) do
      urls = ["https://example.org/a", "https://example.org/b?token=private#section"]
      content = @api.messages[2].first["content"]["text"]
      content["text"] = "Próba #{urls.join(" ")}"
      Form.steps = [proc do |form|
        _, history, input = form.fields
        input.set_text("Szkic")
        form.index = input
        2.times { form.timer.call }
        links = form.fields[2]
        assert_equal "Linki", links.header
        assert_equal urls, links.options
        assert_same input, form.fields[form.index]
        assert links.options_menu.shortcuts.key?("i")
        assert_nil @screen.opened
        refute_includes @api.methods_called, "getMessageProperties"
        form.index = links
        links.index = 1
        form.enter
        assert_nil @screen.opened
        @api.properties["can_be_copied"] = true
        form.enter
        assert_equal [urls.last], @screen.opened
        content["text"] = "Zmieniony tekst"
        form.enter
        assert_equal [urls.last], @screen.opened
        assert_same links, form.fields[form.index]
        assert_equal "Szkic", input.text
        assert_nil @screen.prompts
        assert_equal "63", history.keys.fetch(history.index)
        form.cancel_button.press
      end]
      @screen.run(@row)
      log = @hub.diagnostics.report
      assert_includes log, "result=ok action=message_link surface=call trigger=enter"
      refute_match(/example\.org|private#section|Próba|Szkic/, log)
    end
  end

  def test_live_history_links_keep_focus_on_refresh_and_invalidate_stale_controls
    with_live_screen(true) do
      @api.properties["can_be_copied"] = true
      content = @api.messages[2].first["content"]["text"]
      content["text"] = "https://example.org/a https://example.org/b"
      Form.steps = [proc do |form|
        2.times { form.timer.call }
        _, history, links, input = form.fields
        form.index = links
        links.index = 1
        @api.messages[2].unshift(item(2, 64))
        @hub.inbox.chats[@row.key] = @row.with(preview: "64")
        2.times { form.timer.call }
        assert_equal %w[62 63 64], history.keys
        assert_equal "63", history.keys.fetch(history.index)
        assert_same links, form.fields[form.index]
        assert_equal 1, links.index
        content["text"] = "https://example.org/new"
        @hub.inbox.chats[@row.key] = @row.with(preview: "64", revision: 1)
        2.times { form.timer.call }
        assert_same history, form.fields[form.index]
        assert_equal ["https://example.org/new"], form.fields[2].options
        history.index = 0
        history.trigger(:move)
        assert_same input, form.fields[2]
        history.index = 1
        history.trigger(:focus)
        assert_equal "Linki", form.fields[2].header
        links.trigger(:select)
        assert_nil @screen.opened
        form.cancel_button.press
      end]
      @screen.run(@row)
    end
  end

  def test_live_audio_auto_close_and_cleanup_after_exception
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        2.times { form.timer.call }
        refute form.fields.first.options_menu.options.keys.any? { |label| label.include?("kamer") }
        @api.ended = true
        2.times { form.timer.call }
      end, proc { raise "UI exit" }]
      @screen.run(@row)
      assert_match(/Rozłączono\. Czas rozmowy\. \d+ sekund/, @screen.spoken.last)
      assert_equal "UI exit", assert_raises(RuntimeError) { @screen.run(@row) }.message
      assert_equal 2, @api.operations.count(["end"])
    end
  end

  def test_live_window_timer_keeps_the_original_failure_in_the_call_trace_once
    { check: [Failure.new(:unavailable), :unavailable],
      execute: [EltenAPI::Tasks::TimedOut.new("private-poll"), :timeout],
      apply: [EltenAPI::Tasks::Cancelled.new("private-status"), :interrupted] }.each do |phase, (error, result)|
      with_live_screen do
        Form.steps = [proc do |form|
          session = @screen.instance_variable_get(:@session)
          case phase
          when :check then @hub.define_singleton_method(:check_live_call) { |_| raise error }
          when :execute then session.define_singleton_method(:poll) { raise error }
          when :apply then @screen.define_singleton_method(:refresh_status) { raise error }
          end
          2.times { form.timer.call }
          rows = @hub.diagnostics.report.lines.grep(/point=call_window /)
          assert_equal 1, rows.size
          row = rows.first
          assert_includes row, "trace=#{session.diagnostic_context.trace} "
          assert_includes row, "result=#{result} point=call_window"
          assert_includes row, "trigger=timer phase=#{phase} handled=true"
          assert_includes row, "exception=#{error.class.name}"
          refute_match(/private-poll|private-status|Łukasz/, row)
        end]
        @screen.run(@row)
        assert_equal 1, @api.operations.count(["end"])
        assert_match(/Utracono połączenie/, @screen.spoken.last)
      end
    end
  end

  def test_live_preferences_report_before_dial_without_a_surrounding_action
    with_live_screen(true) do
      EltenAPI::LocalConfig.conference = { "ConferenceVolume" => 712389127139 }
      Form.steps = [proc { |form| form.cancel_button.press }]
      @screen.run(@row)
      report = @hub.diagnostics.report
      assert_match(/module=telegram .*point=call_audio setting=call_volume phase=check reason=format/, report)
      refute_includes report, "712389127139"
      assert_equal 1, @api.operations.count(["end"])
    ensure
      EltenAPI::LocalConfig.conference = nil
    end
  end

  def test_live_status_shortcut_counts_from_connection_and_remains_silent_until_requested
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        session = @screen.instance_variable_get(:@session)
        clock = session.instance_variable_get(:@started_at)
        session.define_singleton_method(:monotonic) { clock }
        members, history, input = form.fields
        refute input.options_menu.shortcuts.key?("i")
        members.options_menu.shortcuts.fetch("i").call
        refute_match(/Czas rozmowy/, @screen.spoken.last)
        clock += 17
        2.times { form.timer.call }
        count = @screen.spoken.size
        clock += 122
        form.timer.call
        assert_equal count, @screen.spoken.size
        history.options_menu.shortcuts.fetch("i").call
        assert_match(/Połączono.*Czas rozmowy. 2 minuty i 2 sekundy/, @screen.spoken.last)
        form.cancel_button.press
      end]
      @screen.run(@row)
      assert_equal "Rozłączono. Czas rozmowy. 2 minuty i 2 sekundy.", @screen.spoken.last
      assert_equal 122, @hub.calls.list.first.duration
      label = CallView.new(@view, @hub).send(:label, @hub.calls.list.first)
      assert_match(/Wychodzące.*2 minuty i 2 sekundy, Telegram/, label)
    end
  end

  def test_live_call_timer_survives_reconnection_and_excludes_ringing_and_terminal_delay
    with_live_screen(true) do
      Form.steps = [proc do |form|
        session = @screen.instance_variable_get(:@session)
        clock = session.instance_variable_get(:@started_at)
        session.define_singleton_method(:monotonic) { clock }
        assert_nil session.duration
        clock += 35
        2.times { form.timer.call }
        clock += 59
        session.send(:update_status, session.status.merge("state" => "connecting"))
        clock += 4
        session.send(:update_status, session.status.merge("state" => "connected"))
        assert_equal 63, session.duration
        @api.ended = true
        2.times { form.timer.call }
        clock += 120
      end]
      @screen.run(@row)
      assert_equal "Rozłączono. Czas rozmowy. 1 minuta i 3 sekundy.", @screen.spoken.last
      assert_equal 63, @hub.calls.list.first.duration
    end
  end

  def test_live_diagnostics_keep_elapsed_time_after_two_hours
    with_live_screen(true) do
      Form.steps = [proc do |form|
        session = @screen.instance_variable_get(:@session)
        clock = session.instance_variable_get(:@started_at) + 10_801
        session.define_singleton_method(:monotonic) { clock }
        @api.ended = true
        2.times { form.timer.call }
      end]
      @screen.run(@row)
      assert_match(/point=call_finish .*elapsed_ms=10801000 /, @hub.diagnostics.report)
      assert_empty DiagnosticTrace.fields(elapsed_ms: -1, timeout_ms: 10_801_000)
    end
  end

  def test_no_duration_for_an_unanswered_call_or_final_speech_in_do_not_disturb
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        @api.ended = true
        2.times { form.timer.call }
      end]
      @screen.run(@row)
      assert_equal "Rozłączono.", @screen.spoken.last
      assert_nil @hub.calls.list.first.duration
      @api.ended = false
      EltenAPI::UI.calls_muted = true
      Form.steps = [proc do |form|
        2.times { form.timer.call }
        @api.ended = true
        2.times { form.timer.call }
      end]
      @screen.run(@row)
      assert_equal ["Rozłączono."], @screen.spoken
      assert_equal 0, @hub.calls.list.first.duration
    end
  ensure
    EltenAPI::UI.calls_muted = false
  end

  def test_live_member_mute_is_independent_from_microphone
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        members, history, input, status = form.fields
        refute members.options_menu.shortcuts.key?("m")
        2.times { form.timer.call }
        [history, input].each { |field| refute field.options_menu.shortcuts.key?("m") }
        mute_peer = members.options_menu.shortcuts.fetch("m")
        members.index = 1
        refute members.options_menu.shortcuts.key?("m")
        mute_peer.call
        refute @api.operations.any? { |op, _| op == "mute_peer" }
        members.index = 0
        mute_peer.call
        assert_match(/Użytkownik wyciszony/, status.label)
        assert_equal "Użytkownik wyciszony", @screen.spoken.last
        assert_match(/Mikrofon włączony/, status.label)
        input.options_menu.shortcuts.fetch("M").call
        assert_equal "Mikrofon wyciszony", @screen.spoken.last
        assert_match(/Mikrofon wyciszony/, status.label)
        members.options_menu.shortcuts.fetch("m").call
        assert_equal "Wyłączono wyciszenie użytkownika", @screen.spoken.last
        refute_match(/Użytkownik wyciszony/, status.label)
        assert_match(/Mikrofon wyciszony/, status.label)
        @api.failure = "mute_peer"
        members.options_menu.shortcuts.fetch("m").call
        assert_match(/Głośność/, @screen.spoken.last)
        assert @hub.live_call?
        form.cancel_button.press
      end]
      @screen.run(@row)
      changes = @api.operations.select { |op, _| op == "mute_peer" }
      assert_equal [true, false, true], changes.map { |_, q| q.fetch("enabled") }
    end
  end

  def test_live_status_updates_do_not_speak_in_background_or_during_do_not_disturb
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        members, _, _, status = form.fields
        EltenWindow.active = false
        2.times { form.timer.call }
        assert_match(/Połączono/, status.label)
        assert_empty Array(@screen.spoken)
        EltenWindow.active = true
        EltenAPI::UI.calls_muted = true
        members.options_menu.shortcuts.fetch("m").call
        assert_match(/Użytkownik wyciszony/, status.label)
        assert_empty Array(@screen.spoken)
        EltenAPI::UI.calls_muted = false
        2.times { form.timer.call }
        assert_empty Array(@screen.spoken)
        members.options_menu.shortcuts.fetch("m").call
        assert_equal ["Wyłączono wyciszenie użytkownika"], @screen.spoken
        form.cancel_button.press
      end]
      @screen.run(@row)
    end
  ensure
    EltenWindow.active = true
    EltenAPI::UI.calls_muted = false
  end

  def test_live_child_form_keeps_call_alive_and_failure_is_terminal
    with_live_screen(true) do
      Form.steps = [proc do |form|
        @hub.instance_variable_set(:@next_poll, Float::INFINITY)
        124.times { @hub.tick }
        assert_equal 124, @api.operations.count { |op, _| op == "poll" }
        @api.failure = "poll"
        3.times { @hub.tick }
        assert_equal ["end"], @api.operations.last
        form.timer.call
      end]
      @screen.run(@row)
      assert_equal 1, @api.operations.count(["end"])
      assert_equal "failed", @hub.calls.list.first.state
    end
  end

  def test_telegram_ringback_stops_even_while_a_child_dialog_pauses_the_form
    with_live_screen(true, true) do
      @api.initial_state = "ringing"
      with_ringback do |events, headset|
        @hub.instance_variable_set(:@voice_output, AudioDevices.outputs.key(headset))
        Form.steps = [proc do |form|
          assert_equal [{ loop: true, stream: "theme-calling", output_device: headset }, [:play, 0.5]], events
          @hub.instance_variable_set(:@next_poll, Float::INFINITY)
          2.times { @hub.tick }
          assert_equal :close, events.last
          form.cancel_button.press
        end]
        @screen.run(@row)
        assert_equal 3, events.size
      end
    end
  end

  def test_live_failed_chat_load_retries_after_delay
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        task = Object.new
        def task.done? = true
        def task.take = nil
        def task.close = nil
        @screen.instance_variable_set(:@loading, task)
        3.times { form.timer.call }
        assert_nil @screen.instance_variable_get(:@loading)
        @screen.instance_variable_set(:@retry_at, 0)
        2.times { form.timer.call }
        assert_equal ["62", "63"], form.fields[1].keys
        form.cancel_button.press
      end]
      @screen.run(@row)
    end
  end

  def test_live_history_correlates_scheduling_failure_timeout_and_retry_without_repeated_busy_entries
    with_live_screen(true, true) do
      Form.steps = [proc do |form|
        log = @hub.diagnostics
        tasks = EltenAPI::Tasks
        start = tasks.method(:start)
        begin
          tasks.define_singleton_method(:start) { |**| raise EltenAPI::Tasks::Busy, "private busy label" }
          3.times { @screen.send(:update_chat) }
        ensure
          tasks.define_singleton_method(:start, start)
        end
        task = Object.new
        def task.done? = true
        def task.take = Struct.new(:error).new(EltenAPI::Tasks::TimedOut.new("private timeout label"))
        def task.close = nil
        @screen.instance_variable_set(:@loading, task)
        @screen.instance_variable_set(:@loading_chat, @row)
        3.times { @screen.send(:update_chat) }
        assert_nil @screen.instance_variable_get(:@loading)
        @screen.instance_variable_set(:@retry_at, 0)
        2.times { @screen.send(:update_chat) }
        assert_equal ["62", "63"], form.fields[1].keys
        context = @screen.instance_variable_get(:@session).diagnostic_context
        rows = log.operation(context.operation).grep(/point=call_history /)
        assert_equal 1, rows.grep(/result=busy .*reason=worker_busy/).size
        assert_equal 1, rows.grep(/result=timeout .*retry=true delay_ms=5000 .*exception=EltenAPI::Tasks::TimedOut/).size
        assert_equal 1, rows.grep(/result=start .*retry=true timeout_ms=20000/).size
        assert_equal 1, rows.grep(/result=ok .*rows=2 phase=apply/).size
        refute_match(/private busy|private timeout|Łukasz/, rows.join)
        form.cancel_button.press
      end]
      @screen.run(@row)
    end
  end

  def test_live_mute_failure_ends_session
    with_live_screen(true) do
      @api.failure = "mute"
      Form.steps = [proc do |form|
        2.times { form.timer.call }
        form.fields.first.options_menu.shortcuts.fetch("M").call
      end]
      @screen.run(@row)
      assert_match(/Rozłączono/, @screen.spoken.last)
      assert_equal ["end"], @api.operations.last
    end
  end

  def test_live_answer_incoming_without_a_chat_and_end_on_disconnect
    with_live_screen(true) do
      call = @hub.calls.receive("telegram", { "event" => "call", "state" => "incoming", "name" => "A",
        "video" => false, "chat" => "2", "id" => "8" * 32, "time" => Time.now.to_i, "rejectable" => true }, Time.now.to_i)
      assert @hub.live_available?(invitation: call)
      Form.steps = [proc do |form|
        assert_equal [ListBox, Static, Button, Button], form.fields.map(&:class)
        assert_equal "active", call.state
        assert_equal ["accept"], @api.operations.first
        @hub.disconnect
        form.timer.call
      end]
      @screen.run(nil, invitation: call)
      assert_equal "ended", call.state
      assert_equal 1, @api.operations.count(["end"])
    end
  end

  def test_live_telegram_invitation_matches_account_peer_and_kind
    with_live_screen(true) do
      now = Time.now.to_i
      call = @hub.calls.receive("telegram", { "event" => "call", "state" => "incoming", "name" => "A",
        "video" => false, "chat" => "2", "id" => "a" * 32, "time" => now, "rejectable" => true }, now)
      call.chat_key = ["telegram", "other", "2"]
      refute @hub.live_available?(invitation: call)
      refute @hub.reject_source(call)
      call.chat_key = @row.key
      assert @hub.live_available?(invitation: call)
      assert @hub.reject_source(call)
      refute @hub.live_available?(chat: @row.with(id: "3"), invitation: call)
      call.group = true
      refute @hub.live_available?(invitation: call)
      assert_equal :unavailable, assert_raises(Failure) { @screen.run(@row, invitation: call) }.reason
      assert_empty @api.operations
      assert call.incoming?
    end
  end

  def test_live_conflict_only_blocks_during_a_conference_or_recording
    with_live_screen(true, true) do
      Conference.active = true
      assert_equal :busy, assert_raises(Failure) { @screen.run(@row) }.reason
      Conference.active = false
      $recording = true
      assert_equal :busy, assert_raises(Failure) { @screen.run(@row) }.reason
      assert_empty @api.operations
      assert_includes @hub.diagnostics.report, "point=call_request call_block=conference"
      assert_includes @hub.diagnostics.report, "point=call_request call_block=recording"
    end
  ensure
    $recording = false
    Conference.active = false
  end
end
