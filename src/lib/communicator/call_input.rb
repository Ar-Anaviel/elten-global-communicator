module Communicator
  # Capture chooses the native device format. Elten's graph reader owns
  # conversion to mono 48 kHz regardless of the native rate and sample type.
  class CallInput
    def inspect = "#<CallInput>"

    def initialize(capture, format)
      @capture = capture
      @rate = capture.format.sample_rate
      @target = format.sample_rate
      @pending = +"".b
      @reader = capture.open_reader(format: format)
    rescue StandardError
      close
      raise
    end

    def pending_samples = @pending.bytesize / 2

    def buffered_frames
      count = @capture.buffered_frames
      pending_samples + count * @target / @rate if count
    end

    def discard_frames(count)
      pending = [pending_samples, count].min
      Secrets.erase(@pending.slice!(0, 2 * pending)) if pending.positive?
      native = ((count - pending) * @rate + @target - 1) / @target
      return count if native.zero?
      count if @capture.discard_frames(native) == native
    end

    def read_pcm_into(buffer)
      # Resampling can return less than one packet during priming. Carry at
      # most one partial output frame forward rather than dropping samples.
      count = @reader.read_pcm_into(buffer, frames: (buffer.bytesize - @pending.bytesize) / 2)
      return nil unless count
      return count if @pending.empty? && count * 2 == buffer.bytesize
      @pending << buffer.byteslice(0, count * 2)
      return 0 if @pending.bytesize < buffer.bytesize
      buffer[0, buffer.bytesize] = @pending
      Secrets.erase(@pending)
      buffer.bytesize / 2
    end

    def close
      capture, @capture = @capture, nil
      reader, @reader = @reader, nil
      Secrets.erase(@pending)
      reader&.close
    ensure
      capture&.close
    end
  end

  # All Elten PCM inputs, including Telegram PCM, read these settings on open.
  class CallFilters
    def inspect = "#<CallFilters>"

    def self.open
      echo = Configuration.useechocancellation == true
      noise = %i[conferences conferences_and_recording].include?(Configuration.usedenoising)
      return unless echo || noise
      Conference.setup_core_runtime(false) unless defined?(::SpeexDSP)
      raise Failure.new(:unsupported) unless defined?(::SpeexDSP::SpeexDSP) && ::SpeexDSP::SpeexDSP
      new(echo ? ::SpeexDSP::Echo : nil, noise ? ::SpeexDSP::Processor : nil)
    end

    def initialize(echo, noise)
      @echo = echo&.new(CallAudio::RATE, 1, 20)
      @noise = noise&.new(CallAudio::RATE, 1, 20)
      @noise.noise_reduction = true if @noise
    rescue StandardError
      close
      raise
    end

    def reference(pcm)
      return unless @echo
      Secrets.erase(@reference)
      @reference = pcm&.dup
    end

    def process(pcm)
      clean = @echo.cancellation(pcm, @reference) if @echo && @reference
      result = @noise ? @noise.process(clean || pcm) : clean || pcm
      raise Failure.new(:recording) unless result.is_a?(String) && result.bytesize == CallAudio::FRAME_BYTES
      result.force_encoding(Encoding::BINARY)
    ensure
      Secrets.erase(clean) unless clean.equal?(result) || clean.equal?(pcm)
      reference(nil)
    end

    def close
      reference(nil)
      noise, @noise = @noise, nil
      echo, @echo = @echo, nil
      noise&.free
    ensure
      echo&.free
    end
  end
end
