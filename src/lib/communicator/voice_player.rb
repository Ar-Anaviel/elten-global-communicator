module Communicator
  class VoicePlayer
    MAX_BYTES = Document::MAX_BYTES

    def open(bytes, messenger: false, output: nil)
      MediaTrace.phase(:media_probe, kind: :voice) { validate_voice(bytes, messenger: messenger) }
      checked_player(output) { open_player(bytes) }
    end

    def validate_voice(bytes, messenger:)
      if bytes.is_a?(AttachmentTransfer)
        extension = bytes.read { |input| voice_extension(input, messenger) }
        raise Failure.new(:audio) unless extension
        bytes.playback_path(extension)
        return bytes
      end
      raise Failure.new(:audio) unless bytes.is_a?(String) && bytes.bytesize.between?(47, MAX_BYTES)
      raise Failure.new(:audio) unless DownloadedFile.ogg_opus?(bytes) || (messenger && messenger_audio?(bytes.b))
      bytes
    rescue SystemCallError, IOError, ArgumentError
      raise Failure.new(:media_mismatch), cause: nil
    end

    def open_attachment(file, output: nil)
      MediaTrace.phase(:media_probe, kind: :audio) { validate_attachment(file) }
      checked_player(output) { Player.new(nil, stream: file.bytes.b, label: file.name, quiet: true, autoplay: false) }
    end

    def open_track(file, output: nil)
      path = MediaTrace.phase(:media_probe, kind: :audio) { validate_track(file) }
      checked_player(output) { Player.new(path, label: file.name, quiet: true, autoplay: false) }
    end

    # Playback and transcription can probe a track without loading it into RAM.
    def validate_track(file)
      raise Failure.new(:media_mismatch) unless DownloadedFile.audio_name?(file.name)
      local = file.playback_path
      raise Failure.new(:media_mismatch) unless File.lstat(local).file?
      File.open(local, "rb") do |io|
        raise Failure.new(:media_mismatch) unless io.size == file.size
        if File.extname(file.name).casecmp?(".m4a")
          VideoFile.new(io).check_audio_track
        else
          prefix = io.read(512).to_s.b
          raise Failure.new(:media_mismatch) unless audio_header?(file.name, prefix, io: io)
        end
      end
      local
    rescue SystemCallError, IOError, ArgumentError
      raise Failure.new(:media_mismatch), cause: nil
    end

    def open_video(file, output: nil)
      path = VideoFile.checked_path(file, audio: true)
      checked_player(output) { Player.new(path, label: file.name, quiet: true, autoplay: false) }
    end

    def validate_attachment(file)
      raise Failure.new(:audio) unless file.preview_kind == :audio && attachment_audio?(file)
      file.bytes
    end

    private

    def voice_extension(input, messenger)
      prefix = input.read(512).to_s.b
      return if prefix.bytesize < 47
      return ".ogg" if DownloadedFile.ogg_opus?(prefix)
      return unless messenger
      if prefix.byteslice(4, 4) == "ftyp"
        input.rewind
        VideoFile.new(input).check_audio_track
        return ".m4a"
      end
      mpeg_extension(prefix, allow_aac: true, io: input)
    end

    def checked_player(output)
      player = yield
      opened = !!player.sound&.opened?
      duration = player.duration if opened
      unless duration&.positive? && duration <= MediaInfo::MAX_SECONDS
        Diagnostics.current&.log&.detail(:playback_open, :audio, opened: opened,
          reason: opened ? :invalid_duration : :stream_closed)
        raise Failure.new(:audio)
      end
      MediaTrace.phase(:playback_output, opened: true, custom_output: !!output) { AudioDevices.route(player, output) }
      player
    rescue Failure
      player&.close
      raise
    rescue StandardError => e
      Diagnostics.current&.log&.detail(:playback_open, :audio, error: e)
      player&.close
      raise Failure.new(:audio), cause: nil
    end

    def attachment_audio?(file)
      audio_header?(file.name, file.bytes.b)
    end

    def audio_header?(name, data, io: nil)
      return false if data.bytesize < 12
      case File.extname(name).downcase
      when ".mp3" then mpeg_extension(data, allow_aac: false, io: io)
      when ".m4a" then data.byteslice(4, 4) == "ftyp" && mp4_audio?(data)
      when ".wav" then data.start_with?("RIFF") && data.byteslice(8, 8) == "WAVEfmt " && data.bytesize >= 44
      when ".flac" then data.start_with?("fLaC") && data.bytesize >= 42 && (data.unpack1("N", offset: 4) & 0x7fff_ffff) == 34
      when ".opus" then DownloadedFile.ogg_opus?(data)
      when ".ogg"
        DownloadedFile.ogg_opus?(data) || (data.bytesize >= 35 && data.start_with?("OggS\x00".b) &&
          data.getbyte(26).positive? && data.byteslice(27 + data.getbyte(26), 7) == "\x01vorbis".b)
      end
    end

    def messenger_audio?(bytes)
      return mp4_audio?(bytes) if bytes.byteslice(4, 4) == "ftyp"
      mpeg_extension(bytes, allow_aac: true)
    end

    def mpeg_extension(bytes, allow_aac:, io: nil)
      offset = 0
      length = io ? io.size : bytes.bytesize
      if bytes.start_with?("ID3")
        return false unless bytes.getbyte(3).between?(2, 4)
        size = bytes.byteslice(6, 4).bytes
        return false if size.any? { |part| part >= 128 }
        offset = 10 + size.reduce(0) { |total, part| (total << 7) + part }
        if io && offset + 8 > bytes.bytesize
          return false if offset + 8 > io.size
          io.pos = offset
          bytes = io.read(8).to_s.b
          length -= offset
          offset = 0
        end
      end
      return false if offset + 7 >= bytes.bytesize || bytes.getbyte(offset) != 0xff
      header = bytes.getbyte(offset + 1)
      data = bytes.getbyte(offset + 2)
      if (header & 0xf6) == 0xf0
        return false unless allow_aac
        frame_size = (bytes.unpack1("n", offset: offset + 3) & 0x3ff) << 3 | (bytes.getbyte(offset + 5) >> 5)
        ".aac" if ((data >> 2) & 15) <= 12 && frame_size.between?(8, length - offset)
      else
        ".mp3" if (header & 0xe6) == 0xe2 && (header & 0x18) != 8 && (data >> 4).between?(1, 14) && (data & 12) != 12
      end
    end

    def mp4_audio?(bytes)
      offset = bytes.unpack1("N")
      return false unless offset.between?(16, bytes.bytesize - 8) && offset % 4 == 0
      audio = payload = false
      512.times do
        return audio && payload if offset == bytes.bytesize
        return false if offset + 8 > bytes.bytesize
        size = bytes.unpack1("N", offset: offset)
        return false unless size.between?(8, bytes.bytesize - offset)
        case bytes.byteslice(offset + 4, 4)
        when "moov"
          metadata = bytes.byteslice(offset + 8, size - 8)
          return false if metadata.include?("vide")
          audio = metadata.include?("soun") && metadata.include?("mp4a")
        when "mdat" then payload = size > 8
        end
        offset += size
      end
      false
    end

    def open_player(bytes)
      if bytes.is_a?(AttachmentTransfer)
        return Player.new(bytes.playback_path, label: Language.text("Voice message"), quiet: true, autoplay: false)
      end
      Player.new(nil, stream: bytes.b, label: Language.text("Voice message"), quiet: true, autoplay: false)
    end
  end

  module ThreadVoice
    include SpokenDuration

    Playback = Struct.new(:context, :started, :state, :checked, :gap_started, :sample_error,
      :sample_at, :last_position, :last_move, :frozen, :position_error)
    PLAYBACK_GRACE = 1.0
    PROGRESS_SAMPLE = 1.0
    PROGRESS_WARNING = 2.0

    # ListBox asks for position/count after dispatching the same modified
    # arrows to Player. Only suppress the second action in that update.
    module PlaybackKeys
      def handle_tempo_key
        @tempo_key_used = true
      end

      def keyboard_action_pressed?(*actions)
        action = super
        return if @tempo_key_used && (action == :list_position || action == :list_count)
        action
      end

      def update(...)
        super
      ensure
        @tempo_key_used = false
      end
    end

    private

    def bind_voice
      network = @hub.direct_network(@chat)
      return unless network
      @list.add_tip(Communicator.voice_shortcuts(transcription: @hub.transcription["enter"], network: network))
      # Shorten only speech. The original options and braille retain the
      # transcript, timestamp and status, even during automatic playback.
      @list.voice_prompt = proc do |item|
        if (@voice_selection != item.id || @auto_item&.id == item.id) && autoplay_voice?(item)
          @voice_labels[item.id]&.first
        end
      end
      bind_playback_keys(@list) do
        item = selected_message
        if item&.voice_seconds
          operate { toggle_voice(item, trigger: :space) }
        elsif item&.attachment
          operate { toggle_attachment_playback(item, trigger: :space) }
        end
      end
    end

    def bind_playback_space(control, &toggle)
      control.on(:key_space) do |modifiers|
        next if modifiers&.any? || !key_first_pressed?(:key_space)
        toggle.call
      end
    end

    def bind_playback_keys(control, &toggle)
      control.extend(PlaybackKeys)
      bind_playback_space(control, &toggle)
      [:key_left, :key_right].each do |event|
        control.on(event) do |modifiers|
          next if modifiers&.any?
          if control.equal?(@list) && event == :key_right && (call = selected_call)
            open_call(call, :join) if key_first_pressed?(event)
          else
            voice_arrow(control)
          end
        end
      end
      # ListBox consumes Up and Down to navigate. Player handles only the modified arrows.
      [:keyr_control, :keyr_shift].each do |event|
        control.on(event) do |modifiers|
          next unless @voice && modifiers.count(true) == 1 && (key_held?(:key_up) || key_held?(:key_down))
          voice_arrow(control, tempo: event == :keyr_control)
        end
      end
    end

    def voice_arrow(control, tempo: false)
      return unless playing_item?(selected_message)
      return unless control.equal?(@list) || (@playing_part && @playing_part == selected_playback_part(control))
      return close_voice unless valid?
      playback_control(:update) { @voice.update }
      control.handle_tempo_key if tempo
    end

    # Arm once per user selection. Updates to read receipts and returning
    # from the player or editor must not restart a paused recording.
    def arm_voice_autoplay
      item = selected_message
      return if @voice_selection == item&.id
      @voice_selection = item&.id
      cancel_voice_autoplay
      return unless autoplay_voice?(item)
      @auto_item = item
      @auto_time = now
    end

    def autoplay_voice?(item)
      return false unless item&.voice_seconds && !@closed && !@recording && !@transcribing && !@detail_message &&
        Communicator.foreground? && @form && @form.fields[@form.index].equal?(@list) && @hub.active == @key &&
        !voice_device_busy?
      network = @hub.direct_network(@chat)
      return false unless network
      mode = @hub.effective_voice_autoplay
      return true if mode == "always"
      return false unless mode == "without_transcription" && !transcript_for(item)
      network == "telegram" || item.text.to_s.strip.empty?
    end

    def cancel_voice_autoplay(reason = :interrupted)
      detach_voice_autoplay(reason)&.close
    end

    def detach_voice_autoplay(reason = nil)
      task = @auto_task
      if reason && @auto_context
        media_detail(:playback_end, reason, context: @auto_context, elapsed_ms: ((now - @auto_time) * 1000).round)
      end
      @auto_task = @auto_item = @auto_time = @auto_context = @speech_wait = nil
      task
    end

    def claim_voice_autoplay(item)
      if @auto_task && same_content?(@auto_item, item) && @auto_item.voice_seconds == item.voice_seconds
        detach_voice_autoplay(:takeover)
      else
        cancel_voice_autoplay
        nil
      end
    end

    def check_voice_autoplay
      return unless @auto_item
      return cancel_voice_autoplay(:message_changed) unless same_content?(@auto_item, selected_message)
      return cancel_voice_autoplay(:focus_lost) unless Communicator.foreground?
      return cancel_voice_autoplay unless autoplay_voice?(@auto_item)
      item = voice_target(@auto_item)
      unless @auto_task
        # Skip rows passed over while browsing. Fetch asynchronously so
        # moving off the item can still cancel a slow download.
        return if now - @auto_time < 0.75
        return cancel_voice_autoplay if playing_item?(item)
        source, chat, log = @source, @chat, @hub.diagnostics
        cache = @hub.media_cache
        network = @hub.direct_network(chat)
        media_action(:voice, surface: :messages, trigger: :autoplay) do |step|
          @auto_context = Diagnostics.current
          media_detail(:autoplay_wait, :ready, delay_ms: 750, wait_ms: ((now - @auto_time) * 1000).round)
          timeout = AttachmentTransfer.voice_file?(item) ? AttachmentTransfer::TASK_TIMEOUT : 55
          @auto_task = VoiceFetch.new(timeout: timeout) do |token|
            media_download(:voice) do
              log.track(:voice, source: :autoplay, network: network) do
                cache.fetch(source, chat, item, token, voice: true) { source.voice(chat, item, token) }
              end
            end
          end
          step.result = :pending
        end
      end
      return unless @auto_task.done?
      if speech_actived
        unless @speech_wait
          @speech_wait = now
          media_detail(:autoplay_wait, :pending, context: @auto_context, reason: :speech_active)
        end
        return
      end
      if @speech_wait
        media_detail(:autoplay_wait, :resumed, context: @auto_context, reason: :speech_active,
          wait_ms: ((now - @speech_wait) * 1000).round)
      end
      context = @auto_context
      task = detach_voice_autoplay
      bytes = nil
      @hub.diagnostics.with_context(context) do
        bytes = task.take
        return media_detail(:playback_end, :interrupted) unless autoplay_voice?(item)
        close_voice
        @automatic_voice = true if open_voice_stream(voice_target(item), bytes, automatic: true)
      end
    rescue EltenAPI::Tasks::Busy, EltenAPI::Tasks::TimedOut, EltenAPI::Tasks::Cancelled, Failure => e
      media_detail(:playback_end, @hub.diagnostics.trace_error(e), context: context || @auto_context, error: e)
      cancel_voice_autoplay(nil)
    ensure
      task&.close
      AttachmentTransfer.release(bytes) unless bytes.equal?(@playing_file)
    end

    def voice_menu(menu, item)
      return unless item&.voice_seconds
      label = if playing_item?(item)
        @voice.paused? ? Language.text("Resume voice message") : Language.text("Pause voice message")
      else
        Language.text("Play voice message")
      end
      menu.option(label) { operate { toggle_voice(item, trigger: :menu) } }
      voice_progress_menu(menu, item)
    end

    def voice_progress_menu(menu, item, shortcut: "")
      return unless playing_item?(item) && @voice.sound&.opened? && !@voice.completed
      player = @voice
      label = if audio_part?(@playing_part)
        Language.text("Announce audio playback position")
      else
        @playing_part ? Language.text("Announce video playback progress") : Language.text("Announce voice message playback progress")
      end
      menu.option(label, nil, shortcut) do
        next unless Communicator.foreground? && valid? && player.equal?(@voice)
        next unless playing_item?(item) && playing_item?(selected_message) && player.sound&.opened?
        elapsed, total = player.position, player.duration
        next unless elapsed&.finite? && total&.finite? && total.positive? && elapsed < total
        length = [total.round, 1].max
        position = elapsed.floor.clamp(0, length)
        speak(Language.text("%{position} of %{duration}.") % { position: spoken_time(position), duration: spoken_time(length, total: true) })
      end
    end

    def playing_item?(item)
      @voice && same_content?(@voice_item, item) && item.time == @voice_item.time &&
        item.mine == @voice_item.mine && item.voice_seconds == @voice_item.voice_seconds
    end

    def voice_target(item)
      current = ensure_target(item)
      unless current.voice_seconds == item.voice_seconds && same_content?(item, current) &&
          selected_message == current
        raise Failure.new(:unavailable)
      end
      current
    rescue Failure
      media_detail(:media_selection, :message_changed)
      raise
    end

    def voice_action(item, trigger, &block)
      context = @auto_context if @auto_context && same_content?(@auto_item, item)
      @hub.diagnostics.with_context(context) do
        media_action(:voice, surface: :messages, trigger: trigger) do |step|
          next media_stop(step, :media_selection, :focus_lost) unless playback_foreground?(:voice, :before)
          block.call(step)
        end
      end
    end

    # Elten accepts the gesture in the foreground. Switching applications
    # while the file is loading does not cancel an explicit play request.
    def playback_foreground?(kind, phase)
      Communicator.foreground? do |active, minimized|
        foreground = active && !minimized
        media_detail(:playback_focus, foreground ? :ok : :background, phase: phase,
          keyboard_active: active, minimized: minimized, active_or_child: !!::EltenWindow.active_or_child?,
          kind: kind, accepted: foreground || phase != :before)
      end
    end

    def toggle_voice(item, trigger:)
      voice_action(item, trigger) do |step|
        current = voice_target(item)
        if playing_item?(current) && !@voice.completed && !@voice.paused?
          pause_voice
          next media_stop(step, :playback_request, :paused)
        end
        play_voice(current, step)
      end
    rescue Failure => e
      raise unless e.reason == :unavailable
      alert(attachment_error(e.reason))
    end

    def play_voice(current, step)
      @pending_playback_error = nil
      pending = claim_voice_autoplay(current)
      if playing_item?(current) && !@voice.completed
        if @voice.paused?
          @playback = request_playback(@voice, resumed: true)
          step.result = :pending
        else
          media_detail(:playback_request, :already_pending)
        end
        return @voice
      end
      close_voice
      bytes = media_download(:voice) { @hub.voice(@chat, current, pending: pending, playback: true) }
      player = open_voice_stream(voice_target(current), bytes)
      step.result = player ? :pending : :focus_lost
      player
    ensure
      pending&.close
      AttachmentTransfer.release(bytes) unless bytes.equal?(@playing_file)
    end

    def open_voice_stream(current, bytes, automatic: false)
      return media_detail(:playback_end, :interrupted) if @closed || @hub.active != @key
      return media_detail(:playback_end, :focus_lost) if automatic && !Communicator.foreground?
      playback_foreground?(:voice, :after) unless automatic
      @voice = media_phase(:playback_open) do
        VoicePlayer.new.open(bytes, messenger: @view.messenger?(@chat), output: @hub.voice_output)
      end
      @playing_file = bytes if bytes.is_a?(AttachmentTransfer)
      @voice_item = current
      playback_foreground?(:voice, :execute) unless automatic
      @playback = request_playback(@voice)
      @voice
    rescue StandardError
      close_voice if @voice
      raise
    end

    def show_voice_message(item, text, trigger: :shortcut)
      current = nil
      begin
        player = voice_action(item, trigger) do |step|
          current = voice_target(item)
          play_voice(current, step)
        end
      rescue Failure => e
        raise unless current
        text = [attachment_error(e.reason), text].join("\r\n")
      end
      return unless current
      unless player
        voice_target(current)
        return show_message_text(current, text) if Communicator.foreground?
        return
      end
      @voice_selection = current.id
      @detail_message = current
      @form.cancel_button.label = Language.text("Back to message list")
      @form.replace_fields([player, *@form.fields.drop(1)])
    rescue StandardError
      if player && player.equal?(@voice)
        close_voice
        restore_message_list
      end
      raise
    end

    def voice_detail_menu(menu)
      item = @detail_message
      return unless item && playing_item?(item)
      voice_progress_menu(menu, item, shortcut: "i")
      menu.option(Language.text("Voice message contents")) do
        operate do
          next unless @detail_message == item && playing_item?(item)
          current = voice_target(item)
          display_text(message_text(current), header: sender(current))
        end
      end
    end

    def request_playback(player, resumed: false)
      player.play
      media_detail(:playback_request, resumed ? :resumed : :pending)
      media_detail(:playback_check, :not_ready, state: :paused) if player.paused?
      Playback.new(Diagnostics.current, now)
    rescue StandardError => e
      media_detail(:playback_request, @hub.diagnostics.trace_error(e), error: e)
      raise
    end

    # Elten's Player clears its pause flag even if the sound has not started.
    # Keep one trace per request across timer callbacks and report transitions only.
    def check_playback(player, playback, video: false)
      return unless playback
      return watch_playback(player, playback) if playback.checked
      return if player.paused?
      state = player.sound&.status&.to_sym || :unknown
      sampled = now
      elapsed = sampled - playback.started
      completed = player.completed
      position = player.position if !completed && state == :playing
      check_progress(player, playback, state, sampled, position) unless completed
      result = if completed || position&.positive?
        :ok
      elsif elapsed >= PLAYBACK_GRACE && [:stopped, :paused].include?(state)
        video ? :video_start_failed : :audio
      end
      return if !result && state == playback.state
      playback.state = state
      playback.checked = true if result
      playback.gap_started ||= sampled if state == :stalled
      gap = playback_gap(playback, sampled) if result == :ok
      media_detail(:playback_check, result || (state == :stalled ? :stalled : :pending),
        context: playback.context, state: state, elapsed_ms: (elapsed * 1000).round, gap_ms: gap)
      result
    rescue StandardError => e
      media_detail(:playback_check, @hub.diagnostics.trace_error(e), context: playback.context, error: e)
      raise
    end

    # A status change after startup is not another startup result. Only this
    # extra observation is optional, including when a native status query fails.
    def watch_playback(player, playback)
      state = player.sound&.status&.to_sym || :unknown
      sampled = now
      check_progress(player, playback, state, sampled)
      retrying = !!playback.sample_error
      return if state == playback.state && !retrying
      if state == :stopped && player.completed
        playback.state = state
        playback.sample_error = nil
        return
      end
      result = case state
      when :playing then playback.state == state ? :ok : :resumed
      when :paused, :stalled, :stopped then state
      else :not_ready
      end
      playback.sample_error = nil
      playback.state = state
      playback.gap_started ||= sampled unless state == :playing
      gap = playback_gap(playback, sampled) if state == :playing
      media_detail(:playback_state, result, context: playback.context, state: state,
        elapsed_ms: ((sampled - playback.started) * 1000).round, gap_ms: gap, retry: retrying)
      nil
    rescue StandardError => e
      return if playback.sample_error == e.class
      playback.sample_error = e.class
      media_detail(:playback_state, @hub.diagnostics.trace_error(e), context: playback.context, reason: :decoder_state, error: e)
      nil
    end

    def playback_gap(playback, sampled)
      started, playback.gap_started = playback.gap_started, nil
      ((sampled - started) * 1000).round if started
    end

    # A processing pipeline can remain :playing while its position is fixed.
    # Compare samples in memory. Do not write positions or alter playback,
    # the start verdict or the playback receipt based on an observation.
    def check_progress(player, playback, state, sampled, position = nil)
      if state != :playing || player.paused?
        playback.sample_at = playback.last_move = playback.last_position = playback.frozen = nil
        return
      end
      return if playback.sample_at && sampled - playback.sample_at < PROGRESS_SAMPLE
      playback.sample_at = sampled
      position ||= player.position
      return unless position.is_a?(Numeric) && position.finite?
      if playback.position_error
        playback.position_error = nil
        media_detail(:playback_progress, :ok, context: playback.context, reason: :position_query, retry: true)
      end
      if playback.last_position != position
        if playback.frozen
          media_detail(:playback_progress, :resumed, context: playback.context, reason: :position_changed,
            gap_ms: ((sampled - playback.last_move) * 1000).round)
        end
        playback.last_position = position
        playback.last_move = sampled
        playback.frozen = false
      elsif !playback.frozen && sampled - playback.last_move >= PROGRESS_WARNING
        playback.frozen = true
        media_detail(:playback_progress, :stalled, context: playback.context, reason: :position_unchanged,
          state: state, gap_ms: ((sampled - playback.last_move) * 1000).round)
      end
      nil
    rescue StandardError => e
      playback.last_position = playback.last_move = playback.frozen = nil
      return if playback.position_error == e.class
      playback.position_error = e.class
      media_detail(:playback_progress, @hub.diagnostics.trace_error(e), context: playback.context,
        reason: :position_query, error: e)
    end

    def playback_control(stage, context: @playback&.context || Diagnostics.current)
      yield
    rescue StandardError => e
      @hub.diagnostics.detail(:playback_control, @hub.diagnostics.trace_error(e), context: context,
        network: @chat.account.network, audio_stage: stage, error: e)
      raise
    end

    def finish_playback(reason)
      if @playback
        media_detail(:playback_end, reason, context: @playback.context,
          elapsed_ms: ((now - @playback.started) * 1000).round)
      end
      @playback = nil
    end

    def check_voice
      check_attachment_playback_error if @pending_playback_error
      check_voice_autoplay
      return unless @voice
      current = @by_id[@voice_item.id]
      unless playing_item?(current)
        return restore_message_list if @form.fields.first.equal?(@voice) && Communicator.foreground?
        return close_voice(:message_changed)
      end
      unless selected_message == current
        unless @voice.paused?
          playback_control(:pause) { @voice.pause }
          finish_playback(:message_changed)
        end
        return
      end
      kind = playback_kind(@playing_part)
      result = check_playback(@voice, @playback, video: kind == :video)
      if result && @playing_part
        @hub.diagnostics.with_context(@playback.context) { attachment_playback_result(result, kind) }
      end
      if [:video_start_failed, :audio].include?(result)
        detail = @form.fields.first.equal?(@voice)
        close_voice(result)
        restore_message_list if detail
        return attachment_playback_error(current, result, kind)
      end
      unless @voice_notified || @voice.paused? || !Communicator.foreground?
        if @voice.position.positive? && (@voice.sound.playing? || @voice.completed)
          @voice_notified = true
          @hub.diagnostics.with_context(@playback&.context) do
            media_detail(:playback_notify, :ready, kind: kind, mine: current.mine,
              automatic: !!@automatic_voice)
            read_selected(current, trigger: :playback)
            if !@playing_part && !current.mine && current.voice_seconds && (@view.telegram?(@chat) || @view.whatsapp?(@chat)) && valid?
              @hub.voice_played(@chat, current)
            end
          end
        end
      end
      return unless @voice&.completed
      if @automatic_voice && Communicator.foreground? && @hub.active == @key && @form.fields[@form.index].equal?(@list)
        metadata = @voice_labels[current.id]&.last
        speak(metadata, stop: false) unless metadata.to_s.empty?
      end
      @automatic_voice = false
      return close_voice(:completed) unless @form.fields.first.equal?(@voice)
      context = @playback&.context
      pause_voice(:completed)
      playback_control(:seek, context: context) { @voice.sound.position = 0 }
    end

    def pause_voice(reason = :paused)
      cancel_voice_autoplay(reason)
      if @voice && !@voice.paused?
        playback_control(:pause) { @voice.pause }
        finish_playback(reason)
      end
    end

    def close_voice(reason = :interrupted)
      context = @playback&.context || Diagnostics.current
      cancel_voice_autoplay(reason)
      playback_control(:close) { @voice.close } if @voice
    ensure
      finish_playback(reason)
      @voice = @voice_item = @voice_notified = @automatic_voice = nil
      MediaTrace.cleanup(@playing_file, playback_kind(@playing_part), context: context) if @playing_file
      @playing_file = @playing_part = nil
    end
  end
end
