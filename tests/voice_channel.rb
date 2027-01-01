class VoiceChannelTest < Minitest::Test
  include Communicator

  # Simulate both inherited replies and short reads on either channel.
  class ProcessDouble
    attr_reader :pending, :controls
    attr_accessor :defer_one
    attr_accessor :delay_part, :roster
    def initialize
      @pending = Queue.new
      @input, @output, @audio = +"".b, +"".b, +"".b
      @controls = []
    end

    def write(bytes)
      part = bytes.byteslice(0, 153)
      if @delay_part && bytes.start_with?("~")
        sleep(@delay_part)
        @delay_part = nil
      end
      @input << part
      return part.bytesize unless @input.end_with?("\n")
      header = @input.slice!(/\A~\d+:/)
      request = JSON.parse(@input)
      @input.clear
      if header
        @controls << request
        response = JSON.generate("ok" => true, "ticket" => request["ticket"], "state" => "connected",
          "sequence" => header[1..-2].to_i, "audio" => request["audio"], "participants" => @roster) + "\n"
        if @defer_one
          @late, @defer_one = response, false
        else
          @audio << @late if @late
          @late = nil
          @audio << response
        end
      elsif request["action"] == "dial"
        @output << JSON.generate("ok" => true, "ticket" => request["ticket"], "voice_lane" => true) + "\n"
      else
        @pending << request["op"]
      end
      part.bytesize
    end

    def finish = @output << "{\"ok\":true,\"id\":\"receipt\"}\n"
    def running? = true
    def avail = @output.bytesize
    def avail_err = @audio.bytesize
    def read(n) = @output.slice!(0, [n, 11].min)
    def read_err(n) = @audio.slice!(0, [n, 317].min)
    def close = nil
    def terminate = nil
  end

  def with_bridge(klass)
    child = ProcessDouble.new
    pipe = klass.new(nil)
    pipe.define_singleton_method(:launch) { child }
    base = { "op" => "voice_call", "account" => "10", "ticket" => "a" * 32 }
    pipe.open_voice_channel(base["ticket"], nil)
    pipe.call(base.merge("action" => "dial", "chat" => "20"), nil)
    yield pipe, child, base
  ensure
    pipe&.close
    pipe&.instance_variable_get(:@worker)&.join(1)
  end

  def test_inbox_and_call_progress_independently_on_both_bridges
    [WhatsAppPipe, MessengerPipe].each do |klass|
      with_bridge(klass) do |pipe, child, base|
        text = Thread.new { pipe.call({ "op" => "send", "text" => "synthetic" }, nil, timeout: 15) }
        assert_equal "send", child.pending.pop(timeout: 2)
        assert_equal :busy, assert_raises(Failure) { pipe.open_voice_channel("b" * 32, nil) }.reason
        pipe.close_voice_channel("b" * 32)
        assert_equal :unavailable, assert_raises(Failure) { pipe.call(base.merge("action" => "end", "ticket" => "b" * 32), nil) }.reason
        6.times do |i|
          samples = [i.chr * 1920].pack("m0")
          result = pipe.call(base.merge("action" => "audio", "audio" => samples), nil, timeout: 1)
          assert_equal samples, result["audio"]
          assert text.alive?
        end
        assert_equal 6, child.controls.length
        assert_equal "connected", pipe.call(base.merge("action" => "poll"), nil)["state"]
        child.finish
        assert_equal "receipt", text.value["id"]
        pipe.close_voice_channel(base["ticket"])
      end
    end
  end

  def test_deadline_in_a_short_write_preserves_the_next_line
    with_bridge(WhatsAppPipe) do |pipe, child, base|
      child.delay_part = 0.08
      request = base.merge("action" => "audio", "audio" => "x" * 2560)
      assert_equal :timeout, assert_raises(Failure) { pipe.call(request, nil, timeout: 0.04) }.reason
      assert_equal "new", pipe.call(request.merge("audio" => "new"), nil)["audio"]
      assert_equal 2, child.controls.length
    end
  end

  def test_large_group_roster_does_not_block_audio_or_hangup
    with_bridge(WhatsAppPipe) do |pipe, child, base|
      child.roster = Array.new(256) { "A" * 320 }
      result = pipe.call(base.merge("action" => "audio", "audio" => "x" * 2560), nil)
      assert_equal child.roster, result["participants"]
      child.roster = nil
      assert pipe.call(base.merge("action" => "end"), nil)["ok"]
    end
  end

  def test_delayed_audio_does_not_replace_current_frame
    with_bridge(MessengerPipe) do |pipe, child, base|
      child.defer_one = true
      request = base.merge("action" => "audio")
      assert_equal :timeout, assert_raises(Failure) { pipe.call(request.merge("audio" => "old"), nil, timeout: 0.05) }.reason
      assert_equal "new", pipe.call(request.merge("audio" => "new"), nil)["audio"]
    end
  end

  def test_invalid_sequence_is_classified_without_tracing_audio_frames
    [WhatsAppPipe, MessengerPipe].each do |klass|
      with_bridge(klass) do |pipe, child, base|
        log = Diagnostics.new
        log.level = "DEBUG"
        def child.write(bytes) = bytes.bytesize
        def child.read_err(*) = raise("unexpected read")
        log.track(:calls) do
          %w[audio poll].each do |action|
            line = JSON.generate("ok" => true, "sequence" => 98765, "audio" => "private") + "\n"
            pipe.instance_variable_get(:@voice_buffer).replace(line)
            error = assert_raises(Failure) { pipe.call(base.merge("action" => action), nil) }
            assert_equal :format, error.reason
            assert_equal :invalid_sequence, error.ipc_issue
          end
        end
        rows = log.report.lines.grep(/bridge=/)
        assert_equal 1, rows.length
        assert_match(/ipc_stage=voice .*ipc_issue=invalid_sequence /, rows.first)
        refute_match(/private|98765|a{32}/, log.report)
      end
    end
  end
end
