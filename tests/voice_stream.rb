class VoiceStreamTest < Minitest::Test
  include Communicator

  class Pipe
    attr_reader :actions, :frames, :initial, :muted
    attr_accessor :state, :bad, :mismatch, :fault, :signal, :duration, :stage, :participants, :reason, :individual_mute
    attr_accessor :roster

    def initialize
      @actions, @frames, @state = [], Queue.new, "ringing"
    end

    def call(q, token, timeout:)
      token.raise_if_cancelled!
      raise "unexpected request" unless q["op"] == "voice_call" && q["account"] == "a" * 32
      action = q.fetch("action")
      @initial = q if %w[dial dial_group join_group accept].include?(action)
      @actions << action
      state = action == "end" ? "ended" : @state
      r = { "state" => state, "ticket" => mismatch && action != "end" ? "x" * 32 : q["ticket"] }
      r["duration"] = duration if duration
      r["stage"] = stage if stage
      r["participants"] = participants if participants
      r["individual_mute"] = individual_mute unless individual_mute.nil?
      r.merge!(@roster) if @roster
      r["reason"] = reason if reason
      if action == "audio"
        raise Communicator::Failure.new(:offline) if fault
        @muted = q["muted"]
        @frames << q["audio"]&.dup
        r["audio"] = bad ? +"x" : ["\x01\x02".b * 960].pack("m0") if state == "connected"
      end
      signal&.call(action)
      r
    end
  end

  def setup
    @prior, $recording = $recording, false
    @account = Account.new("whatsapp", "a" * 32, "")
    @chat = Chat.new(@account, "test@lid", "Ola", 1, 0, nil, false, false, nil, false, nil, nil, "", nil, nil)
    @ticket = "b" * 32
    @token = EltenAPI::Tasks::CancellationToken.new
    @devices = CallAudioTest::Devices.new
    @audio = CallAudio.new(devices: @devices)
    @pipe = Pipe.new
    @diagnostics = Diagnostics.new
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
  end

  def teardown
    @stream.end_live(@ticket)
    @audio.close
    $recording = @prior
  end

  def command(op, **opts) = @stream.control_live(@ticket, op, @token, opts.transform_keys(&:to_s))
  def dial = @stream.start_live(@ticket, @chat, nil, @token)

  def wait_for
    Timeout.timeout(3) { sleep(0.005) until yield }
  end

  def test_muted_call_starts_without_touching_input_then_uses_requested_level
    @stream.configure_audio(CallPreferences.resolve("microphone" => "muted", "volume" => 27))
    @pipe.state = "connected"
    assert_equal true, dial["muted"]
    wait_for { !@pipe.frames.empty? }
    assert_nil @pipe.frames.pop
    assert_empty @devices.inputs
    refute $recording
    assert_equal 0.27, @devices.outputs.first.volume
    assert_equal false, command("mute", enabled: false)["muted"]
    assert_equal 1, @devices.inputs.length
    assert $recording
    assert_equal true, command("mute", enabled: true)["muted"]
    assert_equal 1, @devices.inputs.first.stops
    assert_equal 27, command("volume")["level"]
    refute $recording
  end

  def test_unavailable_push_to_talk_never_opens_input_even_for_manual_unmute
    @stream.configure_audio(CallPreferences.new(true, [], 40))
    @pipe.state = "connected"
    assert_equal :unavailable, dial["push_to_talk"]
    assert_equal :unavailable, assert_raises(Failure) { command("mute", enabled: false) }.reason
    wait_for { !@pipe.frames.empty? }
    assert_nil @pipe.frames.pop
    assert_empty @devices.inputs
    refute $recording
  end

  def test_push_to_talk_requires_a_new_press_and_releases_an_unavailable_key
    keys = [0x11, 0x20]
    EltenAPI::Keyboard.test_chord = keys
    @stream.configure_audio(CallPreferences.new(false, keys, 80))
    @pipe.state = "connected"
    assert_equal :enabled, dial["push_to_talk"]
    wait_for { @pipe.frames.size >= 2 }
    assert_empty @devices.inputs
    EltenAPI::Keyboard.test_chord = nil
    @pipe.frames.clear
    wait_for { @pipe.frames.size >= 2 }
    EltenAPI::Keyboard.test_chord = keys
    wait_for { command("poll")["talking"] }
    @devices.inputs.first.push("\x09\x01".b * 960)
    wait_for { @pipe.frames.pop(timeout: 0.1)&.unpack1("m0") == "\x09\x01".b * 960 }
    EltenAPI::Keyboard.test_chord = :lost
    wait_for { !command("poll")["talking"] }
    assert_equal 1, @devices.inputs.first.stops
    refute $recording
    EltenAPI::Keyboard.test_chord = keys
    @pipe.frames.clear
    wait_for { @pipe.frames.size >= 2 }
    refute command("poll")["talking"]
    EltenAPI::Keyboard.test_chord = nil
    @pipe.frames.clear
    wait_for { @pipe.frames.size >= 2 }
    EltenAPI::Keyboard.test_chord = keys
    wait_for { command("poll")["talking"] }
    assert_equal true, command("mute", enabled: true)["muted"]
    refute $recording
    assert_equal false, command("mute", enabled: false)["muted"]
    @pipe.frames.clear
    wait_for { @pipe.frames.size >= 2 }
    refute command("poll")["talking"]
    assert_equal 2, @devices.inputs.size
    assert_equal [1, 1], @devices.inputs.map(&:stops)
    @stream.end_live(@ticket)
    assert_match(/point=audio_exchange .*held_frames=[1-9]/, @diagnostics.report)
  ensure
    EltenAPI::Keyboard.test_chord = nil
  end

  def test_lost_output_during_call_releases_capture_and_does_not_choose_another_output
    @pipe.state = "connected"
    dial
    @devices.outputs.first.define_singleton_method(:buffered_frames) { raise IOError, "private device" }
    wait_for { @pipe.actions.last == "end" }
    assert_equal :voice_output, command("poll")["failure"]
    assert_equal 1, @devices.inputs.first.stops
    assert_equal 1, @devices.outputs.size
    assert_equal 1, @devices.outputs.first.closes
    refute_includes @diagnostics.report, "private device"
    refute $recording
  end

  def test_voice_dial_waits_for_peer_and_forwards_pcm_without_disk
    assert_equal "ringing", dial["state"]
    assert_empty @devices.inputs
    @pipe.state = "connected"
    assert_equal "connected", command("poll")["state"]
    input, output = @devices.inputs.first, @devices.outputs.first
    sample = "\x48\x03".b * 960
    input.push(sample.dup)
    wait_for { @pipe.frames.pop(timeout: 0.1)&.unpack1("m0") == sample }
    wait_for { output.starts == 1 }
    assert_equal 37, command("volume", level: 37)["level"]
    assert_equal true, command("mute", enabled: true)["muted"]
    assert_equal 1, input.stops
    @pipe.frames.clear
    wait_for { !@pipe.frames.empty? }
    assert_nil @pipe.frames.pop
    assert_equal true, command("mute_peer", enabled: true)["peer_muted"]
    assert_equal 1, output.closes
    assert_equal false, command("mute", enabled: false)["muted"]
    assert_equal 2, @devices.inputs.length
    @stream.end_live("c" * 32)
    assert_equal "connected", command("poll")["state"]
    @pipe.state = "ended"
    wait_for { @pipe.actions.last == "end" }
    assert_equal "ended", command("poll")["state"]
    assert_equal 1, @devices.inputs.last.stops
    refute $recording
    @stream.end_live(@ticket)
    assert_equal 1, @pipe.actions.count("end")
  end

  def test_mute_releases_microphone_while_the_pipe_is_waiting
    entered, resume = Queue.new, Queue.new
    @pipe.state = "connected"
    @pipe.signal = proc do |action|
      if action == "audio"
        @pipe.signal = nil
        entered << true
        resume.pop(timeout: 3)
      end
    end
    dial
    assert entered.pop(timeout: 1)
    Timeout.timeout(1) { command("mute", enabled: true) }
    assert_equal 1, @devices.inputs.first.stops
    refute $recording
    @pipe.frames.clear
    resume << true
    wait_for { !@pipe.frames.empty? }
    assert_nil @pipe.frames.pop
  ensure
    resume << true
  end

  def test_voice_rejects_bad_reply_and_cleans_up
    @pipe.mismatch = true
    assert_raises(Failure) { dial }
    assert_equal %w[dial end], @pipe.actions
    assert_empty @devices.inputs
  end

  def test_in_flight_cancellation_during_mute_is_distinct_from_a_timeout
    @pipe.state = "connected"
    @pipe.signal = proc do |action|
      next unless action == "audio"
      @pipe.signal = nil
      command("mute", enabled: true)
      raise EltenAPI::Tasks::Cancelled
    end
    dial
    wait_for { @pipe.frames.size >= 2 }
    assert command("poll")["muted"]
    @stream.end_live(@ticket)
    summary = @diagnostics.report.lines.grep(/point=audio_exchange /)
    assert_equal 1, summary.size
    assert_includes summary.first, "cancelled_frames=1"
    refute_match(/timed_out_frames|busy_frames/, summary.first)
  end

  def test_voice_channel_is_tied_to_one_ticket_even_when_setup_fails
    events = []
    @pipe.define_singleton_method(:open_voice_channel) { |ticket, token| events << [:open, ticket, token] }
    @pipe.define_singleton_method(:close_voice_channel) { |ticket| events << [:close, ticket] }
    @pipe.signal = proc { |action| events << action }
    @pipe.mismatch = true
    assert_raises(Failure) { dial }
    @stream.end_live(@ticket)
    assert_equal [[:open, @ticket, @token], "dial", "end", [:close, @ticket]], events
    events.clear
    @stream = VoiceStream.new(@pipe, @account, audio: @audio)
    @pipe.define_singleton_method(:open_voice_channel) { |*, **| raise Communicator::Failure.new(:offline) }
    assert_raises(Failure) { dial }
    assert_equal [[:close, @ticket]], events
  end

  def test_voice_channel_is_released_even_on_nonlocal_cancellation
    events = []
    @pipe.define_singleton_method(:open_voice_channel) { |ticket, _| events << [:open, ticket] }
    @pipe.define_singleton_method(:close_voice_channel) { |ticket| events << [:close, ticket] }
    @pipe.signal = proc { |action| throw :cancel, true if action == "dial" }
    assert catch(:cancel) { dial; false }
    assert_equal %w[dial end], @pipe.actions
    assert_equal [[:open, @ticket], [:close, @ticket]], events
    refute $recording
  end

  def test_voice_remote_hangup_already_released_ticket_is_not_a_cleanup_error
    closed = []
    @pipe.define_singleton_method(:close_voice_channel) { |ticket| closed << ticket }
    @pipe.signal = proc { |action| raise Communicator::Failure.new(:unavailable) if action == "end" }
    dial
    @pipe.state = "ended"
    assert_equal "ended", command("poll")["state"]
    @stream.end_live(@ticket)
    assert_equal [@ticket], closed
    refute_includes @diagnostics.entries.map(&:result), :cleanup_failed
  end

  def test_voice_slow_foreground_operation_needs_no_poll_threads_and_still_detects_a_lost_client
    host = Host.new
    hub = host.hub = Hub.new(host)
    clock = 0.0
    @stream.define_singleton_method(:now) { clock }
    @pipe.state = "connected"
    source = Object.new
    stream = @stream
    source.define_singleton_method(:voice_stream) { |_output| stream }
    session = LiveSession.new(source, nil)
    session.define_singleton_method(:monotonic) { clock }
    session.start(@chat, @token)
    hub.instance_variable_set(:@live_session, session)
    tasks = EltenAPI::Tasks
    original = tasks.method(:start)
    starts = 0
    tasks.define_singleton_method(:start) { |**| starts += 1; raise EltenAPI::Tasks::Busy }
    [true, false].each do |sending|
      hub.__send__(:perform, nil, sending) do
        18.times do |index|
          clock += 0.5
          hub.tick
          next unless [1, 4, 9].include?((index + 1) / 2.0)
          previous = @pipe.frames.size
          wait_for { @pipe.frames.size > previous }
          assert_equal "connected", session.status["state"]
          assert_equal clock, @stream.instance_variable_get(:@heartbeat)
        end
      end
    end
    assert_equal 0, starts
    refute_includes @pipe.actions, "poll"
    clock += 9
    wait_for { @pipe.actions.last == "end" }
    hub.tick
    assert_equal "failed", session.status["state"]
    assert_equal :control_lost, session.status["failure"]
    assert_equal :control_lost, @diagnostics.entries.last.result
    assert_match(/result=control_lost point=call_audio .*timeout_ms=8000 gap_ms=9000/, @diagnostics.report)
    refute $recording
  ensure
    tasks.define_singleton_method(:start, original) if original
    session&.close
  end

  def test_voice_invalid_incoming_pcm_closes_microphone
    @pipe.bad = true
    @pipe.state = "connected"
    dial
    wait_for { @pipe.actions.last == "end" }
    assert_equal "failed", command("poll")["state"]
    assert_equal 1, @devices.inputs.first.stops
    assert_equal 1, @devices.outputs.first.closes
    refute $recording
  end

  def test_voice_device_failure_hangs_up_without_fallback
    @devices.failure = :recording
    @pipe.state = "connected"
    assert_equal :recording, assert_raises(Failure) { dial }.reason
    assert_equal %w[dial end], @pipe.actions
    refute $recording
  end

  def test_voice_processor_stops_on_lost_pipe
    @pipe.fault = true
    @pipe.state = "connected"
    dial
    wait_for { @pipe.actions.last == "end" }
    assert_equal "failed", command("poll")["state"]
    refute $recording
    assert_equal [[:wa_dial, :start], [:wa_dial, :ok], [:wa_call_audio, :start],
      [:wa_call_audio, :ready], [:wa_call_audio, :offline]], @diagnostics.entries.map { |e| [e.stage, e.result] }
    report = @diagnostics.report
    assert_includes report, "stage=wa_call_audio"
    [@ticket, @account.id, @chat.id, @chat.title].each { |secret| refute_includes report, secret }
  end

  def test_terminal_transport_issue_is_added_only_to_existing_audio_fault
    @pipe.state = "connected"
    @pipe.signal = proc { |action| raise Failure.new(:format, ipc_issue: :invalid_sequence) if action == "audio" }
    dial
    wait_for { @pipe.actions.last == "end" }
    assert_equal "failed", command("poll")["state"]
    rows = @diagnostics.report.lines.grep(/ipc_issue=/)
    assert_equal 1, rows.length
    assert_match(/point=call_audio .*audio_stage=exchange .*ipc_issue=invalid_sequence /, rows.first)
    refute_includes @diagnostics.report, "bridge="
  end

  def test_voice_skips_a_delayed_frame_but_stops_after_a_sustained_stall
    @pipe.state = "connected"
    dropped = Queue.new
    @pipe.signal = proc do |action|
      if action == "audio"
        @pipe.signal = nil
        dropped << true
        raise Failure.new(:timeout)
      end
    end
    @diagnostics.action(:audio_call, network: :whatsapp, surface: :call) { dial }
    assert dropped.pop(timeout: 1)
    wait_for { @devices.outputs.first.starts == 1 }
    assert_equal "connected", command("poll")["state"]
    stream = @stream
    @pipe.signal = proc do |action|
      if action == "audio"
        stream.instance_variable_set(:@last_frame, Process.clock_gettime(Process::CLOCK_MONOTONIC) - 5)
        raise Failure.new(:timeout)
      end
    end
    wait_for { @pipe.actions.last == "end" }
    assert_equal "failed", command("poll")["state"]
    assert_equal :frames_lost, @diagnostics.entries.last.result
    assert_equal 1, @devices.inputs.first.stops
    rows = @diagnostics.last_problem(network: "whatsapp")
    assert_includes rows.first, "result=start action=audio_call"
    assert_equal 2, rows.grep(/point=call_audio /).size
    assert rows.any? { |line| line.include?("result=frames_lost point=call_audio audio_stage=exchange timeout_ms=4000") }
    assert rows.any? { |line| line.match?(/result=frames_lost point=call_audio .*gap_ms=5[0-9]{3}/) }
    assert rows.any? { |line| line.match?(/point=audio_exchange .*timed_out_frames=2\b/) }
    refute_match(/a{32}|b{32}|ipc_action=voice_call/, rows.join)
  end

  def test_brief_exchange_interruptions_are_counted_once_and_do_not_end_the_call
    clock = 0.0
    exchanges = 0
    @stream.define_singleton_method(:now) { clock }
    @pipe.state = "connected"
    @pipe.signal = proc do |action|
      next unless action == "audio"
      exchanges += 1
      case exchanges
      when 1
        clock = 0.076
        raise Failure.new(:busy)
      when 2
        clock = 0.400
        raise Failure.new(:timeout)
      when 4 then @pipe.state = "ended"
      end
    end
    @diagnostics.action(:audio_call, network: :whatsapp, surface: :call) { dial }
    wait_for { @pipe.actions.last == "end" }
    assert_equal "ended", command("poll")["state"]
    rows = @diagnostics.report.lines.grep(/point=audio_exchange /)
    assert_equal 1, rows.length
    %w[module=whatsapp phase=finish elapsed_ms=400 total=5 busy_frames=1 timed_out_frames=1
      padding_frames=5 delayed_frames=2 max_exchange_ms=324 max_cycle_ms=324 received_frames=2 sent_frames=3].each do |field|
      assert_includes rows.first, field
    end
    refute_match(/a{32}|b{32}|Ola|test@lid|AQIBAg|input_silent|peer_silent|held_frames|empty_replies/, rows.first)
  end

  def test_deliberate_mute_is_not_a_lost_frame_or_a_capture_shortage
    @stream.configure_audio(CallPreferences.new(true, nil, 70))
    @pipe.state = "connected"
    dial
    command("mute_peer", enabled: true)
    wait_for { @pipe.frames.size >= 4 }
    refute_includes @diagnostics.report, "point=audio_exchange"
    @stream.end_live(@ticket)
    rows = @diagnostics.report.lines.grep(/point=audio_exchange /)
    assert_equal 1, rows.size
    assert_match(/input_silent=[1-9]/, rows.first)
    assert_match(/peer_silent=[1-9]/, rows.first)
    refute_match(/padding_frames|busy_frames|timed_out_frames|held_frames|empty_replies/, rows.first)
    assert_empty @devices.inputs
  end

  def test_voice_rejects_foreign_account
    assert_raises(Failure) { @stream.start_live(@ticket, @chat.with(account: @account.with(id: "other")), nil, @token) }
    assert_empty @pipe.actions
    assert_empty @devices.inputs
  end

  def test_group_dial_requires_a_freshly_verified_whatsapp_chat
    group = @chat.with(id: "12345@g.us", title: "Klub", group: true)
    verify = ->(chat, invite) { !invite && chat == group }
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, verify: verify)
    assert_raises(Failure) { @stream.start_live(@ticket, group.with(id: "2@g.us"), nil, @token) }
    assert_empty @pipe.actions
    @pipe.state = "connecting"
    @stream.start_live(@ticket, group, nil, @token)
    assert_equal %w[dial_group], @pipe.actions
    assert_equal group.id, @pipe.initial["chat"]
    assert_empty @devices.inputs
    assert CallHistory.new.outgoing(group).group
  end

  def test_joining_an_active_room_never_dials_the_group
    group = @chat.with(id: "12345@g.us", title: "Klub", group: true, group_call_ref: "a" * 32)
    verify = ->(chat, invitation) { !invitation && chat == group }
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, verify: verify)
    assert_raises(Failure) { @stream.start_live(@ticket, group.with(group_call_ref: nil), nil, @token) }
    assert_empty @pipe.actions
    @pipe.state = "connecting"
    @stream.start_live(@ticket, group, nil, @token)
    assert_equal %w[join_group], @pipe.actions
    assert_equal group.group_call_ref, @pipe.initial["id"]
    assert_equal group.id, @pipe.initial["chat"]
    assert_empty @devices.inputs
  end

  def test_group_join_only_accepts_the_offer_for_the_exact_whatsapp_group
    now = Time.now.to_i
    group = @chat.with(id: "12345@g.us", title: "Klub", group: true)
    event = { "event" => "call", "id" => "c" * 32, "state" => "incoming", "time" => now,
      "chat" => group.id, "video" => false, "voice" => true, "group" => true }
    invite = CallHistory.new.receive("whatsapp", event, now)
    assert_raises(Failure) { @stream.start_live(@ticket, group, nil, @token) }
    assert_raises(Failure) { @stream.start_live(@ticket, group.with(group: false), invite, @token) }
    assert_raises(Failure) { @stream.start_live(@ticket, group.with(id: "2@g.us"), invite, @token) }
    assert_empty @pipe.actions
    @pipe.state = "connecting"
    assert_equal "connecting", @stream.start_live(@ticket, group, invite, @token)["state"]
    assert_equal %w[accept], @pipe.actions
    assert_equal [group.id, invite.id], @pipe.initial.values_at("chat", "id")
    assert_empty @devices.inputs
    @pipe.participants = ["Ada\n", "60@lid", "+48 000 000", "Ola", nil]
    @pipe.individual_mute = true
    assert_equal ["Ada", "", "", "Ola", ""], command("poll")["participants"]
    refute command("poll").key?("muted_members")
    @pipe.participants = nil
    assert_equal 5, command("poll")["participants"].size
    @pipe.participants = []
    assert_empty command("poll")["participants"]
    refute_includes @diagnostics.report, "Ada"
    @pipe.state = "connected"
    assert_equal "connected", command("poll")["state"]
    assert_equal true, command("mute_peer", enabled: true)["peer_muted"]
    @stream.end_live(@ticket)
    assert_equal 1, @devices.inputs.first.stops
    assert_equal 1, @pipe.actions.count("end")
    refute_includes @pipe.actions, "dial"
  end

  def test_messenger_dial_binds_to_a_validated_group_reference
    @account = @account.with(network: "messenger")
    group = @chat.with(account: @account, group: true)
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, verify: ->(*) { true })
    [nil, "invalid", "g" * 64].each do |ref|
      assert_raises(Failure) { @stream.start_live(@ticket, group.with(group_call_ref: ref), nil, @token) }
    end
    assert_empty @pipe.actions
    group = group.with(group_call_ref: "a" * 64)
    @stream.start_live(@ticket, group, nil, @token)
    assert_equal %w[dial_group], @pipe.actions
    assert_equal group.group_call_ref, @pipe.initial["id"]
    @pipe.state, @pipe.reason = "failed", "group_unavailable"
    assert_equal :ms_group_unavailable, command("poll")["failure"]
    assert_empty @devices.inputs
  end

  def test_active_call_rejects_video_commands
    @pipe.state = "connected"
    dial
    %w[cameras camera dial_video accept_video].each do |action|
      assert_raises(Failure) { command(action) }
      refute_includes @pipe.actions, action
    end
  end

  def test_telegram_hand_waits_for_permission_and_never_opens_the_microphone
    @account = @account.with(network: "telegram")
    @stream = TelegramPCM.new(@pipe, @account, audio: @audio)
    pipe = @pipe
    def pipe.start_live(*) = { "state" => "connected", "listen_only" => true, "hand_raised" => false }
    def pipe.end_live(*) = nil
    def pipe.control_live(_, action, token, options, _timeout = nil)
      token.raise_if_cancelled!
      frames << [action, options] if %w[raise_hand request_speaker].include?(action)
      { "state" => "connected", "listen_only" => true }.merge(state)
    end
    @pipe.state = { "hand_raised" => false }
    @stream.start_live(@ticket, @chat.with(account: @account, group: true), nil, @token)
    assert_raises(Failure) { command("request_speaker") }
    assert_raises(Failure) { command("raise_hand", enabled: false) }
    refute command("raise_hand", enabled: true)["hand_raised"]
    assert_equal ["raise_hand", { "enabled" => true }], @pipe.frames.pop
    @pipe.state = { "hand_raised" => true }
    wait_for { command("poll")["hand_raised"] }
    @pipe.state = { "can_request_speaker" => true }
    wait_for { command("poll")["can_request_speaker"] }
    assert_raises(Failure) { command("raise_hand", enabled: true) }
    assert command("request_speaker")["muted"]
    assert_equal ["request_speaker", {}], @pipe.frames.pop
    @pipe.state = { "listen_only" => false }
    wait_for { !command("poll")["listen_only"] }
    assert command("poll")["muted"]
    assert_empty @devices.inputs
  end

  def test_telegram_moderator_can_close_but_never_reopen_the_microphone
    @account = @account.with(network: "telegram")
    @stream = TelegramPCM.new(@pipe, @account, audio: @audio)
    pipe = @pipe
    def pipe.start_live(*) = { "state" => "connected", "listen_only" => true }
    def pipe.end_live(*) = nil
    def pipe.control_live(_, action, token, options, _timeout = nil)
      token.raise_if_cancelled!
      frames << options["audio"]&.dup
      { "state" => "connected", "listen_only" => state }
    end
    @pipe.state = true
    status = @stream.start_live(@ticket, @chat.with(account: @account, group: true), nil, @token)
    assert status["listen_only"]
    assert status["muted"]
    assert_raises(Failure) { command("mute", enabled: false) }
    assert_empty @devices.inputs
    @pipe.state = false
    wait_for { !command("poll")["listen_only"] }
    assert command("poll")["muted"]
    refute command("mute", enabled: false)["muted"]
    assert_equal 1, @devices.inputs.size
    @pipe.state = true
    wait_for { command("poll")["listen_only"] }
    assert_equal 1, @devices.inputs.first.stops
    assert command("poll")["muted"]
    @pipe.state = false
    wait_for { !command("poll")["listen_only"] }
    assert command("poll")["muted"]
    assert_equal 1, @devices.inputs.size
  end

  def test_messenger_group_join_preserves_names_but_only_reports_the_change_reason
    @account = @account.with(network: "messenger")
    group = @chat.with(account: @account, id: "23456789", group: true)
    now = Time.now.to_i
    invite = CallHistory.new.receive("messenger",
      { "event" => "call", "id" => "c" * 64, "state" => "incoming", "time" => now,
        "chat" => group.id, "video" => false, "voice" => true, "group" => true }, now)
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
    assert_raises(Failure) { @stream.start_live(@ticket, group, invite, @token) }
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics, verify: proc { true })
    assert_raises(Failure) { @stream.start_live(@ticket, nil, invite, @token) }
    assert_raises(Failure) { @stream.start_live(@ticket, group, nil, @token) }
    assert_raises(Failure) { @stream.start_live(@ticket, group.with(group: false), invite, @token) }
    assert_empty @pipe.actions
    @pipe.state = "connecting"
    @stream.start_live(@ticket, group, invite, @token)
    assert_equal %w[accept], @pipe.actions
    assert_equal [group.id, invite.id], @pipe.initial.values_at("chat", "id")
    @pipe.participants = ["Zofia", "42@msgr", "3467", "Łucja"]
    @pipe.reason = "group_changed"
    result = command("poll")
    assert_equal ["Zofia", "", "", "Łucja"], result["participants"]
    refute result.key?("failure")
    assert_empty @devices.inputs
    @pipe.participants = nil
    @pipe.state = "connected"
    assert_equal "connected", command("poll")["state"]
    @pipe.state = "failed"
    wait_for { @pipe.actions.last == "end" }
    result = command("poll")
    assert_equal "failed", result["state"]
    assert_equal :group_changed, result["failure"]
    assert_equal 1, @devices.inputs.first.stops
    assert_equal 1, @devices.outputs.first.closes
    refute_includes @pipe.actions, "dial"
    [group.id, invite.id, "Zofia", "Łucja"].each { |name| refute_includes @diagnostics.report, name }
  end

  def test_messenger_voice_individual_mutes_follow_a_fixed_roster_even_while_microphone_is_muted
    @account = @account.with(network: "messenger")
    group = @chat.with(account: @account, group: true)
    now = Time.now.to_i
    invite = CallHistory.new.receive("messenger",
      { "event" => "call", "id" => "c" * 64, "state" => "incoming", "time" => now,
        "chat" => group.id, "video" => false, "voice" => true, "group" => true }, now)
    @pipe.state = "connected"
    @pipe.individual_mute = true
    @pipe.participants = ["Ada", "Ada", "", "Jan"]
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics, verify: proc { true })
    roster = @stream.start_live(@ticket, group, invite, @token)["participants"]
    @pipe.participants = @pipe.individual_mute = nil
    assert_empty command("poll")["muted_members"]
    assert_raises(Failure) { command("mute_member", index: -1, enabled: true, participants: roster) }
    assert_raises(Failure) { command("mute_member", index: 4, enabled: true, participants: roster) }
    assert_raises(Failure) { command("mute_member", index: 1, enabled: true, participants: roster.dup) }
    command("mute", enabled: true)
    2.times { command("mute_member", index: 1, enabled: true, participants: roster) }
    command("mute_member", index: 3, enabled: true, participants: roster)
    wait_for { @pipe.muted == [1, 3] }
    @pipe.frames.clear
    wait_for { !@pipe.frames.empty? }
    assert_nil @pipe.frames.pop
    command("mute_member", index: 1, enabled: false, participants: roster)
    wait_for { @pipe.muted == [3] }
    command("mute_member", index: 3, enabled: false, participants: roster)
    wait_for { @pipe.muted.nil? }
    @pipe.participants = ["Jan", "Ada", "Ada", ""]
    wait_for { @pipe.actions.last == "end" }
    assert_equal :group_changed, command("poll")["failure"]
    refute_includes @diagnostics.report, "Ada"
  end

  def start_messenger_group(roster, state: "connected")
    @account = @account.with(network: "messenger")
    group = @chat.with(account: @account, group: true, group_call_ref: "c" * 64)
    @pipe.state, @pipe.roster = state, roster
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics, verify: proc { true })
    @stream.start_live(@ticket, group, nil, @token)
  end

  def test_messenger_mute_stays_with_slot_across_reorder_replacement_absence_and_return
    first = { "participants" => ["Ada", "Ada"], "participant_slots" => [6, 0], "individual_mute" => true }
    initial = start_messenger_group(first)
    assert initial["participant_slots"].frozen?
    names = initial["participants"]
    command("mute_member", index: 0, enabled: true, participants: names)
    wait_for { @pipe.muted == [6] }
    assert_same names, command("poll")["participants"]
    @pipe.roster = first.merge("participant_slots" => [0, 6])
    wait_for { command("poll")["participant_slots"] == [0, 6] }
    assert_raises(Failure) { command("mute_member", index: 0, enabled: false, participants: names) }
    @pipe.roster = first.merge("participant_slots" => [0, 2])
    wait_for { command("poll")["participant_slots"] == [0, 2] }
    command("mute_member", index: 1, enabled: true, participants: command("poll")["participants"])
    wait_for { @pipe.muted == [6, 2] }
    @pipe.roster = first.merge("participants" => [], "participant_slots" => [])
    wait_for { command("poll")["participants"].empty? }
    assert_equal [6, 2], command("poll")["muted_members"]
    @pipe.roster = first
    wait_for { command("poll")["participant_slots"] == [6, 0] }
    command("mute_member", index: 0, enabled: false, participants: command("poll")["participants"])
    wait_for { @pipe.muted == [2] }
    @pipe.roster = first.except("participant_slots")
    wait_for { @pipe.actions.last == "end" }
    assert_equal :group_changed, command("poll")["failure"]
    refute_includes @diagnostics.report, "Ada"
  end

  def test_messenger_rejects_malformed_slots_before_opening_audio
    valid = { "participants" => ["Ada", "Ewa"], "participant_slots" => [6, 0], "individual_mute" => true }
    invalid = [nil, "2", [0], [1, 1], [-1, 1], [1, 7], [nil, 2], [0, "1"], [0, 1.0]].map do |slots|
      valid.merge("participant_slots" => slots)
    end
    invalid << valid.except("participants") << valid.except("individual_mute") << valid.merge("individual_mute" => false)
    invalid.each do |roster|
      result = start_messenger_group(roster)
      assert_equal ["failed", :group_changed], result.values_at("state", "failure"), roster.inspect
      @stream.end_live(@ticket)
    end
    assert_empty @devices.inputs
    assert_empty @devices.outputs
  end

  def test_messenger_mute_discards_a_frame_already_in_flight
    entered, resume = Queue.new, Queue.new
    @pipe.signal = proc do |action|
      next unless action == "audio"
      entered << (@pipe.muted || [])
      resume.pop(timeout: 3)
    end
    roster = { "participants" => ["Ada"], "participant_slots" => [6], "individual_mute" => true }
    initial = start_messenger_group(roster)
    assert_equal [], entered.pop(timeout: 2)
    command("mute_member", index: 0, enabled: true, participants: initial["participants"])
    resume << true
    assert_equal [6], entered.pop(timeout: 2)
    assert_empty @devices.outputs.first.frames
    @pipe.signal = nil
    resume << true
    wait_for { !@devices.outputs.first.frames.empty? }
    @stream.end_live(@ticket)
    assert_match(/point=audio_exchange .*mix_skips=1\b/, @diagnostics.report)
  ensure
    @pipe.signal = nil
    resume << true
  end

  def test_messenger_rejects_an_invalid_repeat_or_switch_from_fixed_roster
    first = { "participants" => ["Ada"], "participant_slots" => [3], "individual_mute" => true }
    start_messenger_group(first, state: "ringing")
    @pipe.roster = first.merge("participant_slots" => [3.0])
    assert_equal :group_changed, command("poll")["failure"]
    @stream.end_live(@ticket)
    start_messenger_group(first.except("participant_slots"), state: "ringing")
    @pipe.roster = first
    assert_equal :group_changed, command("poll")["failure"]
  end

  def test_messenger_omitted_slots_preserve_snapshot_until_hangup
    first = { "participants" => ["Ada"], "participant_slots" => [3], "individual_mute" => true }
    initial = start_messenger_group(first, state: "ringing")
    @pipe.roster = {}
    assert_same initial["participants"], command("poll")["participants"]
    @pipe.roster = { "participants" => [] }
    @pipe.duration, @pipe.state = 61, "ended"
    assert_equal ["ended", 61, nil], command("poll").values_at("state", "duration", "failure")
  end

  def test_messenger_group_change_while_waiting_does_not_open_audio
    @account = @account.with(network: "messenger")
    group = @chat.with(account: @account, id: "23456789", group: true)
    now = Time.now.to_i
    invitation = CallHistory.new.receive("messenger",
      { "event" => "call", "id" => "c" * 64, "state" => "incoming", "time" => now,
        "chat" => group.id, "video" => false, "voice" => true, "group" => true }, now)
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics, verify: proc { true })
    @pipe.state = "connecting"
    @stream.start_live(@ticket, group, invitation, @token)
    @pipe.state, @pipe.reason = "failed", "group_changed"
    assert_equal :group_changed, command("poll")["failure"]
    assert_empty @devices.inputs
  end

  def test_messenger_pump_retains_worker_metadata_without_writing_to_disk
    @account = @account.with(network: "messenger")
    @chat = @chat.with(account: @account, id: "23456789")
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
    store = Object.new
    writes = []
    store.define_singleton_method(:append) { |line| writes << [Thread.current, line] }
    @diagnostics.instance_variable_set(:@store, store)
    @pipe.state = "connected"
    @pipe.signal = proc do |action|
      next unless action == "audio"
      @pipe.state = "ended" if @pipe.stage
      @pipe.stage = "connected"
    end
    @diagnostics.action(:audio_call, network: :messenger, surface: :call) { dial }
    wait_for { @pipe.actions.last == "end" }
    @stream.end_live(@ticket)
    @diagnostics.flush
    assert writes.all? { |thread, _| thread.equal?(Thread.current) }
    rows = writes.flat_map { |_, lines| lines.lines }
    assert_equal 1, rows.grep(/stage=ms_setup result=media_connected .*thread=worker-\d+/).size
    assert_equal 1, rows.grep(/point=audio_exchange .*thread=worker-\d+/).size
    assert_equal 1, rows.map { |row| row[/ trace=(\S+)/, 1] }.uniq.size
    assert_equal (1..rows.size).to_a, rows.map { |row| row[/ seq=(\d+)/, 1].to_i }
  end

  def test_messenger_setup_report_keeps_only_recognised_changes_after_many_polls
    @account = @account.with(network: "messenger")
    @chat = @chat.with(account: @account, id: "23456789")
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
    @pipe.state, @pipe.stage = "connecting", "invitation"
    assert_equal :waiting_invitation, dial["stage"]
    ["invitation", @chat.title, "offer", "join", "join_sent", "join_sent", "joined"].each do |stage|
      @pipe.stage = stage
      command("poll")
    end
    @pipe.state = "ringing"
    2.times { command("poll") }
    assert_empty @devices.inputs
    steps = @diagnostics.entries.select { |e| e.stage == :ms_setup }.map(&:result)
    assert_equal %i[waiting_invitation preparing_offer sending_join join_sent joined peer_ringing], steps
    @diagnostics.record(:ms_call_end, :call_missed)
    150.times { @diagnostics.record(:poll, :ok) }
    report = @diagnostics.report
    assert_includes report, "stage=ms_dial result=ok"
    assert_includes report, "result=joined"
    assert_equal 1, report.scan("result=peer_ringing").size
    [@ticket, @account.id, @chat.id, @chat.title].each { |secret| refute_includes report, secret }
  end

  def test_delayed_messenger_authentication_error_is_reported_without_opening_audio
    @account = @account.with(network: "messenger")
    @chat = @chat.with(account: @account, id: "23456789")
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
    @pipe.signal = proc { |action| raise Failure.new(:encryption) if action == "poll" }
    assert_equal "ringing", dial["state"]
    response = command("poll")
    assert_equal "failed", response["state"]
    assert_equal :voice_encryption, response["failure"]
    assert_equal :voice_encryption, @diagnostics.entries.last.result
    assert_empty @devices.inputs
    assert_empty @devices.outputs
  end

  def test_messenger_voice_waits_for_connected_and_keeps_final_duration_private
    @account = @account.with(network: "messenger")
    @chat = @chat.with(account: @account, id: "23456789")
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
    @pipe.state, @pipe.duration = "connecting", 18
    refute dial.key?("duration")
    assert_empty @devices.inputs
    assert_empty @devices.outputs
    assert_equal({ "op" => "voice_call", "action" => "dial", "account" => @account.id,
      "chat" => @chat.id, "ticket" => @ticket }, @pipe.initial)
    @pipe.state = "connected"
    refute command("poll").key?("duration")
    sample = "\x23\x01".b * 960
    @devices.inputs.fetch(0).push(sample.dup)
    wait_for { @pipe.frames.pop(timeout: 0.1)&.unpack1("m0") == sample }
    wait_for { @devices.outputs.first.starts == 1 }
    @pipe.state = "ended"
    wait_for { @pipe.actions.last == "end" }
    assert_equal 18, command("poll")["duration"]
    assert_equal 1, @devices.inputs.first.stops
    assert_equal 1, @devices.outputs.first.closes
    assert_equal [:ms_dial, :ms_call_audio], @diagnostics.entries.map(&:stage).uniq
    report = @diagnostics.report
    assert_includes report, "stage=ms_call_audio"
    [@ticket, @account.id, @chat.id, @chat.title, "WhatsApp"].each { |secret| refute_includes report, secret }
  end

  def test_messenger_ignores_invalid_duration_and_unauthenticated_media
    @account = @account.with(network: "messenger")
    @chat = @chat.with(account: @account)
    ["10", -3, 86_401].each do |duration|
      @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
      @pipe.state, @pipe.duration = "ended", duration
      refute dial.key?("duration")
      @stream.end_live(@ticket)
    end
    @stream = VoiceStream.new(@pipe, @account, audio: @audio, diagnostics: @diagnostics)
    @pipe.signal = proc { |action| raise Failure.new(:encryption) if action == "dial" }
    assert_equal :voice_encryption, assert_raises(Failure) { dial }.reason
    assert_empty @devices.inputs
    assert_empty @devices.outputs
    assert_equal "end", @pipe.actions.last
    assert_equal :voice_encryption, @diagnostics.entries.last.result
  end
