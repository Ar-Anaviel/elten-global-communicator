module Communicator
  module ThreadExtras
    private

    def extras_menu(menu, item)
      if item && !item.deleted
        title = bookmarked?(item) ? Language.text("Remove bookmark") : Language.text("Add bookmark for this session")
        menu.option(title) do
          operate(:message_bookmark) do
            raise Failure.new(:unavailable) unless @by_id[item.id]&.deleted == false
            value = !bookmarked?(item)
            @hub.inbox.bookmark(@key, item.id, value)
            refresh_rows(force: true)
            alert(value ? Language.text("Bookmark added.") : Language.text("Bookmark removed."))
          end
        end
        if item.reply_to && @by_id.key?(item.reply_to)
          menu.option(Language.text("Go to quoted message")) { operate(:message_jump) { jump_to(item.reply_to) } }
        end
        if @hub.direct?(@chat.account.network) && copyable?(item) && !item.attachment
          menu.option(Language.text("Insert text into a draft in another conversation")) { operate(:message_draft) { send_to_draft(item) } }
        end
      end
      if @hub.inbox.bookmarked?(@key)
        menu.option(Language.text("Bookmarks in loaded history")) { operate(:message_bookmark) { choose_bookmark } }
      end
    end

    def bookmarked?(item)
      @hub.inbox.bookmarked?(@key, item.id)
    end

    def choose_bookmark
      matches = @messages.reverse_each.select { |item| bookmarked?(item) }
      return alert(Language.text("No bookmarks in the loaded messages. Check earlier history.")) if matches.empty?
      options = matches.map do |item|
        [sender(item), Communicator.label(body(item), 260), item.time.strftime("%d.%m, %H:%M")].join(". ")
      end
      index = choose_index(options, header: Language.text("Bookmarks, latest message first"))
      jump_to(matches.fetch(index).id) if index >= 0
    end

    def send_to_draft(item)
      hidden = @hub.inbox.hidden.map(&:key)
      choices = @hub.inbox.chats.values.reject do |chat|
        chat.key == @key || !chat.writable? || hidden.include?(chat.key)
      end
      return alert(Language.text("No other conversations are available for sending messages.")) if choices.empty?
      labels = choices.map { |chat| @view.chat_name(chat) }
      index = choose_index(labels, header: Language.text("Select a conversation for the draft. The message will not be sent."))
      return if index < 0
      raise Failure.new(:unavailable) if labels.count(labels.fetch(index)) > 1
      target = choices.fetch(index)
      old = @hub.drafts[target.key].to_s
      text = (old.empty? ? item.text : old + "\n" + item.text).gsub(/\r\n?/, "\n")
      @hub.validate_message_text!(target, text)
      question = old.empty? ? Language.text("Create a draft? %{name}") : Language.text("Append the text to the draft? %{name}")
      return unless confirm(question % { name: labels.fetch(index) })
      ensure_target(item)
      current = @hub.copyable_message(@chat, item.id, forwarding: true)
      destination = @hub.inbox.chats[target.key]
      unless valid? && current.text == item.text && !current.attachment && current.id == item.id &&
          destination && destination.title == target.title && destination.account == target.account &&
          !destination.readonly && !@hub.inbox.hidden.include?(destination) && @hub.drafts[target.key].to_s == old
        raise Failure.new(:unavailable)
      end
      @hub.save_draft(target.key, text)
      alert(Language.text("Draft saved in the selected conversation."))
    end
  end
end
