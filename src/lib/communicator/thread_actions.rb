require "uri"

module Communicator
  module MessageCopy
    private

    def copyable?(message)
      message && !message.deleted && !message.text.strip.empty?
    end

    def verified_copyable_message(message, chat: @chat)
      raise Failure.new(:unavailable) unless chat && copyable?(message)
      fresh = @hub.copyable_message(chat, message.id)
      unless fresh.id == message.id && fresh.text == message.text && yield
        raise Failure.new(:unavailable)
      end
      fresh
    end

    def copy_current_text(message, chat: @chat, &current)
      fresh = verified_copyable_message(message, chat: chat, &current)
      write_clipboard(fresh.text.gsub(/\r\n?|\n/, Communicator.posix? ? "\n" : "\r\n"))
    end

    def write_clipboard(text)
      Clipboard.text = text
    rescue ClipboardError
      raise Failure.new(:unavailable)
    end
  end

  module ThreadActions
    include FormChoices
    include MessageCopy
    include MessageLinks

    private

    def message_preview(body)
      text = Communicator.label(body, 5001)
      return text if text.length <= 5000
      text[0, 5000] + Language.text("… Open the message to read it in full.")
    end

    def thread_actions(menu, message)
      return if @messages.empty?
      if copyable?(message)
        menu.option(Language.text("Copy message text"), nil, "c") { operate(:message_copy, trigger: :menu_or_shortcut) { copy_message(message) } }
      end
      label = local_search? ? Language.text("Search local conversation history") : Language.text("Search loaded messages")
      menu.option(label, nil, "f") { operate(:message_search, trigger: :menu_or_shortcut) { search_messages } }
      menu.option(Language.text("Find by…"), nil, "F") { operate(:message_filter, trigger: :menu_or_shortcut) { filter_messages } }
      menu.option(Language.text("Go to the first unread message"), nil, "u") do
        operate(:message_jump, trigger: :menu_or_shortcut) do
          history = search_history
          first = history.find { |item| item.unread && !item.mine }
          update_history(Page.new(history, nil)) if first && !@by_id.key?(first.id)
          first ? jump_to(first.id) : alert(Language.text("No unread messages in the loaded history."))
        end
      end
      menu.option(Language.text("Go to the latest message")) { operate(:message_jump) { jump_to(@messages.last&.id) } }
      if @return_id && @by_id.key?(@return_id)
        menu.option(Language.text("Return to the previous position in the conversation")) { operate(:message_jump) { jump_to(@return_id) } }
      end
    end

    def media_menu(menu, message)
      return unless copyable?(message)
      youtube_menu(menu, message, youtube_links(message.text))
    end

    def youtube_menu(menu, message, links)
      return if links.empty?
      menu.option(Language.text("Play on YouTube")) do
        operate(:youtube) do |step|
          index = links.one? ? 0 : choose_index(links, header: Language.text("Select a YouTube video"))
          next media_stop(step, :media_selection, :cancelled) if index.negative?
          verify_media_message(message)
          play_youtube(message, links.fetch(index), step)
        end
      end
    end

    def current_media_message?(message)
      !@closed && Communicator.foreground? && @hub.active == @key && valid? &&
        same_content?(message, selected_message) && same_content?(message, @by_id[message.id])
    end

    def verify_media_message(message)
      raise Failure.new(:unavailable) unless current_media_message?(message)
      # Telegram and Beeper check the current copy permissions on demand.
      return unless @source.respond_to?(:copyable_message)
      verified_copyable_message(message) { current_media_message?(message) }
    end

    YOUTUBE_HOST = /\A(?:(?:www\.|m\.|music\.)?youtube(?:-nocookie)?\.com|(?:www\.)?youtu\.be)\z/i

    # The dedicated YouTube action only shares the selected video and start time.
    def youtube_links(text)
      message_links(text).filter_map do |url|
        next if url.bytesize > 4096
        uri = web_uri(url)
        youtube_video(uri) if uri.port == uri.default_port && YOUTUBE_HOST.match?(uri.host)
      rescue URI::Error, ArgumentError
        nil
      end.uniq
    end

    def youtube_video(uri)
      path = uri.path.delete_suffix("/")
      params = URI.decode_www_form(uri.query.to_s).to_h
      host = uri.host.downcase
      return if host.end_with?("youtube-nocookie.com") && !path.start_with?("/embed/")
      id = if host.end_with?("youtu.be")
        path.delete_prefix("/")
      elsif path == "/watch"
        params["v"]
      else
        path[%r{\A/(?:live|shorts|embed)/([^/]+)\z}, 1]
      end
      return unless id&.match?(/\A[A-Za-z0-9_-]{11}\z/)
      video = "https://www.youtube.com/watch?v=#{id}"
      start = params["t"] || params["start"] || uri.fragment.to_s.delete_prefix("t=")
      video << "&t=#{start}" if !start.empty? && start.match?(/\A(?:\d{1,6}h)?(?:\d{1,6}m)?(?:\d{1,6}s?)?\z/)
      video
    rescue URI::InvalidURIError, ArgumentError
      nil
    end

    def play_youtube(message, url, step = Diagnostics::Step.new)
      player = media_registry&.get_media(url)&.find { |media| media.respond_to?(:proceed) }
      return media_stop(step, :media_selection, :stale) unless current_media_message?(message)
      unless player
        media_stop(step, :media_recognise, :no_media)
        return alert(Language.text("Enable YouTube in Elten's Program centre."))
      end
      media_detail(:media_recognise, :ok)
      pause_voice
      player.proceed
    rescue StandardError, LoadError => e
      media_stop(step, player ? :media_open : :media_recognise, :open_failed, error: e)
      alert(Language.text("Could not open the video on YouTube."))
    end

    def jump_to(id)
      index = @timeline.message_index(id)
      raise Failure.new(:unavailable) unless index && valid?
      current = selected_message&.id
      @return_id = current if current && current != id
      pause_voice if current != id
      @form.index = @list
      @list.index = index
      follow_selection
      @form.focus
    end

    def local_search? = @source.is_a?(WhatsApp)

    def search_history
      return @messages unless @cursor && local_search?
      window = @messages
      older = @hub.stored_before(@chat, @cursor)
      raise Failure.new(:unavailable) unless valid? && window.equal?(@messages)
      (older.reject { |item| @by_id.key?(item.id) } + @messages).uniq(&:id)
    end

    def search_messages
      prompt = local_search? ? Language.text("Search local conversation history for text, a sender or a file name") :
        Language.text("Search loaded messages for text, a sender or a file name")
      query = input_text(prompt, text: @query.to_s.dup, select_all: true, escapable: true)
      return if query.nil? || query.strip.empty? || !valid?
      @query = query.strip
      phrase = @query.downcase
      window = @messages
      history = search_history
      matches = history.reverse_each.select do |item|
        item.text.downcase.include?(phrase) || sender(item).downcase.include?(phrase) ||
          attachment_parts(item).any? { |part| part.media.name.to_s.downcase.include?(phrase) }
      end
      choose_search_result(matches, history, window)
    end

    def filter_messages
      filters = [Language.text("Sender's name"), Language.text("Day"), Language.text("HTTP, HTTPS or www links"),
        Language.text("Voice messages"), Language.text("Attachments")]
      window = @messages
      history = search_history
      kinds = history.flat_map do |message|
        attachment_parts(message).filter_map { |part| part.media.kind if part.media.count == 1 }
      end.uniq - ["voice"]
      filters.concat(kinds.map { |kind| media_types.fetch(kind) })
      header = local_search? ? Language.text("Find in local conversation history") : Language.text("Find in loaded history")
      choice = choose_index(filters, header: header)
      return if choice.negative? || !valid?
      items = history.reverse
      matches = case choice
      when 0
        # A display name is not a user ID. Keep our messages separate even if
        # a participant's name is the same as the local label for ourselves.
        groups = items.group_by { |item| item.mine ? nil : sender(item) }
        names = groups.keys.map { |name| name ? Language.text("Name “%{name}”") % { name: name } : Language.text("My messages") }
        header = Language.text("Select a sender's name. Several people may have the same name.")
        filter_group(groups, names, header)
      when 1
        groups = items.group_by { |item| item.time.strftime("%d.%m.%Y") }
        filter_group(groups, groups.keys, Language.text("Select a day, most recent first"))
      when 2
        items.select { |item| !message_links(item.text).empty? }
      when 3
        items.select { |item| voice_message?(item) }
      when 4
        items.select { |item| item.attachment && !voice_message?(item) }
      else
        kind = kinds.fetch(choice - 5)
        items.select { |item| attachment_parts(item).any? { |part| part.media.kind == kind && part.media.count == 1 } }
      end
      choose_search_result(matches, history, window) if matches && valid?
    end

    def filter_group(groups, names, header)
      return [] if groups.empty?
      index = choose_index(names, header: header)
      groups.values.fetch(index) if index >= 0
    end

    def choose_search_result(matches, history, window)
      if matches.empty?
        return alert(local_search? ? Language.text("No matching messages found in the local conversation history.") :
          Language.text("No matching messages found in the loaded history."))
      end
      options = matches.map do |item|
        [sender(item), message_preview(body(item)), item.time.strftime("%d.%m.%Y, %H:%M")].join(". ")
      end
      index = choose_index(options, header: Language.text("Search results, latest message first"))
      return if index.negative?
      selected = matches.fetch(index)
      raise Failure.new(:unavailable) unless valid?
      if (current = @by_id[selected.id])
        raise Failure.new(:unavailable) unless same_content?(selected, current)
      else
        # Only expand the list when the user chooses an older result. Never
        # replace an updated thread with a snapshot from an open dialog.
        unless local_search? && @cursor && window.equal?(@messages)
          return alert(Language.text("The conversation history has changed. Search again."))
        end
        update_history(Page.new(history, nil))
      end
      jump_to(selected.id)
    end

    def copy_message(message)
      copy_current_text(message) do
        valid? && selected_message&.id == message.id && @by_id[message.id]&.text == message.text
      end
      alert(Language.text("Copied."))
    end
  end
end