end

class CallTest
  def with_voice_support
    original = CallAudio.method(:available?)
    CallAudio.define_singleton_method(:available?) { true }
    yield
  ensure
    CallAudio.define_singleton_method(:available?, original)
  end

  def test_expired_or_replaced_room_does_not_turn_join_into_dial
    with_voice_support do
      group = handoff_chat("whatsapp", group: true, voice_codec: "pcm48", group_dial: true, group_ref: "a" * 32)
      screen = ThreadView.new(@hub, @view, group)
      menu = TestMenu.new
      screen.send(:call_menu, menu, group)
      alerts = []
      screen.define_singleton_method(:alert) { |text| alerts << text }
      screen.define_singleton_method(:with_call_view) { raise "stale group call" }
      [nil, "b" * 32].each do |replacement|
        @hub.inbox.chats[group.key] = group.with(group_call_ref: replacement)
        menu.choose(/Dołącz/)
        assert_equal "Nie można już dołączyć do tej rozmowy grupowej.", alerts.last
      end
      assert_equal 2, alerts.size
      assert_empty @pipe.requests
    end
  end

  def test_whatsapp_join_menu_requires_the_current_room
    with_voice_support do
      group = handoff_chat("whatsapp", group: true, voice_codec: "pcm48", group_dial: true, group_ref: "a" * 32)
      assert_equal "a" * 32, group.group_call_ref
      assert_equal "Dołącz do trwającej rozmowy grupowej w WhatsAppie", @view.live_call_options(group)[:audio_call]
      assert_empty @view.live_call_options(group.with(group_call_ref: "b" * 32))
      assert_empty @view.live_call_options(group.with(group_call_ref: nil))
    end
  end

  def test_group_menu_requires_whatsapp_group_dial_and_current_identity
    with_voice_support do
      group = handoff_chat("whatsapp", group: true, voice_codec: "pcm48", group_dial: true)
      assert_equal({audio_call: "Zadzwoń głosowo do całej grupy w EGK"}, @view.live_call_options(group))
      assert_empty @view.live_call_options(group.with(group: false))
      assert_empty @view.live_call_options(group.with(title: "Nowa nazwa"))
      assert_empty @view.live_call_options(group.with(readonly: true))
      old = handoff_chat("whatsapp", group: true, voice_codec: "pcm48")
      assert_empty @view.live_call_options(old)
      other = handoff_chat("messenger", group: true, voice_codec: "pcm48", group_dial: true)
      refute @view.live_call_options(other).key?(:audio_call)
      refute @view.live_call_options(other).key?(:video_call)
    end
  end

  def test_voice_native_precedes_explicit_alternative
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      options = @view.live_call_options(chat)
      assert_equal :audio_call, options.keys.first
      assert options.key?(:call_handoff) if Communicator.binary_target.start_with?("windows-")
      refute options.key?(:video_call)
      refute @hub.live_available?(chat: chat.with(title: "Nowy kontakt"))
      @pipe.events << event.merge("voice" => true)
      @hub.tick_calls
      call = @hub.calls.list.first
      assert @hub.live_available?(invitation: call)
      assert_equal :answer, @screen.send(:actions, call).keys.first
      @pipe.events << event("answered")
      @hub.tick_calls
      refute @hub.live_available?(invitation: call)
      assert_empty @pipe.requests
      assert_nil @screen.url
    end
  end

  def test_voice_alternative_never_opens_on_failure_and_dial_does_not_prompt
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = []
      def @pipe.call(q, token, **)
        @requests << q["action"]
        raise Communicator::Failure.new(:unavailable)
      end
      assert_equal :voice_call, assert_raises(Failure) { screen.run(chat) }.reason
      assert_equal %w[dial end], @pipe.requests
      assert_nil screen.prompts
      refute @hub.live_call?
      assert_nil @screen.url
    end
  end

  def test_voice_answer_button_opens_conference_mutes_and_ends_the_same_call
    check_native_voice_answer("whatsapp", "a" * 32)
  end

  def test_storage_never_runs_under_the_stream_lock_or_between_hangup_and_capture_stop
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      source = @hub.live_source("whatsapp")
      log = @hub.diagnostics
      pipe = VoiceStreamTest::Pipe.new
      pipe.state = "connected"
      devices = CallAudioTest::Devices.new
      stream = VoiceStream.new(pipe, source.account, audio: CallAudio.new(devices: devices), diagnostics: log)
      lock = stream.instance_variable_get(:@lock)
      source.define_singleton_method(:voice_stream) { |_output| stream }
      source.define_singleton_method(:history) { |*| Struct.new(:items).new([]) }
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true]
      writes = []
      hanging_up = false
      store = Object.new
      store.define_singleton_method(:append) do |lines|
        writes << [lock.owned?, hanging_up && devices.inputs.first.stops.zero?, lines]
      end
      Form.steps = [proc do |form|
        assert_equal 0, devices.inputs.first.stops
        form.timer.call
        hanging_up = true
        form.cancel_button.press
      end]
      previous_store = log.instance_variable_get(:@store)
      begin
        log.instance_variable_set(:@store, store)
        screen.run(chat)
        log.flush
      ensure
        log.instance_variable_set(:@store, previous_store)
      end
      refute writes.any? { |locked, active, _| locked || active }
      assert_equal 1, devices.inputs.first.stops
      rows = writes.map(&:last).join("\n")
      assert_includes rows, "stage=wa_call_audio result=ready"
      assert_includes rows, "result=confirmed point=call_request"
      assert_includes rows, "point=call_finish"
      assert_includes rows, "stage=wa_call_end result=disconnected"
    end
  end

  def test_both_pcm_clients_use_the_confirmed_microphone_mode_and_conference_volume
    with_voice_support do
      EltenAPI::LocalConfig.conference = { "ConferenceVolume" => 43, "ConferencePushToTalk" => true,
        "ConferencePushToTalkKeys" => [] }
      %w[whatsapp messenger].each do |network|
        chat = handoff_chat(network, voice_codec: "pcm48")
        @hub.configure(@hub.configured, false, false, call_preferences: { "microphone" => "conference" })
        source = @hub.live_source(network)
        pipe = VoiceStreamTest::Pipe.new
        devices = CallAudioTest::Devices.new
        pipe.state = "connected"
        source.define_singleton_method(:voice_stream) do |_key|
          VoiceStream.new(pipe, account, audio: CallAudio.new(devices: devices))
        end
        source.define_singleton_method(:history) { |*| Struct.new(:items).new([]) }
        screen = TelegramTest::LiveScreen.new(@view, @hub)
        screen.answers = [true, true]
        Form.steps = [proc do |form|
          members, _, _, status = form.fields
          assert_match(/Mikrofon wyciszony/, status.label)
          refute members.options_menu.shortcuts.key?("M")
          assert_equal 0.43, devices.outputs.first.volume
          assert_empty devices.inputs
          refute $recording
          form.cancel_button.press
        end]
        screen.run(chat)
        refute Array(screen.prompts).any? { |text| text.include?("mikrofonu") }
        assert_empty devices.inputs
        assert_equal 1, devices.outputs.first.closes
      end
    end
  ensure
    EltenAPI::LocalConfig.conference = nil
  end

  def test_messenger_voice_answer_button_opens_conference_mutes_and_ends_the_same_call
    check_native_voice_answer("messenger", "b" * 64)
  end

  def check_native_voice_answer(network, id)
    with_voice_support do
      handoff_chat(network, voice_codec: "pcm48")
      previous, $recording = $recording, false
      @pipe.events << event("incoming", id).merge("voice" => true)
      @hub.tick_calls
      invitation = @hub.calls.list.first
      devices = CallAudioTest::Devices.new
      transport = VoiceStreamTest::Pipe.new
      transport.state = "connected"
      source = @hub.live_source(network)
      diagnostics = @hub.diagnostics
      source.define_singleton_method(:voice_stream) do |_key|
        VoiceStream.new(transport, account, audio: CallAudio.new(devices: devices), diagnostics: diagnostics)
      end
      source.define_singleton_method(:history) { |*| Struct.new(:items).new([]) }
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true, true]
      LiveCallView.define_singleton_method(:new) { |*| screen }
      begin
        Form.steps = [
          proc do |form|
            assert_empty devices.inputs
            assert_empty transport.actions
            answer = form.fields.grep(Button).first
            assert_equal "Odbierz w EGK", answer.label
            answer.press
          end,
          proc do |form|
            members, history, input, status = form.fields
            assert @hub.live_call?
            assert_equal "active", invitation.state
            assert_equal "accept", transport.actions.first
            assert_equal id, transport.initial["id"]
            assert_equal invitation.chat, transport.initial["chat"]
            assert_equal 1, devices.inputs.length
            @pipe.events << event("answered", id)
            @hub.tick_calls
            assert_equal "active", invitation.state
            2.times { form.timer.call }
            assert_instance_of ListBox, history
            members.options_menu.shortcuts.fetch("m").call
            assert_match(/Użytkownik wyciszony/, status.label)
            assert_equal 1, devices.outputs.first.closes
            input.options_menu.shortcuts.fetch("M").call
            assert_match(/Mikrofon wyciszony/, status.label)
            assert_equal 1, devices.inputs.first.stops
            assert members.options_menu.shortcuts.key?("u")
            form.cancel_button.press
          end
        ]
        @screen.run(key: invitation.key)
        assert_empty Form.steps
        assert_match(/#{NETWORKS.fetch(network)}.*Anna.*mikrofonu.*Odebrać/, screen.prompts.first)
        assert_includes diagnostics.entries.map(&:stage), network == "whatsapp" ? :wa_answer : :ms_answer
        assert_equal %w[accept end], transport.actions.reject { |a| a == "audio" }
        assert_equal "ended", invitation.state
        refute @hub.live_call?
        refute $recording
        assert_empty @pipe.requests
        assert_nil @screen.url
      ensure
        LiveCallView.singleton_class.remove_method(:new)
        $recording = previous
      end
    end
  end

  def test_voice_rejects_group_and_video_and_unknown_module
    with_voice_support do
      chat = handoff_chat("whatsapp", group: true, voice_codec: "pcm48")
      refute @hub.live_available?(chat: chat)
      chat = handoff_chat("whatsapp", voice_codec: "unknown")
      refute @hub.live_available?(chat: chat)
      handoff_chat("whatsapp", voice_codec: "pcm48")
      @pipe.events << event.merge("video" => true, "voice" => true)
      @hub.tick_calls
      refute @hub.live_available?(invitation: @hub.calls.list.first)
    end
  end

  def test_messenger_voice_only_for_verified_encrypted_private_threads
    with_voice_support do
      [{ group: true }, { encrypted: false }, { encrypted: nil }, { voice_codec: "unknown" }, { voice_codec: nil }].each do |opts|
        chat = handoff_chat("messenger", **{ voice_codec: "pcm48" }.merge(opts))
        refute @hub.live_available?(chat: chat)
        @pipe.events << event("incoming", "e" * 64).merge("voice" => true)
        @hub.tick_calls
        refute @hub.live_available?(invitation: @hub.calls.list.first)
      end
      chat = handoff_chat("messenger", voice_codec: "pcm48")
      assert_equal [:audio_call, :call_handoff], @view.live_call_options(chat).keys
      refute @hub.live_available?(chat: chat.with(readonly: true))
      refute @hub.live_available?(chat: chat.with(account: chat.account.with(id: "other")))
      refute @hub.live_available?(chat: chat.with(title: "Nowy kontakt"))
      @pipe.events << event.merge("voice" => true)
      @pipe.events << event("incoming", "c" * 64)
      @pipe.events << event("incoming", "d" * 64).merge("video" => true)
      @hub.tick_calls
      @hub.calls.list.each { |item| refute @hub.live_available?(invitation: item) }
      assert_empty @pipe.requests
      assert_nil @screen.url
    end
  end

  def test_messenger_group_requires_a_single_known_encrypted_chat_and_verified_invitation
    with_voice_support do
      chat = handoff_chat("messenger", group: true, voice_codec: "pcm48")
      client = @hub.live_source("messenger")
      token = EltenAPI::Tasks::CancellationToken.new
      original = @pipe.call({ "op" => "snapshot" }, token)
      row = original.fetch("items").first.except("voice_chat")
      @pipe.define_singleton_method(:call) { |*, **| original }
      @pipe.events << event("incoming", "b" * 64).merge("group" => true, "voice" => true)
      @hub.tick_calls
      invite = @hub.calls.list.first
      refute invite.rejectable
      refute @hub.live_available?(chat: chat)
      refute client.voice_target?(nil, invite)
      refute client.voice_target?(chat.with(group: false), invite)
      refute client.voice_target?(chat.with(account: chat.account.with(id: "other")), invite)
      refute client.voice_target?(chat.with(readonly: true), invite)
      refute client.voice_target?(chat.with(title: ""), invite)
      [[], [row, row], [row.merge("readonly" => true)], [row.merge("e2ee" => false)],
       [row.except("e2ee")], [row.merge("group" => false, "voice_chat" => true)]].each do |rows|
        original["items"] = rows
        client.snapshot(["messenger"], 40, token)
        refute @hub.live_available?(invitation: invite)
      end
      original["items"] = [row]
      client.snapshot(["messenger"], 40, token)
      assert @hub.live_available?(invitation: invite)
      refute @hub.live_available?(chat: chat)
      refute @screen.send(:actions, invite).key?(:reject)
      assert_empty @pipe.requests
    end
  end

  def test_messenger_group_dial_checks_capability_protection_and_membership
    with_voice_support do
      [false, nil].each do |encrypted|
        row = handoff_chat("messenger", group: true, encrypted: encrypted, voice_codec: "pcm48", group_dial: true, group_ref: "d" * 64)
        refute @hub.live_available?(chat: row)
      end
      row = handoff_chat("messenger", group: true, voice_codec: "pcm48", group_dial: true, group_ref: "d" * 64)
      assert @hub.live_available?(chat: row)
      assert_match(/całej grupy/, @view.live_call_options(row).fetch(:audio_call))
      refute @view.live_call_options(row).key?(:video_call)
      refute @hub.live_available?(chat: row.with(group_call_ref: "f" * 64))
      refute @hub.live_available?(chat: row.with(group_call_ref: nil))
      refute @hub.live_available?(chat: row.with(readonly: true))
    end
  end

  def test_messenger_voice_rechecks_an_invitation_after_asking_for_permission
    with_voice_support do
      chat = handoff_chat("messenger", voice_codec: "pcm48")
      id = "b" * 64
      @pipe.events << event("incoming", id).merge("voice" => true)
      @hub.tick_calls
      invitation = @hub.calls.list.first
      assert_equal :answer, @screen.send(:actions, invitation).keys.first
      refute @hub.live_available?(chat: chat.with(title: "Inna osoba"), invitation: invitation)
      @pipe.events << event("answered", id)
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true]
      assert_equal :unavailable, assert_raises(Failure) { screen.run(chat, invitation: invitation) }.reason
      assert_equal "answered", invitation.state
      assert_empty @pipe.requests
      refute @hub.live_call?
      assert_nil @screen.url
    end
  end

  def test_only_messenger_can_take_a_private_video_offer_as_voice
    with_voice_support do
      %w[whatsapp messenger].each do |network|
        row = handoff_chat(network, voice_codec: "pcm48")
        refute @view.live_call_options(row).key?(:video_call)
        length = network == "whatsapp" ? 32 : 64
        @pipe.events << event("incoming", "c" * length).merge("video" => true)
        @pipe.events << event("incoming", "b" * length).merge("video" => true, "voice" => true)
        @hub.tick_calls
        video_only = @hub.calls.list.find { |call| call.id == "c" * length }
        with_audio = @hub.calls.list.find { |call| call.id == "b" * length }
        refute_nil video_only
        refute_nil with_audio
        refute @hub.live_available?(invitation: video_only)
        assert_equal network == "messenger", !!@hub.live_available?(invitation: with_audio)
      end
    end
  end

  def test_messenger_voice_rejects_an_ambiguous_snapshot_and_withdrawn_capability
    with_voice_support do
      chat = handoff_chat("messenger", voice_codec: "pcm48")
      client = @hub.live_source("messenger")
      token = EltenAPI::Tasks::CancellationToken.new
      original = @pipe.call({ "op" => "snapshot" }, token)
      row = original.fetch("items").first
      @pipe.define_singleton_method(:call) { |*, **| original }
      [[row, row], [row.except("group")], [row.except("voice_chat")], [row.merge("voice_chat" => "true")]].each do |rows|
        original["items"] = rows
        client.snapshot(["messenger"], 40, token)
        refute @hub.live_available?(chat: chat)
      end
      original["items"] = [row]
      client.snapshot(["messenger"], 40, token)
      assert @hub.live_available?(chat: chat)
      client.close
      refute @hub.live_available?(chat: chat)
    end
  end

  def test_messenger_voice_declines_only_the_confirmed_invitation_and_needs_no_audio
    chat = handoff_chat("messenger", voice_codec: "pcm48")
    id = "c" * 64
    @pipe.events << event("incoming", id).merge("voice" => true)
    @hub.tick_calls
    invitation = @hub.calls.list.first
    assert @screen.send(:actions, invitation).key?(:reject)
    def @pipe.call(q, token, **)
      @requests << q
      { "ticket" => @requests.size == 1 ? "unrelated" : q["ticket"], "state" => "declined" }
    end
    assert_equal :format, assert_raises(Failure) { @hub.call_action(invitation.key, :reject) }.reason
    assert invitation.incoming?
    @hub.call_action(invitation.key, :reject)
    assert_equal "declined", invitation.state
    assert_raises(Failure) { @hub.call_action(invitation.key, :reject) }
    assert_equal 2, @pipe.requests.length
    @pipe.requests.each do |q|
      assert_match(/\A[0-9a-f]{32}\z/, q.fetch("ticket"))
      assert_equal({ "op" => "voice_call", "action" => "decline", "account" => chat.account.id,
        "chat" => chat.id, "id" => id }, q.except("ticket"))
    end
    refute @hub.live_call?
    assert_nil @screen.url
  end

  def with_messenger_group_call(roster)
    with_voice_support do
      previous, $recording = $recording, false
      handoff_chat("messenger", voice_codec: "pcm48")
      id = "b" * 64
      @pipe.events << event("incoming", id).merge("chat" => "251", "voice" => true, "group" => true, "name" => "Klub")
      @hub.tick_calls
      invitation = @hub.calls.list.first
      assert_nil @hub.call_chat(invitation)
      actions = @screen.send(:actions, invitation)
      assert_equal "Dołącz w EGK", actions[:answer]
      assert_empty actions.keys & %i[thread reject redial]
      transport = VoiceStreamTest::Pipe.new
      transport.state = "connected"
      transport.roster = roster
      devices = CallAudioTest::Devices.new
      source = @hub.live_source("messenger")
      source.define_singleton_method(:voice_stream) do |_key|
        VoiceStream.new(transport, account, audio: CallAudio.new(devices: devices), verify: method(:voice_target?))
      end
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true, true]
      Form.steps = [proc do |form|
        yield form, transport, screen
        form.cancel_button.press
      end]
      screen.run(nil, invitation: invitation)
      assert_empty Form.steps
      assert_equal %w[accept end], transport.actions.reject { |a| a == "audio" }
      assert_equal ["251", id], transport.initial.values_at("chat", "id")
      assert_nil @hub.call_chat(invitation)
      refute @hub.live_available?(invitation: invitation)
      assert_empty @pipe.requests
    ensure
      $recording = previous
    end
  end

  def test_messenger_joins_a_verified_group_outside_the_snapshot_without_creating_a_chat
    with_messenger_group_call("participants" => ["Ada", "Ewa", "ADA", "", "42@msgr"], "individual_mute" => true) do |form|
      members, status = form.fields
      assert_equal 1, form.fields.grep(ListBox).size
      assert_empty form.fields.grep(EditBox)
      assert_equal ["Grupa Klub", "Ada, osoba 1", "Ewa", "ADA, osoba 2", "Nieznany uczestnik, osoba 1",
        "Nieznany uczestnik, osoba 2", "Ty"], members.options
      members.index = 3
      members.options_menu.shortcuts.fetch("m").call
      assert_equal "ADA, osoba 2, wyciszono", members.options[3]
      assert_equal "Ada, osoba 1", members.options[1]
      assert_equal 3, members.index
      assert_includes members.options_menu.options.keys, "Wyłącz wyciszenie użytkownika"
      members.options_menu.shortcuts.fetch("m").call
      assert_equal "ADA, osoba 2", members.options[3]
      members.index = 0
      members.options_menu.shortcuts.fetch("m").call
      assert_includes status.label, "Wyciszono odsłuch grupy"
    end
  end

  def test_group_call_keeps_focus_by_slot_and_announces_only_audible_changes
    roster = { "participants" => ["Ada", "Ada"], "participant_slots" => [6, 0], "individual_mute" => true }
    with_messenger_group_call(roster) do |form, transport, screen|
      members = form.fields.first
      session = screen.instance_variable_get(:@session)
      update = proc do |slots, names|
        transport.roster = roster.merge("participants" => names, "participant_slots" => slots)
        Timeout.timeout(3) do
          until session.status["participant_slots"] == slots
            sleep(0.005)
            form.timer.call
          end
        end
      end
      members.index = 1
      members.options_menu.shortcuts.fetch("m").call
      stale = members.options_menu.shortcuts.fetch("m")
      screen.spoken.clear
      update.call([0, 6], ["Ada", "Ada"])
      assert_equal 2, members.index
      assert_equal "Ada, osoba 2, wyciszono", members.options[2]
      assert_includes members.options_menu.options.keys, "Wyłącz wyciszenie użytkownika"
      members.index = 1
      stale.call
      assert_equal [6], session.status["muted_members"]
      assert_empty screen.spoken
      update.call([0, 6, 1], ["Ada", "Ada", "Ewa"])
      form.timer.call
      assert_equal ["Do rozmowy dołącza Ewa."], screen.spoken
      @hub.define_singleton_method(:previews) { [] }
      update.call([0, 6], ["Ada", "Ada"])
      assert_equal "Ktoś opuścił rozmowę.", screen.spoken.last
      screen.spoken.clear
      update.call([0], ["Ada"])
      EltenAPI::UI.calls_muted = true
      update.call([0, 1], ["Ada", "Ewa"])
      EltenAPI::UI.calls_muted = false
      EltenWindow.active = false
      update.call([0, 1, 2], ["Ada", "Ewa", "Maja"])
      EltenWindow.active = true
      form.timer.call
      assert_equal ["Grupa Klub", "Ada", "Ewa", "Maja", "Ty"], members.options
      assert_empty screen.spoken
      members.index = 0
      members.options_menu.shortcuts.fetch("m").call
      screen.spoken.clear
      update.call([0], ["Ada"])
      assert_empty screen.spoken
    ensure
      EltenWindow.active = true
      EltenAPI::UI.calls_muted = false
    end
  end

  def test_messenger_outside_group_invitation_requires_matching_account_and_no_conflicting_row
    with_voice_support do
      handoff_chat("messenger", voice_codec: "pcm48")
      client = @hub.live_source("messenger")
      @pipe.events << event("incoming", "b" * 64).merge("chat" => "251", "voice" => true, "group" => true, "name" => "Klub")
      @hub.tick_calls
      invite = @hub.calls.list.first
      assert client.voice_target?(nil, invite)
      refute @hub.live_available?(invitation: invite.dup)
      { chat_key: ["messenger", "other", "251"], name: "", outgoing: true, rejectable: true, voice: false,
        id: "c" * 32, video: true, state: "ended" }.each do |field, value|
        refute client.voice_target?(nil, invite.dup.tap { |call| call[field] = value }), field.to_s
      end
      token = EltenAPI::Tasks::CancellationToken.new
      original = @pipe.call({ "op" => "snapshot" }, token)
      row = original.fetch("items").first.merge("id" => "251")
      @pipe.define_singleton_method(:call) { |*, **| original }
      [[row], [row.merge("group" => true, "e2ee" => false)], [row, row]].each do |rows|
        original["items"] = rows
        client.snapshot(["messenger"], 40, token)
        refute client.voice_target?(nil, invite)
      end
      assert_empty @pipe.requests
    end
  end

  def test_messenger_voice_accepts_a_verified_incoming_peer_outside_the_snapshot_without_inventing_a_chat
    verify_private_messenger_answer(false)
  end

  def test_messenger_accepts_a_verified_video_invitation_as_audio_only
    verify_private_messenger_answer(true)
  end

  def verify_private_messenger_answer(video)
    with_voice_support do
      handoff_chat("messenger", voice_codec: "pcm48")
      id = "b" * 64
      @pipe.events << event("incoming", id).merge("chat" => "251", "voice" => true, "video" => video)
      @hub.tick_calls
      invitation = @hub.calls.list.first
      assert_nil @hub.call_chat(invitation)
      actions = @screen.send(:actions, invitation)
      assert_equal :answer, actions.keys.first
      assert actions.key?(:reject)
      refute actions.key?(:thread)
      def @pipe.call(q, token, **)
        @requests << q
        { "ticket" => q["ticket"], "state" => q["action"] == "accept" ? "connecting" : "ended" }
      end
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true, true]
      Form.steps = [proc do |form|
        assert_equal 1, form.fields.grep(ListBox).size
        assert_empty form.fields.grep(EditBox)
        assert_equal "Anna", form.fields.first.options.first
        form.cancel_button.press
      end]
      screen.run(nil, invitation: invitation)
      assert_empty Form.steps
      assert_equal %w[accept end], @pipe.requests.map { |r| r["action"] }
      assert_equal video, screen.prompts.first.include?("Odbierzesz tylko dźwięk.")
      refute @pipe.requests.first.key?("video")
      assert_equal ["251", id], @pipe.requests.first.values_at("chat", "id")
      assert_nil @hub.call_chat(invitation)
      refute @hub.live_available?(invitation: invitation)
      refute @screen.send(:actions, invitation).key?(:redial)
    end
  end

  def test_messenger_voice_never_overrides_an_explicit_negative_or_invalid_invitation
    with_voice_support do
      handoff_chat("messenger", voice_codec: "pcm48")
      client = @hub.live_source("messenger")
      original = @pipe.call({ "op" => "snapshot" }, EltenAPI::Tasks::CancellationToken.new)
      row = original.fetch("items").first
      original["items"] = [row.merge("id" => "123"), row.merge("id" => "123")]
      @pipe.define_singleton_method(:call) { |*, **| original }
      client.snapshot(["messenger"], 40, EltenAPI::Tasks::CancellationToken.new)
      ["123", "0", "03", "9223372036854775808", nil, "unverified"].each_with_index do |peer, i|
        @pipe.events << event("incoming", "%064x" % i).merge("chat" => peer, "voice" => true)
      end
      @pipe.events << event("incoming", "c" * 64).merge("chat" => "456", "voice" => false)
      @hub.tick_calls
      assert_equal 7, @hub.calls.list.length
      @hub.calls.list.each do |invitation|
        refute @hub.live_available?(invitation: invitation)
        refute @hub.reject_source(invitation)
      end
    end
  end

  def test_messenger_voice_decline_is_not_available_for_group_or_an_older_helper
    [{ group: true, voice_codec: "pcm48" }, { voice_codec: "unknown" }].each do |kwargs|
      handoff_chat("messenger", **kwargs)
      @pipe.events << event("incoming", "c" * 64).merge("voice" => true)
      @hub.tick_calls
      invitation = @hub.calls.list.first
      refute @screen.send(:actions, invitation).key?(:reject)
      assert_raises(Failure) { @hub.call_action(invitation.key, :reject) }
      assert_empty @pipe.requests
    end
  end

  def test_messenger_voice_dial_never_opens_browser_on_encryption_failure
    with_voice_support do
      chat = handoff_chat("messenger", voice_codec: "pcm48")
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = []
      def @pipe.call(q, token, **)
        @requests << q
        raise Communicator::Failure.new(:encryption)
      end
      reason = assert_raises(Failure) { screen.run(chat) }.reason
      assert_nil screen.prompts
      assert_equal :voice_encryption, reason
      assert_match(/Messenger.*szyfrowania/, @view.error_text(reason))
      assert_equal %w[dial end], @pipe.requests.map { |r| r["action"] }
      assert_equal chat.id, @pipe.requests.first["chat"]
      assert_equal 1, @pipe.requests.map { |r| r["ticket"] }.uniq.size
      assert_nil @screen.url
      refute @hub.live_call?
    end
  end

  def test_messenger_voice_answer_never_hands_off_on_cancel_or_error
    with_voice_support do
      handoff_chat("messenger", voice_codec: "pcm48")
      @pipe.events << event("incoming", "f" * 64).merge("voice" => true, "thread_path" => "/messages/e2ee/t/42/")
      @hub.tick_calls
      invitation = @hub.calls.list.first
      assert @screen.send(:actions, invitation).key?(:handoff)
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [false, true]
      LiveCallView.define_singleton_method(:new) { |*| screen }
      begin
        @screen.send(:execute, invitation.key, :answer)
        assert_empty @pipe.requests
        assert_nil @screen.url
        def @pipe.call(q, token, **)
          @requests << q
          raise Communicator::Failure.new(:encryption)
        end
        @screen.send(:execute, invitation.key, :answer)
        assert_equal %w[accept end], @pipe.requests.map { |r| r["action"] }
        assert @pipe.requests.all? { |r| r["op"] == "voice_call" }
        refute @hub.live_call?
        assert_nil @screen.url
        assert_match(/Messenger.*szyfrowania/, @screen.message)
      ensure
        LiveCallView.singleton_class.remove_method(:new)
      end
    end
  end
end

class MessengerSendWaitTest
  def test_messenger_voice_late_reply_is_drained_before_the_next_request
    @bridge.handler = proc { @bridge.raw('{"ok":true,') }
    data = { "op" => "voice_call", "action" => "audio" }
    assert_equal :timeout, assert_raises(Failure) { @pipe.call(data, nil, timeout: 0.15) }.reason
    assert_equal data, @bridge.requests.pop(timeout: 1)
    @bridge.handler = proc { |q| @bridge.reply("ok" => true, "operation" => q["op"]) }
    @bridge.raw('"audio":"AAAA"}' + "\n")
    assert_equal({ "ok" => true, "operation" => "history" }, @pipe.call({ "op" => "history" }, nil))
    refute @bridge.terminated
  end
end
