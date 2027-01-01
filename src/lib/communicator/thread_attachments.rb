module Communicator
  module ThreadAttachments
    AttachmentActionInfo = Data.define(:name, :size)

    private

    def file_attachment?(item)
      return false unless item && !voice_message?(item)
      return @view.messenger?(@chat) if item.attachment.is_a?(MediaGroup)
      item.attachment.is_a?(MediaInfo) && !@hub.direct_network(@chat).nil?
    end

    def attachment_menu(menu, item, selected = nil)
      return unless file_attachment?(item)
      transcription_menu(menu, item, selected) if selected
      parts = attachment_parts(item)
      available = parts.select { |part| part.media.is_a?(DownloadableMedia) }
      return if available.empty?
      surface = selected ? :attachments : :messages
      if !selected || available.include?(selected)
        candidates = selected ? [selected] : available
        preview_menu(menu, item, candidates, surface)
        video_menu(menu, item, candidates, surface)
        menu.option(Language.text("Save as")) do
          operate do
            media_action(:attachment_save, surface: surface, trigger: :menu, rename: true) do |step|
              part = media_choice(step, :media_selection) { selected || choose_attachment(item, available) }
              download_attachment(item, part, step, rename: true) if part
            end
          end
        end
      end
      if available.size > 1
        label = available.size == item.attachment.total ? Language.text("Save all attachments") : Language.text("Save available attachments")
        menu.option(label) do
          operate do
            media_action(:attachment_group, surface: surface, trigger: :menu, count: available.size) do |step|
              download_group(item, available, step)
            end
          end
        end
      end
    end

    def attachment_preview_kind(part)
      media = part&.media
      return unless media.is_a?(DownloadableMedia)
      return :audio if audio_part?(part)
      return :audio if %w[document file].include?(media.kind) && DownloadedFile.audio_name?(media.name)
      DownloadedFile.preview_kind(media.name, media.bytes, media.kind)
    end

    def preview_menu(menu, item, parts, surface)
      parts.group_by { |part| attachment_preview_kind(part) }.each do |kind, matching|
        next unless kind
        label = kind == :audio ? Language.text("Play audio") : Language.text("Show text")
        menu.option(label) do
          operate do
            media_action(:attachment_preview, surface: surface, trigger: :menu, kind: kind) do |step|
              part = media_choice(step, :media_selection) { choose_attachment(item, matching) }
              preview_attachment(item, part, kind, step) if part
            end
          end
        end
      end
    end

    def preview_attachment(item, part, kind, step)
      ensure_attachment(item)
      return if @view.telegram?(@chat) &&
        !media_consent(step, Language.text("Preview the attachment? Telegram may create a temporary file. EGK may keep a copy according to your media storage settings."))
      file = fetch_attachment(item, part, playback: kind == :audio)
      track = kind == :audio && attachment_preview_kind(part) == :audio && file.preview_kind != :audio
      unless track || file.preview_kind == kind
        media_detail(:media_validate, :media_mismatch, kind: kind, reason: :media_kind)
        raise Failure.new(:media_mismatch)
      end
      return media_stop(step, :media_preview, :focus_lost) unless Communicator.foreground?
      pause_voice
      if kind == :audio
        player = media_phase(:playback_open) do
          audio = VoicePlayer.new
          track ? audio.open_track(file, output: @hub.voice_output) : audio.open_attachment(file, output: @hub.voice_output)
        end
        control = player
      else
        text = file.preview_text
        unless text
          media_stop(step, :media_preview, :format)
          return alert(Language.text("Preview requires plain text in UTF-8."))
        end
        control = EditBox.new(file.name, type: EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly,
          text: text, detect_text_links: false)
      end
      show_attachment_preview(item, control, player, step)
    rescue Failure => e
      step.result = e.reason
      media_detail(:media_preview, e.reason, error: e)
      alert(e.reason == :audio ? Language.text("This file cannot be played.") : attachment_error(e.reason)) if Communicator.foreground?
    ensure
      begin
        playback_control(:close, context: Diagnostics.current) { player.close } if player
      ensure
        file&.close
        Secrets.erase(text)
      end
    end

    def show_attachment_preview(item, control, player, step)
      close = Button.new(Language.text("Close"))
      form = Form.new([control, close], quiet: true)
      form.cancel_button = form.accept_button = close
      close.on(:press) { form.resume }
      bindings = EltenAPI::Controls::FormBindings.new
      playback = nil
      bindings.timer(form, 0.25, repeat: true) do
        @hub.tick
        ensure_attachment(item)
        if player && !player.paused? && !Communicator.foreground?
          playback_control(:pause, context: playback&.context) { player.pause }
          media_stop(step, :playback_end, :focus_lost)
          playback = nil
        elsif playback && check_playback(player, playback) == :audio
          playback = nil
          media_stop(step, :playback_end, :audio)
          form.resume
        end
      rescue Failure => e
        step.result = :message_changed
        media_detail(:media_preview, :message_changed, error: e)
        form.resume
      end
      ensure_attachment(item)
      return media_stop(step, :media_preview, :focus_lost) unless Communicator.foreground?
      playback = request_playback(player) if player
      media_detail(:media_preview, :start)
      player ? form.wait_without_announcement : form.wait
      raise Failure.new(:audio) if step.result == :audio
      media_detail(:playback_end, player.completed ? :completed : :stopped) if playback
      media_detail(:media_preview, step.result || :ok)
    ensure
      bindings&.close
    end

    def choose_attachment(item, parts)
      return parts.first if parts.one?
      ensure_attachment(item)
      options = parts.map { |part| file_label(item, part) }
      index = choose_index(options, header: Language.text("Select an attachment"))
      parts.fetch(index) if index >= 0
    end

    def attachment_unavailable(media)
      return if media.is_a?(DownloadableMedia)
      Language.text("This attachment cannot be downloaded.")
    end

    def attachment_error(reason, multiple: false)
      return Language.text("The attachment download timed out. Try again.") if !multiple && reason == :timeout
      return @view.error_text(reason) unless reason == :unavailable && !@closed && valid?
      multiple ? Language.text("The attachments have changed or are unavailable.") : Language.text("The attachment has changed or is unavailable.")
    end

    def file_label(item, part)
      label = attachment_label(item, details: true, media: part.media)
      video = Language.text("Video", :media_type) if VideoFile.document?(part.media)
      [video, label, attachment_unavailable(part.media)].compact.join(". ")
    end

    def selected_attachment_part(control)
      return unless control && control.equal?(@attachments) && @attachment_item && control.index >= 0
      attachment_parts(@attachment_item)[control.index]
    end

    def activate_attachment(list)
      item = @attachment_item
      part = selected_attachment_part(list)
      media = part&.media
      kind = attachment_preview_kind(part)
      if kind
        # Ask Elten for the action only. EGK owns the transfer and access checks.
        media_action(:attachment_preview, surface: :attachments, trigger: :enter, kind: kind) do |step|
          ensure_attachment(item)
          action = media_choice(step, :media_selection) do
            if media.name
              attachment_action(AttachmentActionInfo.new(media.name, media.bytes))
            else
              index = choose_index([Language.text("Save"), Language.text("Play audio")],
                header: file_label(item, part), back_label: Language.text("Cancel"))
              [:save, :play][index] if index >= 0
            end
          end
          next unless action
          if part != selected_attachment_part(list)
            media_stop(step, :media_selection, :message_changed)
            next alert(attachment_error(:unavailable))
          end
          if action == :save
            save_selected_attachment(item, part)
          elsif (action == :play && kind == :audio) || (action == :view && kind == :text)
            preview_attachment(item, part, kind, step)
          end
        end
      else
        save_selected_attachment(item, part)
      end
    end

    def save_selected_attachment(item, part)
      media_action(:attachment_save, surface: :attachments, trigger: :enter, rename: false) do |step|
        unless part
          media_stop(step, :media_selection, :message_changed)
          next alert(attachment_error(:unavailable))
        end
        download_attachment(item, part, step)
      end
    end

    def update_message_controls
      update_attachment
      update_linked_media(selected_message, source: @source, index: @attachments ? 2 : 1)
    end

    def link_surface = :messages

    def link_menu(menu, list, message, urls)
      youtube_menu(menu, message, youtube_links(urls[list.index])) if list.index >= 0
    end

    def verify_link(message, control)
      raise Failure.new(:unavailable) unless @link_list.equal?(control)
      verify_media_message(message)
    end

    def update_attachment
      item = selected_message
      @pending_playback_error = nil if @pending_playback_error && !Forwarding.unchanged?(@pending_playback_error.first, item)
      item = nil unless file_attachment?(item)
      key = [item.id, item.time, item.mine, item.attachment] if item
      @attachment_item = item
      return if key == @attachment_key
      if @attachments && item&.attachment.is_a?(MediaGroup) && item.attachment.overlaps?(@attachment_key.last)
        previous = @attachment_key.last.parts
        parts = item.attachment.parts
        if parts.size > previous.size && (previous - parts).empty?
          @attachment_key = key
          @attachments.update_options(parts.map { |part| file_label(item, part) }, keys: parts.map(&:token))
          return
        end
      end
      fields = @form.fields.dup
      fields.delete(@attachments) if @attachments
      @attachment_key = key
      @attachments = nil
      if item
        parts = attachment_parts(item)
        options = parts.map { |part| file_label(item, part) }
        keys = parts.map(&:token) if item.attachment.is_a?(MediaGroup)
        list = @attachments = ListBox.new(options, header: Language.text("Attachments"), keys: keys, index: 0, quiet: true)
        bind_video_attachments(list)
        list.on(:select) { operate { activate_attachment(list) } }
        list.bind_context do |menu|
          attachment_menu(menu, @attachment_item, attachment_parts(@attachment_item).fetch(list.index)) if @attachments.equal?(list)
        end
        fields.insert(1, list)
      end
      @form.replace_fields(fields, fallback: :first)
    end

    def download_attachment(item, part, step, rename: false, open_video: false)
      ensure_attachment(item)
      raise Failure.new(:unavailable) if open_video && !VideoFile.available?(part)
      reason = attachment_unavailable(part.media)
      if reason
        media_stop(step, :media_selection, :unavailable)
        return alert(reason)
      end
      directory = media_choice(step, :media_folder) { attachment_directory }
      return unless directory
      ensure_attachment(item)
      folder = attachment_folder_id(directory)
      if rename
        suggested = part.media.name || media_types.fetch(part.media.kind)
        media_detail(:media_name, :start)
        name = input_text(Language.text("Save as"), text: suggested.dup, escapable: true, max_length: 180)
        return media_stop(step, :media_name, :cancelled) unless name
        name = DownloadedFile.save_name(name, part.media.name)
        return invalid_attachment_name(step) unless name
        media_detail(:media_name)
      end
      path = save_attachment(item, part, directory, folder, name, video: open_video)
      return invalid_attachment_name(step) unless path
      return launch_video(item, part, path, step) if open_video
      alert(Language.text("Saved %{name}.") % { name: File.basename(path) })
    rescue Failure => e
      step.result = e.reason
      alert(attachment_error(e.reason))
    rescue SystemCallError, IOError, ArgumentError => e
      media_stop(step, :media_save, :save_failed, error: e)
      alert(Language.text("Could not save the attachment. Check the folder."))
    end

    def invalid_attachment_name(step)
      media_stop(step, :media_name, :invalid_name)
      alert(Language.text("Invalid file name. Keep the original extension."))
    end

    def download_group(item, parts, step)
      saved = 0
      ensure_attachment(item)
      directory = media_choice(step, :media_folder) { attachment_directory }
      return unless directory
      begin
        folder = attachment_folder_id(directory)
        parts.each do |part|
          save_attachment(item, part, directory, folder)
          saved += 1
        end
      rescue Failure => e
        error = e
        step.result = e.reason
        reason = attachment_error(e.reason, multiple: true)
      rescue SystemCallError, IOError, ArgumentError => e
        error = e
        step.result = :save_failed
        reason = Language.text("Could not save the attachment. Check the folder.")
      end
      media_detail(:media_save, step.result || :ok, saved: saved, count: parts.size, error: error)
      summary = Language.text("Saved %{saved} of %{total}.") % { saved: saved, total: item.attachment.total }
      alert([summary, reason].compact.join(" "))
    end

    def fetch_attachment(item, part, playback: false)
      ensure_attachment(item)
      unless attachment_parts(item).include?(part)
        media_detail(:media_selection, :message_changed)
        raise Failure.new(:unavailable)
      end
      kind = MediaInfo::TYPES.include?(part.media.kind) ? part.media.kind.to_sym : :unknown
      file = media_download(kind, grouped: !part.token.nil?) do
        @hub.download(@chat, item, part: (part if part.token), playback: playback)
      end
      ensure_attachment(item)
      if part.media.bytes && file.size != part.media.bytes
        media_detail(:media_validate, :media_mismatch, reason: :size_mismatch, kind: kind)
        raise Failure.new(:media_mismatch)
      end
      media_detail(:media_validate, kind: kind)
      accepted = true
      file
    ensure
      file&.close unless accepted
    end

    def attachment_folder_id(directory)
      raise ArgumentError unless LocalExport.local_folder?(directory)
      stat = File.lstat(directory)
      raise ArgumentError unless stat.directory? && !stat.symlink?
      [stat.dev, stat.ino]
    end

    def save_attachment(item, part, directory, folder, name = nil, video: false)
      borrowed = reusable_playback_file(item, part)
      file = borrowed || fetch_attachment(item, part)
      media_phase(:media_validate, kind: :video) { VideoFile.checked_path(file) } if video
      target = name ? file.renamed(name) : file
      return unless target
      started = now
      media_detail(:media_save, :start, rename: !name.nil?, size_bucket: Diagnostics.size_bucket(target.size))
      path = @hub.diagnostics.track(:save_attachment) do
        raise IOError unless attachment_folder_id(directory) == folder
        if target.size > Document::MAX_BYTES
          save_large_attachment(target, directory)
        else
          target.save_in(directory)
        end
      end
      media_detail(:media_save, elapsed_ms: ((now - started) * 1000).round)
      path
    rescue Failure => e
      media_detail(:media_save, e.reason, error: e) if target
      raise
    ensure
      file&.close unless borrowed
    end

    def save_large_attachment(target, directory)
      log, context = @hub.diagnostics, Diagnostics.current
      DiagnosticTask.run(:save_file, title: Language.text("Saving the attachment. Press Escape to cancel."),
        cancellation_token: EltenAPI::Tasks::CancellationToken.new) do |progress, token|
        Thread.handle_interrupt(EltenAPI::Tasks::Cancelled => :never) do
          log.with_context(context) do
            media_phase(:task_worker, storage: :disk) { target.save_in(directory, token: token, progress: progress) }
          end
        end
      end
    rescue EltenAPI::Tasks::Cancelled
      raise Failure.new(:interrupted)
    rescue EltenAPI::Tasks::Busy
      raise Failure.new(:busy)
    end

    def attachment_directory
      get_file(Language.text("Save attachment to folder"), path: EltenPath.with_separator(Dirs.documents), save: true)
    end

    def ensure_attachment(item)
      current = selected_message
      unless !@closed && valid? && @hub.active == @key && file_attachment?(current) && current.id == item.id && current.time == item.time &&
          current.attachment == item.attachment && current.mine == item.mine
        media_detail(:media_selection, @closed ? :interrupted : :message_changed)
        raise Failure.new(:unavailable)
      end
    end
  end
end
