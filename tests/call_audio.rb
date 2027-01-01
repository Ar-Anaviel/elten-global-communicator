class CallAudioTest < Minitest::Test
  include Communicator

  class Input
    attr_reader :stops, :discarded
    attr_accessor :short, :ended
    def initialize
      @pending = "".b
      @stops = @discarded = 0
    end

    def push(data) = @pending << data
    def buffered_frames = @pending.bytesize / 2
    def discard_frames(count)
      @discarded += count
      @pending.slice!(0, count * 2).bytesize / 2
    end

    def read_pcm_into(buffer)
      return if ended
      count = short ? 47 : buffer.bytesize
      count -= count % 2
      buffer[0, count] = @pending.slice!(0, count)
      count / 2
    end

    def close
      @stops += 1
      @pending.clear
    end
  end

  class Output
    attr_accessor :buffered_frames, :volume, :partial
    attr_reader :frames, :starts, :closes, :device
    def initialize
      @frames, @starts, @closes, @buffered_frames = [], 0, 0, 0
    end

    def playback(output_device:, low_latency:)
      raise unless low_latency
      @device = output_device
      self
    end
    def play = @starts += 1
    def close = @closes += 1

    def write_frames(pcm)
      @frames << pcm
      count = pcm.bytesize / 2
      @buffered_frames += count
      partial ? count - 1 : count
    end
  end

  class Devices
    attr_accessor :failure
    attr_reader :inputs, :outputs, :keys
    def initialize
      @inputs, @outputs, @keys = [], [], []
    end

    def available? = failure != :unsupported
    def busy? = failure == :busy
    def input
      raise "private hardware name" if failure == :recording
      @inputs << Input.new
      @inputs.last
    end

    def device(key)
      @keys << key
      raise "unavailable headset" if failure == :voice_output
      key
    end

    def output
      @outputs << Output.new
      @outputs.last
    end
  end

  def setup
    @prior, $recording = $recording, false
    @devices = Devices.new
    @audio = CallAudio.new(devices: @devices, output: "headset")
  end

  def teardown
    @audio.close
  ensure
    $recording = @prior
  end

  def mono(sample) = [sample].pack("s<") * 960

  def test_missing_selected_output_never_falls_back_to_default_or_opens_input
    @devices.define_singleton_method(:device) { |_| nil }
    assert_equal :voice_output, assert_raises(Failure) { @audio.start }.reason
    assert_empty @devices.inputs
    assert_empty @devices.outputs
    refute $recording
  end

  def test_default_usb_and_bluetooth_outputs_reopen_only_the_selected_route
    [nil, "usb", "bluetooth"].each do |route|
      audio = CallAudio.new(devices: @devices, output: route)
      audio.start
      first = @devices.inputs.last
      first.push(mono(100))
      audio.mute(true)
      audio.mute_peer(true)
      audio.volume(31)
      audio.mute_peer(false)
      assert_equal [route, 0.31], [@devices.outputs.last.device, @devices.outputs.last.volume]
      assert_equal 1, first.stops
      refute $recording
      audio.mute(false)
      second = @devices.inputs.last
      refute_same first, second
      assert_nil audio.capture
      second.push(mono(22))
      assert_equal mono(22), audio.capture
      audio.close
      assert_equal 1, second.stops
      refute $recording
    ensure
      audio&.close
    end
    assert_equal %w[usb usb bluetooth bluetooth], @devices.keys
  end

  def test_native_stereo_input_uses_eltens_graph_reader_and_keeps_partial_outgoing_packets
    format = Struct.new(:sample_rate, :channels, :sample_type)
    target = format.new(48_000, 1, :s16le)
    native = format.new(44_100, 2, :f32le)
    events = []
    reader = Object.new
    reader.define_singleton_method(:read_pcm_into) do |buffer, frames:|
      events << [:read, frames]
      count = frames == 960 ? 959 : frames
      buffer[0, count * 2] = (frames == 960 ? "a" : "b") * (count * 2)
      count
    end
    reader.define_singleton_method(:close) { events << :reader_closed }
    capture = Object.new
    capture.define_singleton_method(:format) { native }
    capture.define_singleton_method(:open_reader) { |format:| events << [:reader, format]; reader }
    capture.define_singleton_method(:buffered_frames) { 4410 }
    capture.define_singleton_method(:discard_frames) { |n| events << [:discard, n]; n }
    capture.define_singleton_method(:close) { events << :capture_closed }
    input = CallInput.new(capture, target)
    assert_equal 4800, input.buffered_frames
    assert_equal 2880, input.discard_frames(2880)
    buffer = mono(0)
    assert_equal 0, input.read_pcm_into(buffer)
    assert_equal 959, input.pending_samples
    assert_equal 5759, input.buffered_frames
    assert_equal 960, input.read_pcm_into(buffer)
    assert_equal 0, input.pending_samples
    assert_equal "a" * 1918 + "bb", buffer
    assert_equal 4800, input.buffered_frames
    2.times { input.close }
    assert_equal [[:reader, target], [:discard, 2646], [:read, 960], [:read, 1], :reader_closed, :capture_closed], events
  end

  def test_opening_converter_failure_closes_native_capture_and_output
    capture = Input.new
    capture.define_singleton_method(:format) { Struct.new(:sample_rate).new(44_100) }
    capture.define_singleton_method(:open_reader) { |format:| raise "private device" }
    @devices.define_singleton_method(:input) { Communicator::CallInput.new(capture, capture.format) }
    failure = assert_raises(Failure) { @audio.start }
    assert_equal :recording, failure.reason
    assert_nil failure.cause
    assert_equal 1, capture.stops
    assert_equal 1, @devices.outputs.first.closes
    refute $recording
  end

  def test_only_played_audio_reaches_echo_cancellation_before_noise_reduction
    events = []
    echo, noise = Object.new, Object.new
    [echo, noise].each do |filter|
      filter.define_singleton_method(:new) { |*args| events << [:open, args]; self }
      filter.define_singleton_method(:free) { events << :free }
    end
    echo.define_singleton_method(:cancellation) do |pcm, reference|
      events << [:echo, pcm.unpack1("s<"), reference.unpack1("s<")]
      [9].pack("s<") * 960
    end
    noise.define_singleton_method(:noise_reduction=) { |enabled| events << [:denoise, enabled] }
    noise.define_singleton_method(:process) do |pcm|
      events << [:noise, pcm.unpack1("s<")]
      [10].pack("s<") * 960
    end
    @devices.define_singleton_method(:filters) { Communicator::CallFilters.new(echo, noise) }
    @audio.start
    input = @devices.inputs.first
    output = @devices.outputs.first
    peer = mono(5)
    assert @audio.play(peer)
    Secrets.erase(peer)
    input.push(mono(1))
    assert_equal mono(10), @audio.capture
    output.buffered_frames = CallAudio::OUTPUT_CAPACITY
    refute @audio.play(mono(6))
    input.push(mono(2))
    assert_equal mono(10), @audio.capture
    output.buffered_frames = 0
    assert @audio.play(mono(7))
    @audio.volume(0)
    assert @audio.play(mono(8))
    input.push(mono(3))
    assert_equal mono(10), @audio.capture
    @audio.volume(100)
    assert @audio.play(mono(9))
    @audio.mute_peer(true)
    input.push(mono(4))
    assert_equal mono(10), @audio.capture
    @audio.mute(true)
    assert_equal mono(0), @audio.capture
    @audio.close
    assert_equal [[:open, [48_000, 1, 20]], [:open, [48_000, 1, 20]], [:denoise, true],
      [:echo, 1, 5], [:noise, 9], [:noise, 2], [:noise, 3], [:noise, 4], :free, :free], events
  end

  def test_optional_filters_missing_do_not_abort_call_or_leak_details
    log = Diagnostics.new
    @devices.define_singleton_method(:filters) { raise LoadError, "private device" }
    @audio = CallAudio.new(devices: @devices, diagnostics: log).start
    @devices.inputs.first.push(mono(-13))
    assert_equal mono(-13), @audio.capture
    assert_equal [[:calls, :filter_unavailable]], log.entries.map { |entry| [entry.stage, entry.result] }
    assert_includes log.report, "result=filter_unavailable point=call_audio audio_stage=filter"
    refute_includes log.report, "private device"
  end

  def test_filter_retries_on_each_input_open_without_tracing_the_ptt_pattern
    log = Diagnostics.new
    attempts = 0
    @devices.define_singleton_method(:filters) do
      attempts += 1
      raise LoadError, "private filter"
    end
    @audio = CallAudio.new(devices: @devices, diagnostics: log, network: "whatsapp").start(muted: true)
    6.times do
      refute @audio.mute(false)
      assert @audio.mute(true)
    end
    assert_equal 6, attempts
    rows = log.report.lines.grep(/result=filter_unavailable/)
    assert_equal 1, rows.grep(/point=call_audio audio_stage=filter .*exception=LoadError/).size
    assert_equal 1, rows.grep(/stage=calls /).size
    assert rows.all? { |row| row.include?("module=whatsapp ") }
    refute_includes rows.join, "private filter"
  end

  def test_device_open_failures_have_safe_separate_stages
    { voice_output: :open_output, recording: :open_input }.each do |reason, stage|
      log = Diagnostics.new
      @devices.failure = reason
      @audio = CallAudio.new(devices: @devices, output: "private device key", diagnostics: log)
      assert_equal reason, assert_raises(Failure) { @audio.start }.reason
      assert_includes log.report, "result=#{reason} point=call_audio audio_stage=#{stage}"
      refute_match(/private|hardware|headset/, log.report)
    end
  end

  def test_capture_handles_split_frames_without_blocking
    assert_empty @devices.inputs
    assert_empty @devices.outputs
    assert_same @audio, @audio.start
    assert_same @audio, @audio.start
    assert_equal 1, @devices.inputs.size
    assert_equal ["headset"], @devices.keys
    assert_equal "headset", @devices.outputs.first.device
    assert $recording
    input = @devices.inputs.first
    frame = mono(32_767)
    input.push(frame.byteslice(0, 410))
    assert_nil @audio.capture
    input.push(frame.byteslice(410..) + mono(-32_768))
    assert_equal mono(32_767), @audio.capture
    assert_equal mono(-32_768), @audio.capture
    assert_nil @audio.capture
  end

  def test_buffer_reports_aggregate_shortages_backlog_and_overflow_but_not_deliberate_mute
    log = Diagnostics.new
    clock = 0.0
    @audio = CallAudio.new(devices: @devices, diagnostics: log, network: "messenger")
    @audio.define_singleton_method(:now) { clock }
    @audio.start
    input, output = @devices.inputs.first, @devices.outputs.first
    input.push(mono(17).byteslice(0, 1800))
    clock = 0.020
    assert_nil @audio.capture
    input.push(mono(17).byteslice(1800..))
    input.short = true
    clock = 0.040
    assert_nil @audio.capture
    input.short = false
    input.push(mono(17).byteslice(0, 46) + mono(31) * 2)
    clock = 0.060
    assert_equal mono(31), @audio.capture
    output.buffered_frames = CallAudio::OUTPUT_CAPACITY
    refute @audio.play(mono(41))
    clock = 0.100
    refute @audio.play(mono(41))
    output.buffered_frames = 0
    clock = 0.120
    assert @audio.play(mono(41))
    @audio.mute(true)
    @audio.mute_peer(true)
    100.times { @audio.capture; @audio.play(mono(3)) }
    refute_includes log.report, "point=audio_buffer"
    clock = 30.1
    @audio.mute(false)
    @devices.inputs.last.push(mono(51))
    assert_equal mono(51), @audio.capture
    rows = log.report.lines.grep(/point=audio_buffer /)
    assert_equal 1, rows.size
    %w[module=messenger phase=check elapsed_ms=30100 input_waits=1 short_reads=1 missing_samples=997
      discarded_samples=960 max_input_gap_ms=60 output_full=2 max_output_block_ms=60].each do |field|
      assert_includes rows.first, field
    end
    @audio.mute_peer(false)
    @devices.outputs.last.partial = true
    assert_equal :voice_output, assert_raises(Failure) { @audio.play(mono(2)) }.reason
    2.times { @audio.close }
    final = log.report.lines.grep(/point=audio_buffer .*phase=finish/)
    assert_equal 1, final.size
    assert_includes final.first, "short_writes=1"
    refute_match(/output_full|short_reads|input_waits/, final.first)
  end

  def test_volume_failure_keeps_original_exception_in_safe_trace_only
    log = Diagnostics.new
    @audio = CallAudio.new(devices: @devices, diagnostics: log).start
    @devices.outputs.first.define_singleton_method(:volume=) { |_| raise IOError, "private output label" }
    error = assert_raises(Failure) { @audio.volume(26) }
    assert_equal :voice_output, error.reason
    assert_nil error.cause
    assert_equal 100, @audio.volume
    assert_match(/point=call_audio audio_stage=volume .*volume=26 .*exception=IOError/, log.report)
    refute_includes log.report, "private output label"
  end

  def test_backlog_keeps_only_recent_complete_samples_and_partial_tail
    @audio.start
    input = @devices.inputs.first
    input.push(mono(12) * 8 + mono(21) + mono(22))
    assert_equal mono(21), @audio.capture
    assert_equal 8 * 960, input.discarded
    input.push(mono(24).byteslice(0, 8))
    assert_equal mono(22), @audio.capture
    assert_nil @audio.capture
    input.push(mono(24).byteslice(8..))
    assert_equal mono(24), @audio.capture
    assert_nil @audio.capture
  end

  def test_capture_drops_short_reads_and_detects_a_dead_recorder
    clock = 0.0
    @audio.define_singleton_method(:now) { clock }
    @audio.start
    input = @devices.inputs.first
    input.push(mono(13))
    input.short = true
    assert_nil @audio.capture
    clock += 3
    assert_equal :recording, assert_raises(Failure) { @audio.capture }.reason
    input.ended = true
    input.push(mono(14))
    assert_equal :recording, assert_raises(Failure) { @audio.capture }.reason
  end

  def test_mute_drops_old_and_late_pcm_and_requires_explicit_unmute
    @audio.start
    first = @devices.inputs.first
    first.push(mono(9))
    assert @audio.mute(true)
    assert @audio.mute(true)
    assert_equal 1, first.stops
    refute $recording
    assert_equal :format, assert_raises(Failure) { @audio.mute(nil) }.reason
    assert_equal 1, @devices.inputs.size
    assert_equal mono(0), @audio.capture
    assert @audio.play(mono(81))
    refute @audio.mute(false)
    first.push(mono(10))
    assert_nil @audio.capture
    @devices.inputs.last.push(mono(11))
    assert_equal mono(11), @audio.capture
    2.times { @audio.close }
    refute $recording
    assert_equal [1, 1], @devices.inputs.map(&:stops)
    assert_equal [1], @devices.outputs.map(&:closes)
    assert_raises(Failure) { @audio.start }
    assert_raises(Failure) { @audio.mute(false) }
    assert_raises(Failure) { @audio.capture }
    assert_equal 2, @devices.inputs.size
  end

  def test_peer_mute_discards_playback_without_affecting_the_microphone
    @audio.start
    output = @devices.outputs.first
    assert_equal 100, @audio.volume
    assert_equal 65, @audio.volume(65)
    assert_in_delta 0.65, output.volume
    assert @audio.play(mono(-3))
    assert @audio.mute_peer(true)
    assert_equal 1, output.closes
    refute @audio.play(mono(-4))
    @devices.inputs.first.push(mono(123))
    assert_equal mono(123), @audio.capture
    @audio.volume(35)
    refute @audio.mute_peer(false)
    assert @audio.play(mono(5))
    assert_equal ["headset", "headset"], @devices.keys
    assert_in_delta 0.35, @devices.outputs.last.volume
    assert_equal [[mono(-3)], [mono(5)]], @devices.outputs.map(&:frames)
    assert_equal [1, 1], @devices.outputs.map(&:starts)
  end

  def test_output_is_bounded_and_rejects_bad_frames_and_partial_writes
    @audio.start
    output = @devices.outputs.first
    [nil, "".b, mono(0) + "x", mono(0).byteslice(0, 1919)].each do |bad|
      assert_equal :format, assert_raises(Failure) { @audio.play(bad) }.reason
    end
    [-1, 101, 28.5].each { |bad| assert_raises(Failure) { @audio.volume(bad) } }
    100.times { @audio.play(mono(4)) }
    assert_equal 6, output.frames.size
    assert_equal 1, output.starts
    output.buffered_frames = 10
    assert @audio.play(mono(5))
    output.partial = true
    assert_equal :voice_output, assert_raises(Failure) { @audio.play(mono(6)) }.reason
  end

  def test_output_stall_expires_without_a_partial_packet_or_unbounded_growth
    clock = 0.0
    @audio.define_singleton_method(:now) { clock }
    @audio.start
    output = @devices.outputs.first
    output.buffered_frames = CallAudio::OUTPUT_CAPACITY - 20
    refute @audio.play(mono(3))
    clock += 1
    refute @audio.play(mono(4))
    clock += 2
    assert_equal :voice_output, assert_raises(Failure) { @audio.play(mono(5)) }.reason
    assert_empty output.frames
    assert_equal 0, output.starts
  end

  def test_failed_unmute_keeps_peer_silent_and_does_not_change_the_microphone
    @audio.start
    assert @audio.mute_peer(true)
    @devices.failure = :voice_output
    assert_equal :voice_output, assert_raises(Failure) { @audio.mute_peer(false) }.reason
    refute @audio.play(mono(6))
    assert_equal ["headset", "headset"], @devices.keys
    assert $recording
    assert_equal 0, @devices.inputs.first.stops
  end

  def test_capture_error_erases_partial_data_and_suppresses_device_details
    @audio.start
    input = @devices.inputs.first
    input.push(mono(5))
    partial = nil
    input.define_singleton_method(:read_pcm_into) do |pcm|
      partial = pcm
      pcm.setbyte(0, 42)
      raise "private hardware name"
    end
    error = assert_raises(Failure) { @audio.capture }
    assert_equal :recording, error.reason
    assert_nil error.cause
    assert_empty partial
  end

  def test_mute_does_not_take_over_or_release_another_recording
    @audio.start
    @audio.mute(true)
    $recording = true
    assert_equal :busy, assert_raises(Failure) { @audio.mute(false) }.reason
    assert_equal mono(0), @audio.capture
    @audio.close
    assert $recording
    assert_equal 1, @devices.inputs.size
  end

  def test_failed_output_does_not_open_microphone_and_failed_capture_releases_output
    [:unsupported, :voice_output, :busy, :recording].each do |reason|
      devices = Devices.new
      devices.failure = reason
      audio = CallAudio.new(devices: devices, output: "private")
      error = assert_raises(Failure) { audio.start }
      assert_equal reason, error.reason
      assert_nil error.cause
      audio.close
      assert_empty devices.inputs
      assert_equal([:recording, :busy].include?(reason) ? [1] : [], devices.outputs.map(&:closes))
      assert_equal(reason == :unsupported ? [] : ["private"], devices.keys)
      refute $recording
    end
  end
end
