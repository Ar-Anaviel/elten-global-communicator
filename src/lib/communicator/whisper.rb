module Communicator
  class Whisper
    ENGINES = %w[auto cpp faster].freeze
    SIZES = %w[base tiny small].freeze
    LANGUAGES = %w[auto pl en de uk es fr it ru cs pt].freeze
    MAX_SECONDS = 900
    RATE = 16_000

    def self.settings(raw)
      raw = {} unless raw.is_a?(Hash)
      result = { "enter" => raw["enter"] == true, "inline" => raw["inline"] != false }
      { "engine" => ENGINES, "size" => SIZES, "language" => LANGUAGES }.each do |name, choices|
        result[name] = choices.find { |value| value == raw[name] } || choices.first
      end
      result.freeze
    end

    def initialize(host, settings)
      @host, @settings = host, settings
      @log = host.hub&.diagnostics if host.respond_to?(:hub)
    end

    def prepare(ui)
      case @settings["engine"]
      when "faster"
        @python = FasterWhisper.authorize(ui, @host)
        return unless @python
      when "auto"
        @python = FasterWhisper.executable(@host)
      end
      @cli = native_cli unless @python
      @log&.detail(:transcript_model, :ready, setting: :engine)
      @models = WhisperModels.new(@host, @settings.fetch("size"), !!@python)
      ready = @models.prepare(ui)
      @log&.detail(:transcript_model, :declined, setting: :model) unless ready
      ready
    rescue SystemCallError, IOError => e
      @log&.detail(:transcript_model, :storage, error: e)
      raise Failure.new(:whisper_model), cause: nil
    end

    def transcribe(bytes)
      context = Diagnostics.current
      DiagnosticTask.run(:transcription, title: Language.text("Transcription on this computer"), timeout: 900,
        cancellation_token: EltenAPI::Tasks::CancellationToken.new) do |_, token|
        next transcribe_local(bytes, token) unless @log
        @log.with_context(context) { transcribe_local(bytes, token) }
      end
    rescue EltenAPI::Tasks::Cancelled
      nil
    rescue EltenAPI::Tasks::TimedOut
      raise Failure.new(:timeout)
    rescue Failure
      raise
    rescue StandardError => e
      @log&.detail(:transcript_run, :whisper_backend, error: e, phase: :execute)
      raise Failure.new(:whisper_backend), cause: nil
    end

    private

    def native_cli
      if Communicator.binary_target == "windows-x64"
        return @host.asset_path("bin/windows-x64/whisper/whisper-cli.exe")
      end
      if Communicator.posix?
        candidates = %w[/opt/homebrew/bin/whisper-cli /usr/local/bin/whisper-cli /usr/bin/whisper-cli]
        cli = candidates.find { |file| File.file?(file) && File.executable?(file) }
        return cli if cli
      end
      raise Failure.new(:whisper_missing)
    end

    def transcribe_local(bytes, token)
      token.raise_if_cancelled!
      @log&.detail(:transcript_model, :start, phase: :check)
      model = @models.verified_path
      @log&.detail(:transcript_model, :ok, phase: :check)
      runtime = BridgeRuntime.new(@host.cache_path(""), @host.asset_path(""))
      # Prepare before writing any audio. The runtime verifies the exact DLL set.
      cli = @cli
      cli = runtime.prepare(cli, WhisperBuild::WINDOWS_X64) if cli && !Communicator.posix?
      wave = runtime.recording_path
      @log&.detail(:transcript_media, :start, storage: :disk, phase: :before)
      write_wave(bytes, wave, token)
      token.raise_if_cancelled!
      raise Failure.new(:storage) unless runtime.owns_directory? && BridgeRuntime.ordinary_file?(wave)
      @log&.detail(:transcript_media, :ok, storage: :disk, phase: :after)
      language = @settings.fetch("language")
      @log&.detail(:transcript_run, :start, phase: :execute)
      if @python
        raise Failure.new(:whisper_backend) unless FasterWhisper.executable(@host) == @python
        command = FasterWhisper.command(@python, model, wave, language)
        output = execute(command, wave, token)
        @log&.detail(:transcript_run, :ok, phase: :response)
        FasterWhisper.result(output)
      else
        base = wave.delete_suffix(".wav")
        output = execute([cli, "-m", model, "-f", wave, "-l", language, "-t", "2", "-ng", "-np", "-nt", "-otxt", "-of", base], wave, token)
        raise Failure.new(:storage) unless runtime.owns_directory?
        @log&.detail(:transcript_run, :ok, phase: :response)
        read_text(base + ".txt")
      end
    ensure
      Secrets.erase(output)
      runtime&.release
    end

    def read_text(file)
      raise Failure.new(:whisper_backend) unless BridgeRuntime.ordinary_file?(file)
      raise Failure.new(:whisper_empty) if File.zero?(file)
      raw = LocalFile.read(file, FasterWhisper::OUTPUT_LIMIT)
      raise Failure.new(:whisper_backend) unless raw && raw.force_encoding(Encoding::UTF_8).valid_encoding? &&
        !raw.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\u009F\u202A-\u202E\u2066-\u2069]/)
      text = raw.lines.map(&:strip).reject(&:empty?).join("\n")
      raise Failure.new(:whisper_empty) if text.empty?
      text
    ensure
      Secrets.erase(raw)
    end

    def write_wave(bytes, wave, token)
      format = ::Audio::Format.new(sample_rate: RATE, channels: 1, sample_type: :s16le)
      source = ::Audio.open_data(bytes)
      encode_wave(source.convert(format: format), wave, token)
    ensure
      source.close if source.respond_to?(:close)
    end

    def encode_wave(pcm, wave, token)
      File.open(wave, BridgeRuntime::CREATE, 0o600) do |io|
        io.seek(44)
        length = 0
        audible = false
        pcm.each_pcm do |part|
          token.raise_if_cancelled!
          length += part.bytesize
          raise Failure.new(:whisper_long) if length > MAX_SECONDS * RATE * 2
          audible ||= part.match?(/[^\x00]/n)
          io.write(part)
        end
        raise Failure.new(:whisper_empty) unless audible && length.even?
        io.rewind
        io.write(["RIFF", length + 36, "WAVEfmt ", 16, 1, 1, RATE, RATE * 2, 2, 16, "data", length].pack("a4Va8VvvVVvva4V"))
      end
    end

    def execute(args, wave, token)
      if Communicator.posix?
        command = args
      else
        # The isolated Python script uses single quotes only. All other
        # arguments are fixed switches or validated, absolute file paths.
        raise Failure.new(:whisper_backend) if args.any? { |arg| arg.include?('"') || arg.end_with?("\\") }
        command = args.map { |arg| %Q{"#{arg}"} }.join(" ")
      end
      child = EltenAPI::ChildProc.new(command, path: File.dirname(wave), show_window: false, cancellation_token: token)
      read_output(child, token)
    ensure
      begin
        child.terminate if child&.running?
      ensure
        child&.close
      end
    end

    def read_output(child, token)
      data = +"".b
      loop do
        token.raise_if_cancelled!
        running = child.running?
        out, err = child.avail, child.avail_err
        break if !running && out.zero? && err.zero?
        if out.positive?
          chunk = child.read([out, 16_384].min)
          data << chunk.force_encoding(Encoding::BINARY)
          Secrets.erase(chunk)
          raise Failure.new(:whisper_backend) if data.bytesize > FasterWhisper::OUTPUT_LIMIT
        end
        Secrets.erase(child.read_err([err, 16_384].min)) if err.positive?
        sleep(0.04) if out.zero? && err.zero?
      end
      token.raise_if_cancelled!
      raise Failure.new(:whisper_backend) if child.respond_to?(:exitstatus) && child.exitstatus != 0
      success = true
      data
    ensure
      Secrets.erase(data) unless success
    end
  end
end
