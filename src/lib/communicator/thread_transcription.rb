module Communicator
  module ThreadTranscription
    def self.supported?(network)
      %w[whatsapp messenger].include?(network)
    end

    private

    def local_transcription?
      ThreadTranscription.supported?(@hub.direct_network(@chat))
    end

    def enter_transcribes?
      @hub.transcription["enter"] && local_transcription?
    end

    def bind_transcription
      if local_transcription?
        @list.on(:key_t) do
          next unless keyboard_binding_pressed?(["T".ord, :option, :shift], first: true)
          item = selected_message
          operate(:transcript, trigger: :shortcut) { |step| request_transcript(item, step: step) } if item
        end
      end
      @list.on(:key_n) do
        next unless keyboard_binding_pressed?(["N".ord, :option, :shift], first: true)
        item = selected_message
        next unless item&.voice_seconds
        operate { show_voice_message(item, message_text(item)) }
      end
    end

    def audio_parts(item)
      return [] unless file_attachment?(item)
      attachment_parts(item).select do |part|
        media = part.media
        media.is_a?(DownloadableMedia) && DownloadedFile.preview_kind(media.name, media.bytes, media.kind) == :audio
      end
    end

    # Scope the cache to this open thread. Receipts and reaction changes
    # should not cause a second recognition of the same recording.
    def transcript_key(item, part)
      [item.id, item.time, item.mine, item.voice_seconds, item.attachment, part]
    end

    def transcript_for(item, part = nil)
      @transcripts.fetch(transcript_key(item, part), nil) if @transcripts && local_transcription?
    end

    def prune_transcripts
      @transcripts&.delete_if do |key, text|
        current = @by_id[key.first] unless @closed
        next false if current && transcript_key(current, key.last) == key
        Secrets.erase(text)
        true
      end
    end

    def forget_transcript(item, part)
      text = @transcripts&.delete(transcript_key(item, part))
      return unless text
      Secrets.erase(text)
      refresh_rows(force: true) if !@closed && @hub.active == @key && valid?
    end

    def transcription_menu(menu, item, part = nil)
      return unless item && local_transcription?
      if !item.voice_seconds
        parts = audio_parts(item)
        return if parts.empty? || (part && !parts.include?(part))
        part ||= parts.first if parts.one?
      end
      known = transcript_for(item, part)
      label = known ? Language.text("Show transcript") : Language.text("Transcribe on this computer")
      menu.option(label, nil, "T") do
        operate(:transcript, trigger: :menu_or_shortcut) { |step| request_transcript(item, part, step: step) }
      end
      return unless known
      menu.option(Language.text("Transcribe again")) do
        operate(:transcript) { |step| request_transcript(item, part, replace: true, step: step) }
      end
      menu.option(Language.text("Delete transcript")) do
        operate(:transcript) do
          check_transcript_item(item, part)
          forget_transcript(item, part)
          @hub.diagnostics.detail(:transcript_display, :ok, reason: :cleared)
        end
      end
    end

    def check_transcript_item(item, part)
      raise Failure.new(:unavailable) unless !@closed && Communicator.foreground? && @hub.active == @key && valid? && local_transcription?
      if part
        ensure_attachment(item)
        raise Failure.new(:unavailable) unless audio_parts(item).include?(part)
      else
        voice_target(item)
      end
    end

    def check_transcript_access(item, part)
      check_transcript_item(item, part)
      return unless @source.respond_to?(:copyable_message)
      begin
        fresh = @hub.copyable_message(@chat, item.id)
        raise Failure.new(:unavailable) unless same_content?(item, fresh) && item.voice_seconds == fresh.voice_seconds
      rescue Failure => e
        @hub.diagnostics.detail(:transcript_access, e.reason, error: e, phase: :check)
        forget_transcript(item, part) if [:unavailable, :denied].include?(e.reason)
        raise
      end
      check_transcript_item(item, part)
    end

    def transcript_bytes(item, part, download)
      if part
        file = fetch_attachment(item, part)
        VoicePlayer.new.validate_attachment(file).dup
      else
        data = @hub.voice(@chat, item, pending: download)
        VoicePlayer.new.validate_voice(data, messenger: @view.messenger?(@chat))
      end
    rescue Failure
      Secrets.erase(data)
      raise
    ensure
      file&.close
    end

    def request_transcript(item, part = nil, replace: false, step: nil)
      log = @hub.diagnostics
      if @transcribing || @recording
        step&.result = :busy
        return log.detail(:transcript_access, :busy, reason: @transcribing ? :transcribing : :recording)
      end
      unless local_transcription?
        step&.result = :unsupported
        return log.detail(:transcript_access, :unsupported)
      end
      if !item.voice_seconds && !part
        parts = audio_parts(item)
        if parts.empty?
          step&.result = :no_media
          return log.detail(:transcript_media, :no_media)
        end
        part = choose_attachment(item, parts)
        unless part
          step&.result = :cancelled
          return log.detail(:transcript_media, :cancelled, count: parts.size)
        end
      end
      with_transcript(item, part, replace, step)
    end

    def with_transcript(item, part, replace, step)
      log = @hub.diagnostics
      stage = :transcript_access
      @transcribing = true
      download = claim_voice_autoplay(item) unless part
      pause_voice
      check_transcript_access(item, part)
      text = transcript_for(item, part) unless replace
      log.detail(:transcript_access, :ok, kind: part ? :audio : :voice, cached: !!text, retry: replace)
      unless text
        stage = :transcript_media
        seconds = part ? part.media.seconds : item.voice_seconds
        raise Failure.new(:whisper_long) if seconds.to_i > Whisper::MAX_SECONDS
        stage = :transcript_consent
        if !@transcript_consent
          log.detail(:transcript_consent, :start)
          unless confirm(Language.text("Transcribe locally? EGK will use temporary files for the recording and the transcript during processing. The transcript may contain errors and will be available until the conversation is closed."))
            step&.result = :declined
            return log.detail(:transcript_consent, :declined)
          end
          check_transcript_item(item, part)
          @transcript_consent = true
          log.detail(:transcript_consent, :confirmed, cached: false)
        else
          log.detail(:transcript_consent, :confirmed, cached: true)
        end
        stage = :transcript_model
        log.detail(:transcript_model, :start)
        engine = @hub.transcriber
        unless engine.prepare(self)
          step&.result = :not_ready
          return log.detail(:transcript_model, :not_ready)
        end
        log.detail(:transcript_model, :ready)
        stage = :transcript_access
        check_transcript_access(item, part)
        stage = :transcript_media
        log.detail(:transcript_media, download ? :takeover : :start, kind: part ? :audio : :voice)
        bytes = transcript_bytes(item, part, download)
        check_transcript_item(item, part)
        log.detail(:transcript_media, :ok, size_bucket: Diagnostics.size_bucket(bytes.bytesize))
        stage = :transcript_run
        log.detail(:transcript_run, :start)
        pending = engine.transcribe(bytes)
        unless pending
          step&.result = :cancelled
          return log.detail(:transcript_run, :cancelled)
        end
        log.detail(:transcript_run, :ok)
        stage = :transcript_access
        check_transcript_access(item, part)
        @transcripts ||= {}
        key = transcript_key(item, part)
        Secrets.erase(@transcripts.delete(key))
        Secrets.erase(@transcripts.shift.last) while @transcripts.length >= 30
        text, pending = pending, nil
        @transcripts[key] = text
        refresh_rows(force: true)
        check_transcript_item(item, part)
      end
      stage = :transcript_display
      show_message_text(item, text, transcript: true)
      log.detail(:transcript_display, :ok)
    rescue Failure => e
      step&.result = e.reason
      log.detail(stage, e.reason, error: e, active: !@closed && Communicator.foreground? && @hub.active == @key)
      return if @closed || !Communicator.foreground? || @hub.active != @key
      message = case e.reason
      when :whisper_download then Language.text("Could not download or verify the model. Try again.")
      when :whisper_model then Language.text("Could not verify the speech model files. Try again.")
      when :whisper_backend then Language.text("Speech recognition failed. Check the engine and model in the transcription settings.")
      when :whisper_missing then Language.text("Could not find whisper-cli. You can specify a Python installation with faster-whisper in the transcription settings.")
      when :whisper_empty then Language.text("No speech detected.")
      when :whisper_long then Language.text("Recordings of up to 15 minutes can be transcribed.")
      else raise
      end
      alert(message)
    ensure
      download&.close
      Secrets.erase(bytes)
      Secrets.erase(pending)
      @transcribing = false
    end
  end
end
