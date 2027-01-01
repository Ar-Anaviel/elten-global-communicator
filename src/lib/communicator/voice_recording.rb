require "stringio"

module Communicator
  class VoiceNote < Data.define(:bytes, :seconds, :kind)
    RATE = 48_000

    def initialize(bytes:, seconds:, kind: :voice)
      super
    end

    def inspect = "#<VoiceNote>"
    alias to_s inspect

    # WhatsApp requires whole seconds. Use the final Opus sample position
    # and pre-skip at 48 kHz, independently of the preview player's clock.
    def self.from_recording(data, expected: nil, kind: :voice, frame_ms: 60)
      raise Failure.new(:recording_empty) if !data || data.empty?
      raise Failure.new(:recording_format) unless data.is_a?(String)
      seconds = duration(StringIO.new(data), kind, expected: expected, frame_ms: frame_ms)
      return new(data.freeze, seconds, kind) if data.bytesize <= Document::MAX_BYTES
      transfer = AttachmentTransfer.new
      transfer.write { |out| LocalExport.write(out, data) }
      note = new(transfer.finish(data.bytesize), seconds, kind)
    ensure
      transfer&.close unless note
    end

    def self.from_draft(path, kind:)
      transfer = nil
      note = DiagnosticTask.run(:encode_voice, title: Language.text("Preparing the recording. Press Escape to cancel."),
        cancellation_token: EltenAPI::Tasks::CancellationToken.new) do |_, token|
        Thread.handle_interrupt(EltenAPI::Tasks::Cancelled => :never) do
          transfer = SelectedFile.new(path, File.lstat(path)).snapshot(token)
          from_transfer(transfer, kind, token)
        end
      end
    rescue EltenAPI::Tasks::Cancelled
      raise Failure.new(:interrupted)
    ensure
      transfer&.close unless note&.bytes.equal?(transfer)
    end

    def self.from_transfer(transfer, kind, token, **options)
      size = transfer.bytesize
      bytes = transfer
      seconds = transfer.read do |input|
        value = duration(input, kind, token: token, **options)
        if size <= Document::MAX_BYTES
          input.rewind
          bytes = input.read(size + 1)
          raise Failure.new(:recording_read) unless bytes&.bytesize == size
          bytes.freeze
        end
        value
      end
      token.raise_if_cancelled!
      raise Failure.new(:recording_read) unless transfer.valid?
      new(bytes, seconds, kind)
    end
    private_class_method :from_transfer

    def self.duration(input, kind, expected: nil, frame_ms: 60, token: nil)
      first = input.read(283)
      raise Failure.new(:recording_format) unless opus?(first)
      input.rewind
      size = input.size
      serial = first.byteslice(14, 4)
      pages = 0
      while input.pos < size
        token&.raise_if_cancelled!
        header = input.read(27)
        unless header&.bytesize == 27 && header.start_with?("OggS\x00".b) && header.byteslice(14, 4) == serial
          raise Failure.new(:recording_format)
        end
        segments = header.getbyte(26)
        sizes = input.read(segments)
        raise Failure.new(:recording_format) unless sizes&.bytesize == segments
        input.seek(sizes.each_byte.sum, IO::SEEK_CUR)
        pages += 1
      end
      raise Failure.new(:recording_empty) if input.pos == size && pages == 1
      unless input.pos == size && (header.getbyte(5) & 4) != 0
        raise Failure.new(:recording_format)
      end
      samples = header.unpack1("q<", offset: 6) - first.unpack1("v", offset: 38)
      raise Failure.new(:recording_empty) unless samples.positive?
      # Allow one Opus frame and pre-skip, never a partial encode with a valid EOS.
      raise Failure.new(:recording_encode) if expected && (samples - expected * RATE).abs > RATE * [60, frame_ms].max / 1000
      # Use elapsed whole seconds for audio tracks. Keep the existing voice
      # note duration and never truncate the encoded stream to that value.
      seconds = kind == :audio ? [samples / RATE, 1].max : (samples + RATE - 1) / RATE
      raise Failure.new(:recording_format) if seconds > MediaInfo::MAX_SECONDS
      seconds
    end
    private_class_method :duration

    def self.opus?(data)
      data.is_a?(String) && data.bytesize >= 47 && data.start_with?("OggS\x00\x02".b) &&
        data.getbyte(26) == 1 && data.getbyte(27) >= 19 && data.bytesize >= 28 + data.getbyte(27) &&
        data.byteslice(28, 9) == "OpusHead\x01".b && data.getbyte(37).between?(1, 2)
    end

    def valid?
      [:voice, :audio].include?(kind) && seconds.is_a?(Integer) && seconds.between?(1, MediaInfo::MAX_SECONDS) &&
        (bytes.is_a?(AttachmentTransfer) ? bytes.valid? : bytes.is_a?(String) && bytes.bytesize <= Document::MAX_BYTES) &&
        self.class.opus?(header)
    end

    def mono? = header.getbyte(37) == 1

    def header
      bytes.is_a?(AttachmentTransfer) ? bytes.read { |input| input.read(283) } : bytes
    end
    private :header

    def close
      MediaTrace.cleanup(bytes, kind) if bytes.is_a?(AttachmentTransfer)
    end

    # Elten's Opus writer emits one Ogg page at a time. Keep Escape responsive
    # during long renders and never overwrite the selected file or draft.
    OpusOutput = Data.define(:file, :token) do
      def write(chunk)
        token.raise_if_cancelled!
        LocalExport.write(file, chunk)
      end
    end
    private_constant :OpusOutput

    def self.render(source, encoder, metadata, transfer, token)
      transfer.write do |out|
        ::Audio::Renderer.render(source, OpusOutput.new(out, token), encoder, metadata)
        token.raise_if_cancelled!
        out.pos
      rescue ::Audio::EncodingError
        # Renderer wraps errors from its output, including cancellation.
        token.raise_if_cancelled!
        raise
      end
    end
    private_class_method :render

    def self.encode(path, mono:, metadata: {}, volume: nil, kind: :voice, settings: nil)
      context = Diagnostics.current
      started = false
      transfer = nil
      accepted = DiagnosticTask.run(:encode_voice, title: Language.text("Preparing the recording. Press Escape to cancel."),
        cancellation_token: EltenAPI::Tasks::CancellationToken.new) do |_, token|
        started = true
        MediaTrace.phase(:recording_encode, mono: mono, kind: kind, context: context) do |step|
          token.raise_if_cancelled!
          step&.substep = :open_audio
          source = ::Audio.open(path)
          step&.substep = :duration
          duration = source.duration
          raise Failure.new(:recording_empty) unless duration&.finite? && duration.positive?
          raise Failure.new(:recording_format) if duration > MediaInfo::MAX_SECONDS
          if mono
            step&.substep = :downmix
            source = source.downmix(to: :mono)
          end
          if volume
            step&.substep = :volume
            source = source.with_attribute(::VolumeSoundAttribute, volume / 100.0)
          end
          step&.substep = :encoder_init
          application = kind == :audio ? :audio : :voip
          options = settings || { bitrate: mono ? 32 : 48, framesize: 20, application: application, vbr: false }
          encoder = ::OpusEncoder.new(**options)
          step&.substep = :encode
          Thread.handle_interrupt(EltenAPI::Tasks::Cancelled => :never) do
            transfer = AttachmentTransfer.new
            size = render(source, encoder, metadata, transfer, token)
            step&.substep = :validate
            raise Failure.new(:recording_empty) if size.zero?
            transfer.finish(size)
            result = from_transfer(transfer, kind, token, expected: duration, frame_ms: options.fetch(:framesize))
            raise Failure.new(:recording_encode) if mono && !result.mono?
            result
          end
        end
      end
    rescue EltenAPI::Tasks::Cancelled => e
      context&.log&.detail(:task_queue, :interrupted, kind: :voice, error: e) unless started
      raise Failure.new(:interrupted)
    rescue Failure
      raise
    rescue StandardError => e
      context&.log&.detail(:task_queue, context.log.trace_error(e), kind: :voice, error: e) unless started
      raise Failure.new(:recording_encode), cause: nil
    ensure
      transfer&.close unless accepted&.bytes.equal?(transfer)
    end
  end

  # Apply the output only to this recorder's preview. The standard preview
  # helper starts playback immediately, before the device can be selected.
  module RecordingPreview
    attr_writer :preview_output, :draft_encoder
    attr_accessor :open_action, :draft_path
    attr_reader :draft_settings

    def bind_recording_source
      @btn_record&.on(:press) do
        reset_recording_tags if @recorder
        report_capture
      end
      @btn_pause&.on(:press) { report_capture }
      @btn_stop&.on(:press) { report_capture }
    end

    def capture(start:, &status)
      if status
        @capture_status = status
        bindings = EltenAPI::Controls::FormBindings.new
        bindings.timer(@form, 0.5, repeat: true) { report_capture }
      end
      start ? start_recording : show
    ensure
      @capture_status = nil
      bindings&.close
      status&.call(false)
    end

    def set_source(file, **options)
      super.tap { reset_recording_tags unless @adjusting_volume && file == @draft_path }
    end

    def show_encodersettings
      original = [@framesize, @application, @usevbr]
      @framesize, @application, @usevbr = 20, 2049, 0 if !@draft_settings && source && source != @draft_path
      before = encoder_settings
      super
      @draft_settings = encoder_settings if encoder_settings != before
    ensure
      @framesize, @application, @usevbr = original unless @draft_settings
    end

    # Keep the editor and volume adjustment from inheriting hidden comments
    # from an imported file. Only fields explicitly saved here are shared.
    def get_tags(default = true)
      super(false) || (default ? {} : nil)
    end

    # "Encode and play" must not mutate the approved source either.
    def get_recording_file(_force = false)
      release_preview
      @encoded_preview = @draft_encoder.call
      source
    rescue Failure => e
      alert(Language.text("Could not prepare a preview of the recording.")) unless e.reason == :interrupted
      nil
    end

    def release_preview
      @encoded_preview&.close
      @encoded_preview = nil
    end

    private

    def report_capture
      @capture_status&.call(!!@recorder && !@recorder.paused)
    end

    def reset_recording_tags
      @tags = @last_tags = nil
    end

    def encoder_settings
      { bitrate: @bitrate, framesize: @framesize, application: @application == 2048 ? :voip : :audio,
        vbr: @usevbr != 0 }.freeze
    end

    # Keep Elten's volume form, but not its export to the shared temp folder.
    # Only hand it a complete, validated recording for preview or replacement.
    def with_adjusted_recording(volume, &apply)
      MediaTrace.phase(:recording_adjust) do
        @adjusting_volume = true
        @draft_encoder.call(volume, &apply)
      ensure
        @adjusting_volume = false
      end
    rescue Failure => e
      alert(Language.text("The recording could not be adjusted.")) unless e.reason == :interrupted
      nil
    rescue IOError, SystemCallError
      alert(Language.text("The recording could not be adjusted."))
      nil
    end

    def player(file, label: "")
      note, @encoded_preview = @encoded_preview, nil
      preview = nil
      unless note || @preview_output
        return MediaTrace.phase(:recording_preview, reason: :native_preview) { super }
      end
      stream = note&.bytes
      if stream.is_a?(AttachmentTransfer)
        file = stream.playback_path(".opus")
        stream = nil
      end
      MediaTrace.phase(:recording_preview, storage: stream ? :memory : :disk, custom_output: !!@preview_output) do
        preview = Player.new(stream ? nil : file, stream: stream, label: label, autoplay: false, quiet: true)
        raise Failure.new(:audio) unless preview.sound&.opened?
        MediaTrace.phase(:playback_output, custom_output: !!@preview_output) { AudioDevices.route(preview, @preview_output) }
        back = Button.new(Language.text("Back"))
        form = Form.new([preview, back], quiet: true)
        form.cancel_button = form.accept_button = back
        back.on(:press) { form.resume }
        preview.play
        Diagnostics.current&.log&.detail(:playback_request, :pending, preview: true)
        form.wait
      end
    rescue Failure => e
      alert(e.reason == :voice_output ? Language.text("The selected audio output is unavailable.") : Language.text("Could not play the recording."))
    ensure
      begin
        preview&.close
      ensure
        note&.close
      end
    end
  end

  class VoiceRecorder
    FILE_NAME = /\A(voice-[0-9a-f]{32}\.opus)(?:_edtags\.opus|\.lock)?\z/
    DIRECTORY = /\Avoice-[0-9a-f]{32}\z/
    LOCK_MARK = "EGK voice draft 1".freeze
    attr_accessor :unconfirmed
    attr_reader :control

    def self.button(path, output: nil)
      control = EltenAPI::Controls::OpusRecordButton.new(Language.text("Voice message"), path,
        max_bitrate: 48, bitrate: 48, time_limit: 0)
      control.extend(RecordingPreview)
      control.bind_recording_source
      control.draft_path = path
      control.preview_output = output
      control.on(:press) do
        # Consume this press before OpusRecordButton#update opens the dialog
        # a second time. The owner checks the chat and locks the draft first.
        control.pressed?
        control.open_action&.call
      end
      control
    end

    def self.path(host)
      cache = host.cache_path("")
      raise IOError if File.symlink?(cache)
      root = File.realpath(cache)
      File.join(root, "voice-#{SecureRandom.hex(16)}", "voice.opus")
    rescue SystemCallError, IOError => e
      Diagnostics.current&.log&.detail(:recording_open, :storage, error: e)
      raise Failure.new(:storage), cause: nil
    end

    # Each live recorder holds a separate lock across recording, preview and
    # retries. The operating system releases it even after an abrupt exit.
    def self.cleanup(host)
      directory = host.cache_path("")
      return if File.symlink?(directory)
      directory = File.realpath(directory)
      names = Dir.children(directory)
      old = names.filter_map { |name| FILE_NAME.match(name)&.[](1) }.uniq
      paths = old.map { |name| File.join(directory, name) }
      names.grep(DIRECTORY).each do |name|
        folder = File.join(directory, name)
        next unless BridgeRuntime.ordinary?(folder)
        paths << File.join(folder, "voice.opus")
      end
      paths.each do |path|
        private_dir = File.basename(path) == "voice.opus"
        lock = path + ".lock"
        if File.exist?(lock)
          next unless BridgeRuntime.ordinary_file?(lock)
          removable = File.open(lock, BridgeRuntime::LOCK_FLAGS) do |io|
            next false unless io.flock(File::LOCK_EX | File::LOCK_NB) && BridgeRuntime.matching_lock?(io, lock)
            next false unless io.read(LOCK_MARK.bytesize + 1) == LOCK_MARK
            remove_files(path)
          end
          File.delete(lock) if removable
          Dir.rmdir(File.dirname(path)) if removable && private_dir
        elsif private_dir
          folder = File.dirname(path)
          Dir.rmdir(folder) if File.mtime(folder) < Time.now - 60 && Dir.empty?(folder)
        else
          # Older versions left no lock. Only recognise old, complete Opus
          # headers with the exact generated name in this program's cache.
          remove_files(path, legacy: true)
        end
      rescue SystemCallError, IOError
        next
      end
    rescue SystemCallError, IOError
      nil
    end

    def self.remove_files(path, legacy: false)
      complete = true
      [path, path + "_edtags.opus"].each do |temporary|
        next unless File.exist?(temporary)
        unless BridgeRuntime.ordinary_file?(temporary)
          complete = false
          next
        end
        if legacy
          next unless File.mtime(temporary) < Time.now - 86_400
          next unless VoiceNote.opus?(File.binread(temporary, 283))
        end
        File.delete(temporary)
      rescue SystemCallError, IOError
        complete = false
      end
      complete
    end

    def initialize(path, output: nil, control: nil)
      raise Failure.new(:recording) if control && control.draft_path != path
      @control = control
      @recording_context = Diagnostics.current
      @path, @output = path, output
      @directory = File.dirname(path)
      raise IOError unless DIRECTORY.match?(File.basename(@directory)) && File.basename(path) == "voice.opus"
      Dir.mkdir(@directory, 0o700)
      created = true
      raise IOError unless BridgeRuntime.ordinary?(@directory)
      @lock = File.open(path + ".lock", File::CREAT | File::EXCL | BridgeRuntime::LOCK_FLAGS, 0o600)
      raise IOError unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
      @lock.write(LOCK_MARK)
      @lock.flush
    rescue SystemCallError, IOError => e
      Diagnostics.current&.log&.detail(:recording_open, :recording, error: e)
      @lock&.close
      if created
        File.delete(path + ".lock") if @lock
        Dir.rmdir(@directory) if Dir.empty?(@directory)
      end
      raise Failure.new(:recording), cause: nil
    end

    def show(start: false, &status)
      @control ||= self.class.button(@path, output: @output)
      @control.draft_encoder = method(:encode_draft)
      raise Failure.new(:recording) unless owns_directory?
      if File.exist?(@path)
        raise Failure.new(:recording) unless BridgeRuntime.ordinary_file?(@path)
      else
        File.open(@path, File::CREAT | File::EXCL | File::WRONLY, 0o600).close
      end
      capturing = true
      MediaTrace.phase(:recording_capture) { @control.capture(start: start, &status) }
      capturing = false
      if @control.empty?
        Diagnostics.current&.log&.detail(:recording_draft, :cancelled, has_draft: false)
        return false
      end
      raise Failure.new(:recording) unless owns_directory?
      File.chmod(0o600, @path) if !File::ALT_SEPARATOR && BridgeRuntime.ordinary_file?(@path)
      @approved = snapshot
      Diagnostics.current&.log&.detail(:recording_draft, :ready, has_draft: true,
        kind: imported? ? :file : :voice)
      true
    rescue Failure
      raise
    rescue StandardError => e
      Diagnostics.current&.log&.detail(:recording_capture, :recording, error: e) unless capturing
      raise Failure.new(:recording), cause: nil
    end

    def snapshot
      file = @control.source
      raise Failure.new(:recording_read) unless file.is_a?(String) && owns_directory?
      stat = File.lstat(file)
      raise Failure.new(:recording_read) unless stat.file? && (file != @path || BridgeRuntime.ordinary_file?(file))
      [file.dup.freeze, stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime]
    rescue SystemCallError, IOError => e
      Diagnostics.current&.log&.detail(:recording_draft, :recording_read, error: e)
      raise Failure.new(:recording_read), cause: nil
    end

    def kind(stamp = @approved)
      imported?(stamp) ? :audio : :voice
    end

    private def imported?(stamp = @approved)
      stamp.first != @path || stamp[0...-1] == @adjusted_import
    end

    def prepare(mono: false)
      substep = :before_check
      check_approved(:before)
      file = @approved.first
      # Only explicitly edited tags can be included. Decoding an imported
      # file must not carry the original title, artist or comments into a chat.
      substep = :metadata
      tags = @control.get_tags(false)
      substep = :source_size
      if file == @path && !tags
        substep = :file_read
        if File.size(file) > Document::MAX_BYTES
          note = VoiceNote.from_draft(file, kind: kind)
        else
          data = LocalFile.read(file, Document::MAX_BYTES)
          substep = :validate
          note = VoiceNote.from_recording(data, kind: kind)
        end
        if mono && !note.mono?
          note.close
          note = nil
        end
      end
      substep = :encode
      note ||= VoiceNote.encode(file, mono: mono, metadata: tags || {}, kind: kind, settings: @control.draft_settings)
      substep = :after_check
      check_approved(:after)
      accepted = note
    rescue Failure => e
      Diagnostics.current&.log&.detail(:recording_prepare, e.reason, substep: substep, error: e)
      raise
    rescue SystemCallError, IOError => e
      Diagnostics.current&.log&.detail(:recording_prepare, :recording_read, substep: substep, error: e)
      raise Failure.new(:recording_read), cause: nil
    rescue StandardError => e
      Diagnostics.current&.log&.detail(:recording_prepare, :recording_encode, substep: substep, error: e)
      raise Failure.new(:recording_encode), cause: nil
    ensure
      note&.close unless accepted
    end

    def close
      return if @lock.closed?
      @control&.release_preview
      raise IOError unless owns_directory? && self.class.remove_files(@path)
      @lock.close
      File.delete(@path + ".lock")
      Dir.rmdir(@directory)
      recording_cleanup(:ok)
    rescue SystemCallError, IOError => e
      recording_cleanup(:cleanup_failed, error: e)
      alert(Language.text("Could not delete the temporary recording."))
    ensure
      @lock.close unless @lock.closed?
      @control = @approved = @recording_context = nil
    end

    private

    def recording_cleanup(result, error: nil)
      context = Diagnostics.current
      context = @recording_context if @recording_context && !context&.log.equal?(@recording_context.log)
      context&.log&.detail(:recording_cleanup, result, context: context, error: error)
    end

    def check_approved(phase)
      return if @approved && snapshot == @approved
      Diagnostics.current&.log&.detail(:recording_draft, :stale, phase: phase, reason: :source_changed)
      raise Failure.new(:recording_read)
    end

    # Preview and volume edits use the same encoder mode as the outgoing file.
    def encode_draft(volume = nil, &apply)
      stamp = snapshot
      tags = @control.get_tags(false) if volume
      note = VoiceNote.encode(stamp.first, mono: false, metadata: tags || {},
        volume: volume, kind: kind(stamp), settings: @control.draft_settings)
      raise Failure.new(:recording_read) unless stamp == snapshot
      unless apply
        accepted = true
        return note
      end
      with_adjustment(note, stamp, &apply)
    ensure
      note&.close unless accepted
    end

    def with_adjustment(note, stamp)
      created = false
      file = @path + "_edtags.opus"
      File.open(file, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |io|
        created = true
        io.binmode
        if note.bytes.is_a?(AttachmentTransfer)
          copied = note.bytes.read { |input| IO.copy_stream(input, io, note.bytes.bytesize) }
          raise IOError unless copied == note.bytes.bytesize && note.bytes.valid?
        else
          LocalExport.write(io, note.bytes)
        end
      end
      # On Apply, Elten moves the adjusted copy over the microphone draft.
      # Remember that exact copy, not the path a later recording can reuse.
      # Omit ctime here because chmod in show can change it on Unix.
      result = yield file
      unless File.exist?(file)
        @adjusted_import = imported?(stamp) ? snapshot[0...-1] : nil
      end
      result
    ensure
      File.delete(file) if created && owns_directory? && BridgeRuntime.ordinary_file?(file)
    end

    def owns_directory?
      BridgeRuntime.ordinary?(@directory) && BridgeRuntime.matching_lock?(@lock, @path + ".lock")
    end
  end
end
