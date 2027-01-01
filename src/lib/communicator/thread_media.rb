module Communicator
  # Capture the original exception before the player or recorder translates it
  # into a user-facing Failure. A missing trace must never prevent an operation.
  module MediaTrace
    def self.phase(point, context: Diagnostics.current, **fields, &block)
      return yield unless context
      site = caller_locations(1, 1).first
      context.log.with_context(context) { context.log.observe(point, location: site, **fields, &block) }
    end

    def self.cleanup(file, kind, context: Diagnostics.current)
      phase(:media_cleanup, context: context, kind: kind) do |step|
        closed = file.close
        step.result = :cleanup_failed if step && closed == false
      end
    end
  end

  module ThreadMedia
    private

    # Keep file names, identifiers, captions and exact sizes out of the trace.
    def media_action(action, surface:, trigger:, **fields, &block)
      @hub.diagnostics.action(action, network: @chat.account.network, surface: surface, trigger: trigger, **fields, &block)
    end

    def media_detail(point, result = :ok, context: Diagnostics.current, **fields)
      return unless context
      @hub.diagnostics.detail(point, result, context: context, location: caller_locations(1, 1).first, **fields)
    end

    def media_phase(point, **fields, &block)
      @hub.diagnostics.observe(point, location: caller_locations(1, 1).first, **fields, &block)
    end

    def media_stop(step, point, result, **fields)
      step.result = result
      media_detail(point, result, **fields)
      nil
    end

    def media_choice(step, point, declined: :cancelled)
      @hub.diagnostics.observe(point, location: caller_locations(1, 1).first) do |selection|
        choice = yield
        next choice if choice && choice != ""
        selection.result = step.result = declined
        nil
      end
    end

    def media_consent(step, prompt)
      media_choice(step, :media_consent, declined: :declined) { confirm(prompt) }
    end

    def media_download(kind, grouped: false)
      started = now
      media_detail(:media_download, :start, kind: kind, grouped: grouped)
      file = yield
      disk = file.is_a?(DownloadedFile) && file.bytes.is_a?(AttachmentTransfer)
      size = file.size if file.is_a?(DownloadedFile)
      size = file.bytesize if file.is_a?(String)
      media_detail(:media_download, :ok, storage: disk ? :disk : :memory, size_bucket: Diagnostics.size_bucket(size),
        elapsed_ms: ((now - started) * 1000).round)
      file
    rescue StandardError => e
      media_detail(:media_download, @hub.diagnostics.trace_error(e), error: e, elapsed_ms: ((now - started) * 1000).round)
      raise
    end

    def bind_record_shortcut
      if @voice_button
        tip = Language.text("When recording is available, %{modifier}+Shift+R immediately starts recording a voice message.") % Communicator.shortcut_keys
        @list.add_tip(tip)
        @edit.add_tip(tip)
      end
      @form.bind_context do |menu|
        voice_detail_menu(menu) if @voice && @form.fields[@form.index].equal?(@voice)
        next unless recording_available?
        menu.option(Language.text("Record a voice message"), nil, "R") do
          unless Communicator.foreground? && !@closed && valid? && recording_available?
            @hub.diagnostics.detail(:recording_open, :skipped, network: @chat.account.network,
              trigger: :shortcut, reason: :unavailable, has_draft: !!@recording, sending: !!@sending_recording)
            next
          end
          operate { record_voice_action(:shortcut) }
        end
      end
    end

    def recording_available?
      @edit && !@recording && !@opening_recorder && !@sending_recording && @hub.active == @key &&
        @voice_button && @form.fields.include?(@voice_button) && voice_supported? && !voice_device_busy?
    end

    def voice_device_busy?
      !!voice_device_block
    end

    def voice_device_block
      return :recording if $recording
      return :conference if Conference.opened?
      :live_call if @hub.live_call?
    end

    def voice_supported?
      @chat.writable? && @hub.media_upload_supported?(@chat, reply_to: @reply_to)
    end

    def build_voice_button
      button = VoiceRecorder.button(@hub.recording_path, output: @hub.voice_output)
      bind_voice_button(button)
    rescue Failure => e
      @hub.diagnostics.detail(:recording_open, e.reason, error: e, handled: true)
      nil
    end

    def bind_voice_button(button)
      button.open_action = proc do
        next if @closed || @sending_recording || @opening_recorder || !Communicator.foreground?
        next unless @voice_button.equal?(button) && @form.fields.include?(button) && @hub.active == @key
        operate { record_voice_action(:button) if voice_supported? }
      end
      button
    end

    def place_composer_buttons(fields)
      index = fields.index(@edit) || (@voice_button && fields.index(@voice_button)) || fields.index(@submit)
      fields.delete(@edit)
      fields.delete(@voice_button) if @voice_button
      fields.delete(@submit)
      controls = []
      controls << @edit unless @recording
      if @recording || voice_supported?
        @voice_button ||= build_voice_button
        controls << @voice_button if @voice_button
      end
      @submit.label = submit_label
      controls << @submit if @recording || @edit.text_len.positive? || !controls.include?(@voice_button)
      fields.insert(index, *controls)
      place_document_button(fields)
    end

    def refresh_composer
      return unless @form && @edit
      fields = @form.fields.dup
      place_composer_buttons(fields)
      @form.replace_fields(fields) unless fields == @form.fields
    end

    def can_reply_to?(message)
      !message.deleted && @edit && (!@recording || @hub.media_upload_supported?(@chat, reply_to: message.id))
    end

    def submit_label
      return Language.text("Retry sending the recording") if @recording&.unconfirmed
      Language.text("Send")
    end

    def submit_message
      return if @opening_recorder || @sending_recording || @closed || !@form.fields.include?(@submit)
      if @recording
        return media_action(:voice_send, surface: :composer, trigger: :button, retry: !!@recording.unconfirmed, reply_to: !!@reply_to) do |step|
          send_recording(step)
        end
      end
      submit_from_editor(:button)
    end

    def record_voice_action(trigger)
      media_action(:voice_record, surface: :composer, trigger: trigger) do |step|
        review = !!@recording
        media_detail(:recording_review, :start) if review
        value = record_voice(trigger)
        step.result = :cancelled unless @recording
        step.result = :interrupted if @closed
        media_detail(:recording_review, step.result || :ok) if review
        value
      end
    end

    def record_voice(trigger)
      @opening_recorder = true
      if (reason = voice_device_block)
        media_detail(:recording_open, :busy, reason: reason)
        raise Failure.new(:busy)
      end
      destination = @chat
      pause_voice
      recorder = nil
      recorded = @hub.diagnostics.track(:record_voice) do
        unless @recording
          recorder = media_phase(:recording_open) do
            VoiceRecorder.new(@voice_button.draft_path, output: @hub.voice_output, control: @voice_button)
          end
        end
        (@recording || recorder).show(start: trigger == :shortcut, &recording_status(destination))
      end
      unless valid?
        @recording, recorder = recorder, nil if recorded && recorder
        retain_recording
        return leave_thread
      end
      check_document_recipient(destination)
      unless recorded
        @recording ? discard_recording : @form.focus
        return
      end
      @recording ||= recorder
      refresh_composer
      @form.index = @voice_button
      @form.focus
    ensure
      @opening_recorder = false
      recorder&.close unless recorder.equal?(@recording)
    end

    def recording_status(destination)
      return unless @hub.wa_typing && @view.whatsapp?(destination)
      last_sent = nil
      proc do |active|
        next if active ? last_sent && now - last_sent < 4 : !last_sent
        next if @closed || @hub.active != destination.key || !same_session?
        if @hub.typing(destination, recording: true, cancel: !active)
          @last_typing = nil
          last_sent = active ? now : nil
        end
      rescue StandardError => e
        @hub.diagnostics.detail(:typing_state, @hub.diagnostics.trace_error(e), network: :whatsapp, error: e, handled: true)
      end
    end

    def retain_recording
      return unless @recording && @session_revision == @hub.session_revision && Communicator.foreground?
      return if @source.equal?(@hub.thread_source(@key)) || !@hub.voice_draft_target?(@chat, @reply_to)
      media_action(:voice_record, surface: :composer, trigger: :automatic, phase: :finish) do |step|
        next unless media_consent(step, Language.text("Connection lost. Keep the recording for this conversation until the end of the Elten session?"))
        if @hub.retain_voice_draft(@chat, @recording, @reply_to, revision: @draft_revision, session: @session_revision)
          @recording = nil
          media_detail(:recording_draft, :ok, has_draft: true)
        else
          result = @session_revision == @hub.session_revision ? :unavailable : :session_changed
          media_stop(step, :recording_draft, result, has_draft: false)
          alert(Language.text("EGK could not keep the voice message draft. It will be discarded when the conversation closes."))
        end
      end
    end

    def restore_recording
      return unless @edit
      recorder, reply_to = @hub.take_voice_draft(@chat)
      return unless recorder
      @hub.diagnostics.detail(:recording_draft, :ok, network: @chat.account.network, restored: true,
        reply_to: !!reply_to, unconfirmed: !!recorder.unconfirmed)
      @recording = recorder
      fields = @form.fields.dup
      if @voice_button
        @voice_button.open_action = nil
        fields.delete(@voice_button)
      end
      @voice_button = bind_voice_button(recorder.control)
      place_composer_buttons(fields)
      @form.replace_fields(fields)
      set_reply_target(reply_to) if reply_to
      @form.index = @voice_button
    end

    def send_recording(step)
      @sending_recording = true
      destination = @chat
      reply = @reply_to
      recording = @recording
      if recording.unconfirmed
        return unless media_consent(step, Language.text("The recording may already have arrived. Check the conversation before trying again. Send it despite the risk of a duplicate?"))
        check_document_recipient(destination)
      end
      note = @hub.diagnostics.track(:prepare_voice) do
        mono = recording.kind == :voice && @view.telegram?(destination)
        media_phase(:recording_prepare, mono: !!mono, kind: recording.kind) { recording.prepare(mono: mono) }
      end
      check_document_recipient(destination)
      unless @hub.active == @key && @recording.equal?(recording) && @reply_to == reply && voice_supported?
        media_detail(:recording_send, :stale, reason: :target_changed, has_draft: !!@recording)
        raise Failure.new(:unavailable)
      end
      begin
        sent_id = media_phase(:recording_send, size_bucket: Diagnostics.size_bucket(note.bytes.bytesize), kind: note.kind) do
          @hub.send_voice(@chat, note, reply_to: reply)
        end
      rescue Failure => e
        if [:uncertain, :offline, :timeout, :interrupted].include?(e.reason)
          recording.unconfirmed = true
          @submit.label = submit_label
        end
        media_detail(:recording_draft, :pending, has_draft: @recording.equal?(recording), unconfirmed: !!recording.unconfirmed)
        raise
      end
      discard_recording
      set_reply_target(nil) if @reply_to
      show_sent(sent_id)
    ensure
      note&.close
      @sending_recording = false
    end

    def discard_recording
      return unless @recording
      @recording.close
      @voice_button.open_action = nil
      fields = @form.fields - [@voice_button]
      @recording = @voice_button = nil
      place_composer_buttons(fields)
      @form.replace_fields(fields)
      @form.index = @edit
      @form.focus
    end
  end
end
