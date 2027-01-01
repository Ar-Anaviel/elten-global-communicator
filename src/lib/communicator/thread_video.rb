module Communicator
  class VideoFile
    MIME = {
      "video/mp4" => ".mp4", "video/quicktime" => ".mov", "video/x-quicktime" => ".mov",
      "video/3gp" => ".3gp", "video/3gpp" => ".3gp", "video/3g2" => ".3g2", "video/3gpp2" => ".3g2",
      "video/m4v" => ".m4v", "video/x-m4v" => ".m4v", "video/webm" => ".webm",
      "video/x-matroska" => ".mkv", "video/matroska" => ".mkv", "video/avi" => ".avi",
      "video/x-msvideo" => ".avi", "video/x-ms-wmv" => ".wmv", "video/mpeg" => ".mpeg",
      "video/mp2t" => ".ts", "video/ogg" => ".ogv", "video/x-flv" => ".flv"
    }.transform_values(&:freeze).freeze
    EXTENSIONS = (MIME.values.uniq + %w[.mpg .video]).freeze
    ISO = %w[.mp4 .mov .m4v .3gp .3g2].freeze

    def self.native?(media)
      %w[video video_note animation].include?(media.kind)
    end

    def self.document?(media)
      %w[document file].include?(media.kind) && name?(media.name)
    end

    def self.name?(name)
      Document.valid_name?(name, EXTENSIONS)
    end

    # Preserve a safe original name when possible. A missing or unfamiliar
    # subtype never becomes a shell association supplied by the sender.
    def self.received_name(name, mime, fallback:, note: false)
      return unless name.nil? || name == "" || Document.valid_leaf?(name)
      type = mime.to_s.split(";", 2).first.to_s.strip.downcase
      return unless type.empty? || type == "application/octet-stream" || type.start_with?("video/")
      ext = MIME[type]
      if name?(name) && !name.start_with?(".")
        original = File.extname(name).downcase
        return name if !ext || ext == original || (ext == ".mpeg" && original == ".mpg")
      end
      fallback + (ext || (note ? ".mp4" : ".video"))
    end

    def self.available?(part)
      media = part.media
      return false unless media.is_a?(DownloadableMedia)
      native?(media) && (media.name.to_s.empty? || name?(media.name))
    end

    def self.mp4?(name)
      name?(name) && File.extname(name).casecmp?(".mp4")
    end

    def self.external_name?(name)
      name?(name) && !%w[.ts .video].include?(File.extname(name).downcase)
    end

    def self.checked_path(file, audio: false)
      raise Failure.new(:media_mismatch) unless name?(file.name)
      extension = File.extname(file.name).downcase
      MediaTrace.phase(:media_probe, kind: :video, video_ext: extension.delete_prefix(".").to_sym,
          phase: audio ? :execute : :check) do
        path = file.playback_path
        raise Failure.new(:media_mismatch) unless File.lstat(path).file?
        File.open(path, "rb") do |io|
          raise Failure.new(:media_mismatch) unless io.size == file.size
          new(io).check(audio, extension)
        end
        path
      end
    rescue SystemCallError, IOError, ArgumentError
      raise Failure.new(:media_mismatch), cause: nil
    end

    def initialize(io)
      @io = io
      @headers = 0
    end

    def check(audio, extension)
      header = @io.read(512).to_s.b
      @io.rewind
      if ISO.include?(extension) || header.byteslice(4, 4) == "ftyp"
        raise Failure.new(:media_mismatch) unless ISO.include?(extension) || audio
        @quicktime = extension == ".mov" || extension == ".video"
        check_tracks(audio)
      elsif audio
        # A local, private file only. Let Elten's decoder recognise the
        # stream even if this client has no extension for its container.
        prefix = header.delete_prefix("\xef\xbb\xbf".b).lstrip
        if prefix.empty? || prefix.start_with?("MZ", "#!", "<") || prefix.match?(/\A(?:#EXT|\[playlist\]|https?:\/\/)/i)
          raise Failure.new(:media_mismatch)
        end
      elsif !external_format?(extension, header)
        raise Failure.new(:media_mismatch)
      end
    end

    def check_audio_track
      check_tracks(true, audio_only: true)
    end

    private

    def external_format?(extension, header)
      case extension
      when ".webm", ".mkv"
        header.start_with?("\x1a\x45\xdf\xa3".b) && header.include?(extension == ".webm" ? "webm" : "matroska")
      when ".avi" then header.start_with?("RIFF") && header.byteslice(8, 4) == "AVI "
      when ".wmv" then header.start_with?("\x30\x26\xb2\x75\x8e\x66\xcf\x11\xa6\xd9\x00\xaa\x00\x62\xce\x6c".b)
      when ".mpeg", ".mpg" then header.start_with?("\0\0\1\xba".b, "\0\0\1\xb3".b)
      when ".ogv" then header.start_with?("OggS") && header.include?("theora")
      when ".flv" then header.start_with?("FLV\x01") && header.getbyte(4)&.odd?
      else false
      end
    end

    def check_tracks(audio, audio_only: false)
      @audio = @video = false
      payload = false
      boxes(@io.size) do |tag, limit|
        case tag
        when "moov" then read_tracks(limit, "trak", "mdia", "hdlr")
        when "mdat" then payload = true if limit > @io.pos
        end
        break if payload && @video
      end
      expected = audio_only ? (@audio && !@video) : @video
      result = :media_mismatch unless payload && expected
      result ||= :video_no_audio if audio && !@audio
      Diagnostics.current&.log&.detail(:media_validate, result || :ok, kind: audio_only ? :audio : :video,
        payload: payload, video_track: !!@video, audio_track: !!@audio)
      raise Failure.new(result) if result
    end

    def read_tracks(boundary, expected, *children)
      boxes(boundary) do |type, last|
        next unless type == expected
        if children.any?
          read_tracks(last, *children)
        elsif last - @io.pos >= 12
          handler = read_header(12).byteslice(8, 4)
          @video ||= handler == "vide"
          @audio ||= handler == "soun"
        end
      end
    end

    def read_header(count)
      data = @io.read(count)
      raise Failure.new(:media_mismatch) unless data&.bytesize == count
      data
    end

    def boxes(boundary)
      while (start = @io.pos) < boundary
        # Bound parsing work on the UI thread, independently of media size.
        @headers += 1
        raise Failure.new(:media_mismatch) if @headers > 16_384
        raise Failure.new(:media_mismatch) if boundary - start < 8
        length, type = read_header(8).unpack("Na4")
        if length == 1
          raise Failure.new(:media_mismatch) if boundary - @io.pos < 8
          length = read_header(8).unpack1("Q>")
        elsif length.zero?
          length = boundary - start
        end
        limit = start + length
        raise Failure.new(:media_mismatch) unless limit.between?(@io.pos, boundary)
        if start.zero?
          classic = @quicktime && %w[moov mdat wide free skip].include?(type)
          raise Failure.new(:media_mismatch) unless classic || (type == "ftyp" && limit - @io.pos >= 8)
        end
        yield type, limit
        @io.pos = limit
      end
    end
  end

  module ThreadVideo
    # EditBox normally consumes Space before dispatching key events. Only
    # expose it for playback or to explain why an attachment cannot be previewed.
    module VideoDetailKeys
      def key_processed(key)
        key == :space ? false : super
      end
    end

    private

    def audio_part?(part)
      media = part&.media
      media.is_a?(DownloadableMedia) && media.kind == "audio" &&
        (media.name.to_s.empty? || DownloadedFile.audio_name?(media.name))
    end

    def playable_part?(part)
      audio_part?(part) || VideoFile.available?(part)
    end

    def playback_kind(part)
      return :voice unless part
      audio_part?(part) ? :audio : :video
    end

    def bind_video_detail(field, item)
      return unless file_attachment?(item)
      parts = attachment_parts(item)
      playable = parts.any? { |part| playable_part?(part) }
      return unless playable || unpreviewable_attachment(parts)
      field.extend(VideoDetailKeys)
      field.add_tip(Language.text("Space plays or pauses an audio file or the soundtrack of a video.")) if playable
      bind_playback_space(field) do
        next unless @form.fields[@form.index].equal?(field) && @detail_message == item
        operate { toggle_attachment_playback(item, surface: :message_detail, trigger: :space) }
      end
      field.on(:blur) { pause_voice(:focus_lost) if @playing_part }
    end

    def bind_video_attachments(list)
      list.add_tip(Language.text("Enter opens the attachment options or the folder selection dialog. Space plays or pauses an audio file or the soundtrack of a video."))
      bind_playback_keys(list) do
        part = selected_attachment_part(list)
        if part
          operate { toggle_attachment_playback(@attachment_item, part, surface: :attachments, trigger: :space) }
        else
          media_action(:attachment_preview, surface: :attachments, trigger: :space) do |step|
            media_stop(step, :media_selection, @attachments.equal?(list) ? :no_media : :message_changed)
          end
        end
      end
      list.on(:move) { pause_voice(:message_changed) if @playing_part && @playing_part != selected_playback_part(list) }
      list.on(:blur) { pause_voice(:focus_lost) if @playing_part }
    end

    def selected_playback_part(control)
      part = selected_attachment_part(control)
      part if part && playable_part?(part)
    end

    def video_menu(menu, item, parts, surface)
      tracks = parts.select { |part| audio_part?(part) }
      if playing_item?(item) && tracks.include?(@playing_part) && !@voice.completed
        label = @voice.paused? ? Language.text("Resume audio") : Language.text("Pause audio")
        selected = @playing_part
        menu.option(label) { operate { toggle_attachment_playback(item, selected, surface: surface, trigger: :menu) } }
        voice_progress_menu(menu, item)
      end
      videos = parts.select { |part| VideoFile.available?(part) }
      return if videos.empty?
      active = playing_item?(item) && videos.include?(@playing_part) && !@voice.completed
      label = if active
        @voice.paused? ? Language.text("Resume video soundtrack") : Language.text("Pause video soundtrack")
      else
        Language.text("Play video soundtrack")
      end
      menu.option(label) { operate { toggle_attachment_playback(item, videos.one? ? videos.first : nil, surface: surface, trigger: :menu, candidates: videos) } }
      voice_progress_menu(menu, item) if active
      external = videos.select { |part| part.media.name.to_s.empty? || VideoFile.external_name?(part.media.name) }
      return if external.empty?
      menu.option(Language.text("Save and open the video in the default player")) do
        operate do
          media_action(:video_open, surface: surface, trigger: :menu) do |step|
            part = media_choice(step, :media_selection) { choose_attachment(item, external) }
            next unless part
            ensure_attachment(item)
            next unless media_consent(step, Language.text("Save the video in the selected folder and open it in the default player?"))
            download_attachment(item, part, step, open_video: true)
          end
        end
      end
    end

    # For a mixed album there is no single answer. Only describe a specific
    # attachment, or a set for which every attachment has the same actions.
    def unpreviewable_attachment(parts)
      return if parts.empty? || parts.any? { |part| playable_part?(part) || attachment_preview_kind(part) }
      first = parts.first
      first if parts.all? { |part| part.media.is_a?(DownloadableMedia) == first.media.is_a?(DownloadableMedia) }
    end

    def toggle_attachment_playback(item, part = nil, surface: :messages, trigger:, candidates: nil)
      parts = file_attachment?(item) ? attachment_parts(item) : []
      choices = candidates || parts.select { |p| playable_part?(p) }
      playable = part ? playable_part?(part) : choices.any?
      return explain_attachment(item, part, parts, surface, trigger) unless playable
      if !part && playing_item?(item) && choices.include?(@playing_part) && !@voice.completed
        part = @playing_part
      end
      kind = audio_part?(part || choices.first) ? :audio : :video
      media_action(kind, surface: surface, trigger: trigger) do |step|
        next media_stop(step, :media_selection, :no_media) unless file_attachment?(item)
        next media_stop(step, :media_selection, :focus_lost) unless playback_foreground?(kind, :before)
        unless part
          part = media_choice(step, :media_selection) { choose_attachment(item, choices) }
          next unless part
          kind = playback_kind(part)
        end
        play_attachment(item, part, step, surface, kind)
      end
    rescue Failure => e
      attachment_playback_error(item, e.reason, kind)
    end

    def play_attachment(item, part, step, surface, kind)
      @pending_playback_error = nil
      ensure_video_target(item, part, surface)
      return media_stop(step, :media_selection, :no_media) unless playable_part?(part)
      if playing_item?(item) && @playing_part == part && !@voice.completed
        if @voice.paused?
          start_attachment_audio(@voice, kind)
          step.result = :pending
        else
          pause_voice
          media_stop(step, :playback_request, :paused)
        end
        return
      end
      if @view.telegram?(@chat)
        prompt = kind == :audio ?
          Language.text("Play this audio file? Telegram may create a temporary file. EGK may retain a copy according to the media storage settings.") :
          Language.text("Play the video soundtrack? Telegram may create a temporary file. EGK may retain a copy according to the media storage settings.")
        return unless media_consent(step, prompt)
      end
      close_voice
      file = fetch_attachment(item, part, playback: true)
      playback_foreground?(kind, :after)
      ensure_video_target(item, part, surface)
      player = media_phase(:playback_open, kind: kind) do
        if kind == :audio
          VoicePlayer.new.open_track(file, output: @hub.voice_output)
        else
          VoicePlayer.new.open_video(file, output: @hub.voice_output)
        end
      end
      ensure_video_target(item, part, surface)
      playback_foreground?(kind, :execute)
      start_attachment_audio(player, kind)
      @voice, @voice_item = player, item
      @playing_part, @playing_file = part, file
      step.result = :pending
    rescue Failure => e
      attachment_playback_result(e.reason, kind) if file || [:video_start_failed, :audio].include?(e.reason)
      raise
    ensure
      begin
        playback_control(:close, context: Diagnostics.current) { player.close } if player && !player.equal?(@voice)
      ensure
        MediaTrace.cleanup(file, kind) if file && !file.equal?(@playing_file)
      end
    end

    def explain_attachment(item, selected, parts, surface, trigger)
      media_action(:attachment_preview, surface: surface, trigger: trigger) do |step|
        part = unpreviewable_attachment(selected ? [selected] : parts)
        next media_stop(step, :media_selection, :no_media) unless part
        next media_stop(step, :media_selection, :focus_lost) unless Communicator.foreground?
        ensure_video_target(item, part, surface)
        unavailable = attachment_unavailable(part.media)
        reason = %w[document file].include?(part.media.kind) ? :document : :media_kind
        media_stop(step, :media_selection, unavailable ? :unavailable : :skipped, reason: reason)
        alert(unavailable || Language.text("No preview is available for this attachment. You can only save it."))
      end
    end

    def start_attachment_audio(player, kind)
      @playback = request_playback(player, resumed: player.equal?(@voice))
    rescue StandardError
      reason = kind == :audio ? :audio : :video_start_failed
      media_detail(:playback_request, reason, kind: kind)
      close_voice if player.equal?(@voice)
      raise Failure.new(reason), cause: nil
    end

    def current_video_message?(item)
      @hub.active == @key && @session_revision == @hub.session_revision && @source.equal?(@hub.thread_source(@key)) &&
        Forwarding.unchanged?(item, selected_message) && Forwarding.unchanged?(item, @by_id[item.id])
    end

    def ensure_video_target(item, part, surface)
      ensure_attachment(item)
      unless current_video_message?(item) && (surface != :attachments || (@attachments && selected_attachment_part(@attachments) == part))
        media_detail(:media_selection, :message_changed, reason: :target_changed)
        raise Failure.new(:unavailable)
      end
    end

    # A save borrows the player's file, after rechecking access to this part.
    def reusable_playback_file(item, part)
      return unless @playing_file && @playing_part == part && Forwarding.unchanged?(@voice_item, item)
      file = @playing_file
      point = audio_part?(part) ? :audio_cache : :video_cache
      media_phase(point, phase: :check, cached: true, kind: playback_kind(part)) do
        ensure_video_target(item, part, :messages)
        @hub.verify_download(@chat, item)
        ensure_video_target(item, part, :messages)
        raise Failure.new(:media_storage) unless file.equal?(@playing_file) && file.valid?
      end
      file
    end

    def attachment_playback_result(result, kind)
      stage = kind == :audio ? :audio_playback : :video_playback
      @hub.diagnostics.record(stage, result, network: @chat.account.network)
    end

    def check_attachment_playback_error
      item, reason, kind = @pending_playback_error
      current = current_video_message?(item)
      return if current && !Communicator.foreground?
      @pending_playback_error = nil
      @hub.diagnostics.detail(:playback_notify, current ? :ready : :message_changed, network: @chat.account.network,
        kind: kind, phase: :take)
      attachment_playback_error(item, reason, kind) if current
    end

    def attachment_playback_error(item, reason, kind = :video)
      return if @closed
      unless Communicator.foreground?
        return unless current_video_message?(item)
        @pending_playback_error = [item, reason, kind]
        @hub.diagnostics.detail(:playback_notify, :queued, network: @chat.account.network, kind: kind, phase: :enqueue)
        return
      end
      return alert(Language.text("Could not play the recording.")) if kind == :voice
      if kind == :audio
        return alert(reason == :audio ? Language.text("This file cannot be played.") : attachment_error(reason))
      end
      message = case reason
      when :video_no_audio then Language.text("The video has no audio track.")
      when :video_start_failed then Language.text("Elten did not start playing the video soundtrack.")
      when :audio then Language.text("Could not play the video soundtrack.")
      else return alert(attachment_error(reason))
      end
      alert([message, Language.text("Press Enter in the attachments list to save the video.")].join(" "))
    end

    def launch_video(item, part, path, step)
      ensure_attachment(item)
      raise Failure.new(:unavailable) unless attachment_parts(item).include?(part) && VideoFile.available?(part)
      raise Failure.new(:media_mismatch) unless VideoFile.external_name?(File.basename(path)) && File.lstat(path).file?
      return media_stop(step, :media_open, :focus_lost) unless Communicator.foreground?
      pause_voice
      absolute = File.absolute_path(path)
      absolute = absolute.tr("/", File::ALT_SEPARATOR) if File::ALT_SEPARATOR
      media_detail(:media_open, :start)
      return media_detail(:media_open) if platform_open_url(absolute)
      video_open_failed(path, step)
    rescue SystemCallError, IOError, ArgumentError => e
      video_open_failed(path, step, error: e)
    end

    def video_open_failed(path, step, error: nil)
      media_stop(step, :media_open, :open_failed, error: error)
      alert(Language.text("Saved %{name}, but could not open the video in the default player.") % { name: File.basename(path) })
    end
  end
end
