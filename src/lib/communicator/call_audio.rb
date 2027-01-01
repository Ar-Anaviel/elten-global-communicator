module Communicator
  # A single pump exchanges 20 ms of signed 16-bit mono PCM in each direction.
  # All device I/O is nonblocking and remains inside Elten's audio graph.
  class CallAudio
    RATE = 48_000
    SAMPLES = RATE / 50
    FRAME_BYTES = SAMPLES * 2
    OUTPUT_CAPACITY = SAMPLES * 6
    DEVICE_FAILURES = %i[recording voice_output].freeze

    # Owned by one pump or protected by the device lock. Never retain a frame,
    # exception or device. A healthy stream only needs its final summary.
    class Counters
      INTERVAL = 30

      def initialize(log, point, network, started)
        @log, @point, @network, @started = log, point, network, started
        @context = Diagnostics.current
        @next_report = started + INTERVAL
        @values = Hash.new(0)
      end

      def count(key, amount = 1)
        @values[key] += amount
      end

      def disruption(key, amount = 1)
        @disrupted = true
        count(key, amount)
      end

      def peak(key, seconds)
        ms = (seconds * 1000).round
        @values[key] = ms if ms > @values[key]
      end

      def report(time, finish: false)
        return unless finish || time >= @next_report
        @next_report = time + INTERVAL
        return if @values.empty? || (!finish && !@disrupted)
        @log.defer_writes do
          @log.detail(@point, :ok, network: @network, context: @context, surface: :call,
            phase: finish ? :finish : :check, elapsed_ms: ((time - @started) * 1000).round, **@values)
        end
        @started = time
        @values.clear
        @disrupted = false
      end
    end

    module Devices
      def self.available?
        !!(defined?(::Audio::Format) && defined?(::Audio::Capture) && defined?(::Audio::PushStream) &&
          defined?(::Audio::Playback) && ::Audio::Capture.respond_to?(:open) &&
          %i[buffered_frames discard_frames open_reader close].all? { |m| ::Audio::Capture.method_defined?(m) } &&
          %i[buffered_frames write_frames playback close].all? { |m| ::Audio::PushStream.method_defined?(m) } &&
          %i[play volume volume=].all? { |m| ::Audio::Playback.method_defined?(m) })
      end

      def self.format
        ::Audio::Format.new(sample_rate: RATE, channels: 1, sample_type: :s16le)
      end

      def self.input
        target = format
        CallInput.new(::Audio::Capture.open(nonblocking: true), target)
      end

      def self.filters = CallFilters.open

      def self.output
        ::Audio::PushStream.new(format: format, capacity_frames: OUTPUT_CAPACITY)
      end

      def self.device(key) = AudioDevices.outputs.fetch(key)
      def self.busy? = Conference.opened?
    end

    def self.available? = Devices.available?

    def initialize(output: nil, devices: Devices, diagnostics: nil, network: nil)
      @devices, @output_key = devices, output
      @log, @network = diagnostics, network
      @level = 100
      @lock = Mutex.new
    end

    def inspect = "#<CallAudio>"

    def start(muted: false, level: 100)
      @lock.synchronize do
        raise Failure.new(:unavailable) if @closed
        return self if @started
        raise Failure.new(:unsupported) unless @devices.available?
        raise Failure.new(:format) unless [true, false].include?(muted) && level.is_a?(Integer) && level.between?(0, 100)
        begin
          @level = level
          open_output
          open_input unless muted
          @buffers = Counters.new(@log, :audio_buffer, @network, now) if @log
          @started = true
        ensure
          release unless @started
        end
        self
      end
    end

    def close
      @lock.synchronize { release unless @closed }
    end

    def capture
      active do
        next "\0".b * FRAME_BYTES unless @input
        buffered = @input.buffered_frames
        raise Failure.new(:recording) unless buffered
        if buffered < SAMPLES
          gap = input_gap(:input_waits, buffered)
          raise Failure.new(:recording) if gap > 2
          next
        end
        # Skip stale audio after a stall. Only send complete, fresh packets.
        excess = buffered - 2 * SAMPLES
        if excess.positive?
          raise Failure.new(:recording) unless @input.discard_frames(excess) == excess
          @buffers&.disruption(:discarded_samples, excess)
        end
        pcm = "\0".b * FRAME_BYTES
        begin
          count = @input.read_pcm_into(pcm)
          if count != SAMPLES
            gap = input_gap(:short_reads, @input.respond_to?(:pending_samples) ? @input.pending_samples : count)
            raise Failure.new(:recording) unless count && gap <= 2
            next
          end
          time = now
          if @waiting_input
            @buffers.peak(:max_input_gap_ms, time - @last_input)
            @waiting_input = false
          end
          @last_input = time
          @buffers&.report(@last_input)
          result = @filters ? @filters.process(pcm) : pcm
        ensure
          Secrets.erase(pcm) unless result.equal?(pcm)
        end
      end
    rescue Failure => e
      audio_fault(:capture, e.reason, e)
      raise
    rescue StandardError => e
      audio_fault(:capture, :recording, e)
      raise Failure.new(:recording), cause: nil
    end

    def play(pcm)
      raise Failure.new(:format) unless pcm.is_a?(String) && pcm.bytesize == FRAME_BYTES
      active do
        next false unless @stream
        # PushStream can partially accept a write at its capacity limit.
        if @stream.buffered_frames > OUTPUT_CAPACITY - SAMPLES
          @blocked_since ||= now
          time = now
          @buffers&.disruption(:output_full)
          @buffers&.peak(:max_output_block_ms, time - @blocked_since)
          @buffers&.report(time)
          raise Failure.new(:voice_output) if time - @blocked_since > 2
          next false
        end
        @buffers&.peak(:max_output_block_ms, now - @blocked_since) if @blocked_since
        @blocked_since = nil
        unless @stream.write_frames(pcm) == SAMPLES
          @buffers&.disruption(:short_writes)
          raise Failure.new(:voice_output)
        end
        @playback.play unless @playing
        @playing = true
        @filters&.reference(pcm) if @level.positive?
        true
      end
    rescue Failure => e
      audio_fault(:playback, e.reason, e)
      raise
    rescue StandardError => e
      audio_fault(:playback, :voice_output, e)
      raise Failure.new(:voice_output), cause: nil
    end

    def mute(enabled)
      raise Failure.new(:format) unless [true, false].include?(enabled)
      active do
        # Release the microphone and discard its buffered samples on mute.
        if enabled
          stop_input
        elsif !@input
          open_input
        end
        !@input
      end
    end

    def mute_peer(enabled)
      raise Failure.new(:format) unless [true, false].include?(enabled)
      active do
        if enabled
          stop_output
        elsif !@stream
          open_output
        end
        !@stream
      end
    end

    def volume(level = nil)
      active do
        unless level.nil?
          raise Failure.new(:format) unless level.is_a?(Integer) && level.between?(0, 100)
          set_volume(level) if @playback
          @level = level
          @filters&.reference(nil) if level.zero?
        end
        @level
      end
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def input_gap(reason, available)
      time = now
      gap = time - @last_input
      if @buffers
        @waiting_input = true
        @buffers.disruption(reason)
        # A partial read can be retained by the resampler. Count only the
        # shortfall at this deadline, never a permanent loss of that data.
        @buffers.count(:missing_samples, SAMPLES - available) if available.is_a?(Integer) && available.between?(0, SAMPLES)
        @buffers.peak(:max_input_gap_ms, gap)
        @buffers.report(time)
      end
      gap
    end

    def audio_fault(stage, result, error, **fields)
      location = caller_locations(1, 1).first
      @log&.defer_writes do
        @log.detail(:call_audio, result, audio_stage: stage, network: @network, error: error,
          surface: :call, location: location, **fields)
        @log.record(:calls, :filter_unavailable, network: @network) if result == :filter_unavailable
      end
    end

    def active
      @lock.synchronize do
        raise Failure.new(:unavailable) unless @started && !@closed
        yield
      end
    end

    def open_input
      raise Failure.new(:busy) if $recording || @devices.busy?
      @input = @devices.input
      raise Failure.new(:recording) unless @input
      $recording = true
      @last_input = now
      @waiting_input = false
      begin
        @filters = @devices.filters if @devices.respond_to?(:filters)
      rescue LoadError, StandardError => e
        # A PTT press reopens the input. Retry the filters as usual, but
        # never turn a missing filter into a timeline of those presses.
        unless @filter_reported
          @filter_reported = true
          audio_fault(:filter, :filter_unavailable, e)
        end
      end
    rescue Failure => e
      audio_fault(:open_input, e.reason, e)
      raise
    rescue StandardError => e
      audio_fault(:open_input, :recording, e)
      raise Failure.new(:recording), cause: nil
    end

    def open_output
      if @output_key
        device = @devices.device(@output_key)
        raise Failure.new(:voice_output) unless device
      end
      @stream = @devices.output
      @playback = @stream.playback(output_device: device, low_latency: true)
      @playing = false
      @blocked_since = nil
      set_volume(@level)
    rescue StandardError => e
      stop_output
      audio_fault(:open_output, :voice_output, e)
      raise Failure.new(:voice_output), cause: nil
    end

    def set_volume(level)
      @playback.volume = level / 100.0
      raise Failure.new(:voice_output) unless (@playback.volume * 100).round == level
    rescue StandardError => e
      audio_fault(:volume, :voice_output, e, volume: level)
      raise Failure.new(:voice_output), cause: nil
    end

    def stop_output
      stream, @stream = @stream, nil
      @playback = nil
      @filters&.reference(nil)
    ensure
      # Closing the root closes its Playback branch as well.
      stream&.close
    end

    def stop_input
      input, @input = @input, nil
      filters, @filters = @filters, nil
      input&.close
    ensure
      $recording = false if input
      filters&.close
    end

    def release
      @closed = true
      stop_input
    ensure
      begin
        stop_output
      ensure
        @buffers&.report(now, finish: true)
      end
    end
  end
end
