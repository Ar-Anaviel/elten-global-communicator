require "digest/sha2"
require "json"

module Communicator
  module FasterWhisper
    OUTPUT_LIMIT = 1024 * 1024
    SEGMENT_FRAMES = 300 * 16_000
    PYTHON = <<~'PY'.sub('SEGMENT_FRAMES', SEGMENT_FRAMES.to_s).freeze
      import json, os, sys, wave

      def offline(event, args):
          if event in ('socket.connect', 'socket.sendto', 'socket.sendmsg', 'socket.getaddrinfo',
                       'socket.getnameinfo', 'socket.gethostbyaddr', 'socket.gethostbyname'):
              raise PermissionError('offline')

      sys.addaudithook(offline)
      os.environ.update(HF_HUB_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1',
                        HF_HUB_DISABLE_IMPLICIT_TOKEN='1', DO_NOT_TRACK='1',
                        TOKENIZERS_PARALLELISM='false', OMP_NUM_THREADS='2',
                        OPENBLAS_NUM_THREADS='2', MKL_NUM_THREADS='2',
                        VECLIB_MAXIMUM_THREADS='2', NUMEXPR_NUM_THREADS='2')

      def transcribe(directory, path, language):
          from importlib.metadata import version
          required = ('config.json', 'model.bin', 'tokenizer.json', 'vocabulary.txt')
          if not os.path.isdir(directory) or not all(os.path.isfile(os.path.join(directory, name)) for name in required):
              raise ValueError
          if version('faster-whisper') != '1.2.1':
              raise ValueError
          import numpy as np
          from faster_whisper import WhisperModel

          with wave.open(path, 'rb') as wav:
              if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getcomptype()) != (1, 2, 16000, 'NONE'):
                  raise ValueError
              count = wav.getnframes()
              if not 0 < count <= SEGMENT_FRAMES or count * 2 + 44 != os.path.getsize(path):
                  raise ValueError
              data = wav.readframes(count)
              if len(data) != count * 2:
                  raise ValueError
          samples = np.frombuffer(data, dtype='<i2').astype(np.float32)
          samples /= 32768.0
          if not samples.any():
              return ''
          model = WhisperModel(directory, device='cpu', compute_type='int8',
                               cpu_threads=2, num_workers=1, local_files_only=True)
          language = None if language == 'auto' else language
          if language and language not in model.supported_languages:
              raise ValueError
          segments, _ = model.transcribe(samples, language=language, log_progress=False)
          return ''.join(segment.text for segment in segments).strip()

      try:
          text = transcribe(*sys.argv[1:])
          line = 'EGK-WHISPER-1 ' + json.dumps(text, ensure_ascii=False) + '\n'
          sys.stdout.buffer.write(line.encode('utf-8'))
          sys.stdout.buffer.flush()
      except Exception:
          sys.exit(1)
    PY

    def self.command(python, model_directory, wave_path, language)
      raise Failure.new(:whisper_backend) unless python_path?(python) &&
        language.is_a?(String) && language.match?(/\A(?:auto|[a-z]{2,3})\z/) &&
        absolute_path?(model_directory) && absolute_path?(wave_path)
      [python, "-I", "-B", "-c", PYTHON, model_directory, wave_path, language]
    end

    def self.result(stdout)
      raise Failure.new(:whisper_backend) unless stdout.is_a?(String) && stdout.bytesize <= OUTPUT_LIMIT
      line = stdout.dup.force_encoding(Encoding::UTF_8)
      match = line.valid_encoding? && line.match(/\AEGK-WHISPER-1 ("[^\r\n]*")\r?\n\z/)
      raise Failure.new(:whisper_backend) unless match
      text = JSON.parse(match[1])
      unless text.is_a?(String) && text.valid_encoding? && !text.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\u009F\u202A-\u202E\u2066-\u2069]/)
        raise Failure.new(:whisper_backend)
      end
      raise Failure.new(:whisper_empty) if text.strip.empty?
      text.strip
    rescue JSON::ParserError, EncodingError, ArgumentError
      raise Failure.new(:whisper_backend), cause: nil
    ensure
      Secrets.erase(line)
      Secrets.erase(text)
    end

    class << self
      def select(ui, host)
        log = host.hub&.diagnostics
        log&.detail(:interpreter_select, :start)
        session = identity(host)
        unless session
          log&.detail(:interpreter_select, :not_ready, reason: :no_session)
          return false
        end
        path = ui.method(:input_text).call(Language.text("Full path to the Python interpreter with faster-whisper 1.2.1"),
          text: "", escapable: true, max_length: 4096)
        if path.nil? || session != identity(host)
          log&.detail(:interpreter_select, path.nil? ? :cancelled : :session_changed)
          return false
        end
        unless python_path?(path)
          log&.detail(:interpreter_select, :invalid_name, reason: :invalid_path)
          ui.method(:alert).call(Language.text("Enter the full path to a local python.exe, python or python3 executable."))
          return false
        end
        log&.detail(:interpreter_select, :ok, valid: true)
        !!approve(ui, host, session, path, nil)
      end

      def authorize(ui, host)
        session = identity(host)
        return unless session
        current = executable(host)
        return current if current
        record = saved(host, session)
        return select(ui, host) ? executable(host) : nil unless record
        approve(ui, host, session, record["path"], record["sha256"])
      end

      def revoke(ui, host)
        log = host.hub&.diagnostics
        log&.detail(:interpreter_revoke, :start)
        session = identity(host)
        unless session && saved(host, session)
          log&.detail(:interpreter_revoke, :skipped, reason: session ? :unavailable : :no_session)
          ui.method(:alert).call(Language.text("No Python interpreter has been saved."))
          return
        end
        unless ui.method(:confirm).call(Language.text("Revoke permission to use Python and remove the saved path from this profile? This takes effect immediately, even if you select Cancel."))
          return log&.detail(:interpreter_revoke, :declined)
        end
        return log&.detail(:interpreter_revoke, :session_changed) unless session == identity(host)
        @approval = nil if @approval&.first == session
        raise IOError unless host.write_json(session[1], {}) && saved(host, session).nil?
        log&.detail(:interpreter_revoke, :ok, applied: true)
        ui.method(:alert).call(Language.text("Permission revoked and Python path removed."))
      rescue SystemCallError, IOError => e
        log&.detail(:interpreter_revoke, :storage, error: e)
        ui.method(:alert).call(Language.text("Could not remove the saved Python path."))
      end

      # A path and checksum in an editable JSON file never grant permission
      # to run a process. Bind the approval to this Elten login and host.
      def executable(host)
        session = identity(host)
        return unless session && @approval && @approval.first == session
        record = saved(host, session)
        return unless record && record == @approval.last && fingerprint(record["path"]) == record["sha256"]
        record["path"]
      end

      private

      def identity(host)
        return unless Session.logged? && !Session.name.to_s.empty?
        [host.object_id, "faster-whisper-#{SessionFiles.settings_path}", Session.token.to_s.hash]
      end

      def saved(host, session)
        data = host.read_json(session[1], default: nil)
        return unless data.is_a?(Hash) && python_path?(data["path"]) &&
          data["sha256"].is_a?(String) && data["sha256"].match?(/\A[0-9a-f]{64}\z/)
        { "path" => data["path"].dup.freeze, "sha256" => data["sha256"].dup.freeze }.freeze
      end

      def approve(ui, host, session, path, expected)
        log = host.hub&.diagnostics
        log&.detail(:interpreter_approve, :start, cached: !!expected)
        permission = expected ? Language.text("Allow this environment to be used during this session?") :
          Language.text("Save the path and checksum in this profile and allow Python to be used during this session? Permission takes effect immediately, even if you select Cancel. You can revoke it in the transcription settings.")
        prompt = Language.text("Python and its libraries will receive the recording. Only choose an environment you trust. %{path}. %{permission}") %
          { path: path, permission: permission }
        accepted = ui.method(:confirm).call(prompt)
        unless accepted && session == identity(host)
          log&.detail(:interpreter_approve, accepted ? :session_changed : :declined)
          return
        end
        digest = fingerprint(path)
        if !digest || (expected && expected != digest)
          log&.detail(:interpreter_approve, :unsafe, reason: digest ? :integrity : :unreadable)
          ui.method(:alert).call(Language.text("The interpreter could not be found or its executable has changed. Select the Python executable again in settings."))
          return
        end
        record = { "path" => path.dup.freeze, "sha256" => digest.freeze }.freeze
        host.write_json(session[1], record) unless expected
        current = session == identity(host)
        unless current && saved(host, session) == record
          log&.detail(:interpreter_approve, current ? :storage : :session_changed, phase: :check)
          return
        end
        @approval = [session, record]
        log&.detail(:interpreter_approve, :ok, applied: true)
        record["path"]
      rescue SystemCallError, IOError => e
        log&.detail(:interpreter_approve, :storage, error: e)
        ui.method(:alert).call(Language.text("Could not save the Python setting."))
        nil
      end

      def absolute_path?(path)
        return false unless path.is_a?(String) && path.valid_encoding? && path.length.between?(1, 4096)
        return false if path.match?(/[[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]/) || path.split(/[\\\/]/).intersect?(%w[. ..])
        File::ALT_SEPARATOR ? path.match?(%r{\A[A-Za-z]:[\\/][^:?*|"<>]+\z}) : path.match?(%r{\A/(?!/).+})
      end

      def python_path?(path)
        return false unless absolute_path?(path)
        pattern = File::ALT_SEPARATOR ? /\Apython(?:3(?:\.\d+)?)?\.exe\z/i : /\Apython(?:3(?:\.\d+)?)?\z/
        File.basename(path).match?(pattern)
      end

      def fingerprint(path)
        # A POSIX venv normally symlinks its interpreter. Hash the resolved
        # binary but run the original path to retain the selected venv.
        resolved = File.realpath(path)
        return unless python_path?(resolved) && File.executable?(path)
        bytes = LocalFile.read(resolved, 64 * 1024 * 1024)
        Digest::SHA256.hexdigest(bytes) if bytes
      rescue SystemCallError, IOError, ArgumentError
        nil
      end
    end
  end
end
