class TelegramPCMTest < Minitest::Test
  include Communicator

  class Pipe
    attr_accessor :state
    attr_reader :samples, :hangups

    def initialize
      @samples, @hangups = Queue.new, 0
    end

    def start_live(ticket, chat, invitation, token)
      @ticket = ticket
      @state = "connecting"
      control_live(ticket, "poll", token, {})
    end

    def end_live(ticket)
      @hangups += 1 if ticket == @ticket
    end

    def control_live(ticket, action, token, fields, timeout = nil)
      token.raise_if_cancelled!
      raise "wrong audio budget" if action == "audio" && timeout != 1
      raise "wrong ticket" unless ticket == @ticket
      @samples << fields["audio"]&.dup if action == "audio"
      { "state" => @state }
    end
  end

  def test_shared_devices_and_reconnect
    prior, $recording = $recording, false
    pipe = Pipe.new
    devices = CallAudioTest::Devices.new
    ticket = "d" * 32
    token = EltenAPI::Tasks::CancellationToken.new
    diagnostics = Diagnostics.new
    tg = TelegramPCM.new(pipe, Account.new("telegram", "test", ""), audio: CallAudio.new(devices: devices),
      diagnostics: diagnostics)
    tg.configure_audio(CallPreferences.new(true, nil, 37))
    poll = -> { tg.control_live(ticket, "poll", token) }
    assert_equal "connecting", tg.start_live(ticket, nil, nil, token)["state"]
    assert_empty devices.inputs
    pipe.state = "connected"
    assert_equal "connected", poll.call["state"]
    assert_equal 0.37, devices.outputs.first.volume
    assert_nil Timeout.timeout(3) { pipe.samples.pop }
    assert_empty devices.inputs
    assert_raises(Failure) { tg.control_live(ticket, "cameras", token) }
    assert_raises(Failure) { tg.control_live(ticket, "camera", token, "index" => 0) }
    pipe.state = "connecting"
    Timeout.timeout(3) { sleep(0.01) until poll.call["state"] == "connecting" }
    pipe.state = "connected"
    Timeout.timeout(3) { sleep(0.01) until poll.call["state"] == "connected" }
    refute tg.control_live(ticket, "mute", token, "enabled" => false)["muted"]
    assert_equal 1, devices.inputs.length
    assert_equal 1, devices.outputs.length
    tg.end_live(ticket)
    tg.end_live(ticket)
    assert_equal 1, pipe.hangups
    rows = diagnostics.report.lines.grep(/point=audio_exchange /)
    assert_equal 1, rows.size
    assert_includes rows.first, "module=telegram"
    assert_match(/reconnecting_frames=[1-9]/, rows.first)
    assert_match(/empty_replies=[1-9]/, rows.first)
    refute_match(/timed_out_frames|busy_frames|d{32}/, rows.first)
    refute $recording
  ensure
    tg&.end_live(ticket)
    $recording = prior
  end
end

class TelegramAPITest
  def test_pcm_deadline_includes_all_preceding_updates_and_discards_late_audio
    live_pipe
    ticket = "b" * 32
    @api.start_live(ticket, 444, nil, @token)
    elapsed = 100.0
    @api.define_singleton_method(:now) { elapsed }
    client = @api.instance_variable_get(:@client)
    calls = []
    receive_delay, live_delay = 0.125, 0.25
    audio = nil
    generation = false
    @pipe.define_singleton_method(:call) do |data, token, timeout: nil|
      case data["op"]
      when "receive"
        calls << [:receive, timeout]
        elapsed += receive_delay
        if generation
          generation = false
          next { "event" => { "@type" => "updateFileGenerationStart", "@client_id" => client,
            "conversion" => "egk-" + "a" * 32, "generation_id" => "42" } }
        end
        { "event" => { "@type" => "updateOption", "@client_id" => client } }
      when "send"
        next super(data, token, timeout: timeout) unless data.dig("query", "@type") == "finishFileGeneration"
        calls << [:cleanup, timeout]
        elapsed += 0.25
        {}
      when "live"
        next super(data, token, timeout: timeout) unless data.dig("query", "action") == "audio"
        calls << [:audio, timeout]
        elapsed += live_delay
        { "ticket" => ticket, "state" => "connected", "muted" => false, "audio" => audio }.compact
      else
        super(data, token, timeout: timeout)
      end
    end
    frame = -> { @api.control_live(ticket, "audio", @token, {}, 1) }
    assert_equal "connected", frame.call["state"]
    assert_equal [[:receive, 1], [:receive, 0.875], [:receive, 0.75], [:receive, 0.625], [:audio, 0.5]], calls
    calls.clear
    receive_delay = 0.5
    assert_equal :timeout, assert_raises(Failure) { frame.call }.reason
    assert_equal [[:receive, 1], [:receive, 0.5]], calls
    calls.clear
    receive_delay, live_delay = 0.125, 0.75
    audio = +"synthetic samples"
    assert_equal :timeout, assert_raises(Failure) { frame.call }.reason
    assert_equal [:audio, 0.5], calls.last
    assert_empty audio
    calls.clear
    generation, live_delay, audio = true, 0.125, nil
    assert_equal "connected", frame.call["state"]
    assert_equal [:cleanup, 0.875], calls[1]
    assert_equal [:audio, 0.25], calls.last
  ensure
    @api.end_live(ticket) if ticket
  end
end
