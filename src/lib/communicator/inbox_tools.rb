module Communicator
  def self.shortcut_keys
    { modifier: EltenAPI::KeyboardScheme.modifier_name }
  end

  def self.composer_shortcuts
    Language.text("Enter or Shift+Enter inserts a new line. %{modifier}+Enter sends the message or saves the changes.") % shortcut_keys
  end

  def self.chat_visibility_option(menu, hidden: false, &action)
    label = hidden ? Language.text("Restore conversation in EGK") : Language.text("Hide conversation in EGK")
    menu.option(label, nil, "h", &action)
  end

  def self.hide_chat_tip
    Language.text("%{modifier}+H hides the conversation. The same shortcut restores it in the “Hidden conversations” list.") % shortcut_keys
  end

  def self.hide_chat_help
    Language.text("In the inbox, widget and message list, %{modifier}+H hides a conversation after confirmation. Choose “Hidden conversations” from the conversation list menu. On this list, %{modifier}+H restores the selected conversation. Escape closes the list.") % shortcut_keys
  end

  def self.add_file_tip
    Language.text("In the attachment list, %{modifier}+N opens the file picker when “Add a new file” is available.") % shortcut_keys
  end

  def self.message_list_tip
    Language.text("On a text message, Enter opens the full text, %{modifier}+C copies it and %{modifier}+I opens message information. %{modifier}+F searches by text, sender or file name. %{modifier}+Shift+F opens message filters.") % shortcut_keys
  end

  def self.voice_shortcuts(transcription: false, network: nil)
    keys = shortcut_keys.merge(option: EltenAPI::KeyboardScheme.current == :macos ? "Option" : "Alt")
    local = ThreadTranscription.supported?(network)
    enter = if transcription && network.nil?
      Language.text("Enter opens the voice message transcript in direct WhatsApp and Messenger conversations. In Telegram, it plays the voice message.")
    elsif transcription && local
      Language.text("Enter opens the voice message transcript.")
    else
      Language.text("Enter opens and plays the voice message.")
    end
    tips = [enter, Language.text("%{option}+Shift+N opens the voice message player.") % keys]
    if local
      tips << Language.text("%{modifier}+Shift+T or %{option}+Shift+T transcribes a voice message or audio file.") % keys
    elsif network.nil?
      tips << Language.text("In direct WhatsApp and Messenger conversations, %{modifier}+Shift+T or %{option}+Shift+T transcribes a voice message or audio file.") % keys
    end
    playback = Language.text("Space plays or pauses a voice message, an audio file or the soundtrack of a video. When the player is open, %{modifier}+I announces the current position and the length of the recording. Left and Right Arrow seek backwards and forwards. %{modifier} with Up or Down Arrow changes the playback speed. Shift with the same keys changes the pitch.") % shortcut_keys
    tips << Language.text("On a message with an attachment, Enter opens the message contents. Tab moves to the attachments. There, Enter opens the file options or the list of folders to save the file in.")
    tips.push(playback).join(" ")
  end

  module InboxTools
    private

    def account_label(account)
      network = NETWORKS.fetch(account.network)
      accounts = @inbox.account_filters.select { |a| a.network == account.network }
      index = accounts.index { |a| a.id == account.id }
      name = Communicator.label(index ? accounts[index].name : account.name)
      if index && ambiguous_choice?(accounts.map { |a| Communicator.label(a.name) }, index)
        return Language.text("%{network}, account number %{number}") % { network: network, number: index + 1 }
      end
      Language.text("%{network}, account %{name}") % { network: network, name: name }
    end

    def organise_chats
      generation = @hub.check_session
      chats = @inbox.visible
      if chats.empty?
        @hub.diagnostics.detail(:organise_selection, :no_selection, surface: :inbox, rows: 0)
        return
      end
      rows = InboxView.new(self, @host).entries
      list = ListBox.new(chats.map { |chat| rows.fetch(chat.key) }, keys: chats.map(&:key),
        index: chats.index { |chat| chat.key == @inbox.selection } || 0,
        header: Language.text("Select conversations with Space and use Tab to choose an action"),
        flags: ListBox::Flags::MultiSelection, quiet: true)
      list.extend(MessagePresentation)
      operations = {
        pin: Language.text("Pin selected conversations in Elten"), unpin: Language.text("Unpin selected conversations in Elten"),
        lists: Language.text("My conversation lists for this session")
      }
      form = nil
      action = nil
      buttons = operations.map do |option, label|
        button = Button.new(label)
        button.on(:press) do
          if list.selected.any?
            action = option
            form.resume
          else
            @hub.diagnostics.detail(:organise_selection, :no_selection, action: option,
              surface: :inbox, trigger: :button, selected: 0)
            alert(Language.text("Select at least one conversation."))
          end
        end
        button
      end
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([list, *buttons, cancel], quiet: true)
      form.cancel_button = cancel
      cancel.on(:press) { form.resume }
      form.wait
      unless action
        @hub.diagnostics.detail(:organise_selection, :cancelled, surface: :inbox)
        return
      end
      selected = chats.each_index.filter_map { |i| chats[i] if list.selected[i] }
      @hub.diagnostics.action(action, surface: :inbox, trigger: :button, rows: chats.size, selected: selected.size) do
        apply_organisation(action, selected, generation, chats[list.index])
      end
    end

    def apply_organisation(action, selected, generation, position)
      raise Failure.new(:unavailable) unless generation == @hub.check_session
      current = @inbox.visible.to_h { |chat| [chat.key, chat] }
      targets = selected.map do |chat|
        fresh = current[chat.key]
        unless fresh && fresh.account == chat.account && fresh.title == chat.title
          raise Failure.new(:unavailable)
        end
        fresh
      end
      return choose_chat_list(targets, generation) if action == :lists
      targets.each { |chat| @inbox.pin(chat.key, action == :pin) }
      @inbox.selection = position.key
      alert(Language.text("Applied in Elten for this session. Selected conversations. %{count}") % { count: targets.size })
    end

    def shortcuts
      keys = Communicator.shortcut_keys
      display_text([
        Language.text("In the inbox and the widget, press Enter or Right Arrow to open the selected conversation."),
        Communicator.hide_chat_help,
        Language.text("In the inbox and widget, %{modifier}+N starts a new conversation, %{modifier}+F searches conversations, %{modifier}+Shift+F filters conversations and %{modifier}+W marks the selected conversation as read.") % keys,
        Language.text("%{modifier}+Shift+W marks conversations in the inbox as read after confirmation. In a conversation, %{modifier}+W marks messages up to and including the selected message as read. %{modifier}+U moves to the first unread message loaded and %{modifier}+Shift+R immediately starts recording a voice message. To select an existing file, use the “Voice message” button.") % keys,
        Language.text("In the inbox and widget, %{modifier}+O opens the reply field. In the message list, it replies to the selected message.") % keys,
        Communicator.message_list_tip,
        Language.text("With a direct WhatsApp connection, searches and filters cover the entire local conversation history. In other modules, they cover the messages already loaded."),
        Language.text("In “Select messages”, press Space to select or deselect a message. Press Tab for the forwarding and deletion buttons, or Delete to delete selected messages after confirmation."),
        Language.text("%{modifier}+E opens your own message for editing. Escape cancels editing.") % keys,
        Language.text("%{modifier}+K lets you choose a reaction. %{modifier}+Shift+K shows who reacted.") % keys,
        Communicator.voice_shortcuts(transcription: @hub.transcription["enter"]),
        Language.text("During an EGK call, %{modifier}+Shift+M toggles the microphone. In the participant list, %{modifier}+M mutes or unmutes a participant. %{modifier}+U adjusts the volume. Outside the text entry field, %{modifier}+I announces the call status and duration.") % keys,
        Language.text("On a message with an available attachment, Tab moves to the list of files. Enter lets you save the selected file."),
        Communicator.add_file_tip,
        Communicator.composer_shortcuts,
        Language.text("%{modifier}+R refreshes the current list. Other commands are available in the context menu. Tab moves to the next field and Escape closes the current view.") % keys
      ].join("\r\n"), header: Language.text("Keyboard shortcuts"))
    end
  end
end
