module Communicator
  # Create Elten's speech and braille representation only for the row being
  # read. Do not send private text to indexed speech (logged by some readers).
  module MessagePresentation
    attr_accessor :message_rows, :announce_unread, :voice_prompt

    def option_plain_text(id = index, base = nil)
      (base || options[id]).to_s
    end

    def option_speech_text(id = index, base = nil)
      row = message_rows&.message(id)
      base = voice_prompt.call(row) || base if row&.voice_seconds && voice_prompt
      seq = message_sequence(id, row, base)
      if row && announce_unread && row.unread && !row.mine && Configuration.soundthemeactivation == true
        seq = EltenAPI::SpeechSequence.new(Language.text("New. "), seq)
      end
      super(id, seq)
    end

    def option_braille_text(id = index, base = nil)
      super(id, message_sequence(id, message_rows&.message(id), base))
    end

    def lspeak(value)
      if value.is_a?(EltenAPI::SpeechSequence)
        # All our sounds are immediate. Preserve Elten's positional cues
        # without sending message contents through the index callback pipe.
        value.start(lpos)
        value = value.text
      end
      super(value)
    end

    private

    def message_sequence(id, row, base)
      text = base || options[id]
      return text unless row || (text.is_a?(String) && text.include?("&"))
      parts = []
      if row && MediaLabels.voice_message?(row)
        parts << EltenAPI::SpeechCommands::SoundCommand.new("file_audio", "", "", immediate: true)
      elsif row&.attachment
        # The visible text already includes the kind and name of the file.
        parts << EltenAPI::SpeechCommands::SoundCommand.new("listbox_itemattachment", "", "⣏⣹ ", immediate: true)
      end
      EltenAPI::SpeechSequence.new(*parts, text)
    end
  end

  class ThreadView
    include ThreadReadTimer
    include ThreadActions
    include ThreadBatch
    include MessageActions
    include MessageAuthors
    include MessageTimes
    include ThreadExtras
    include ThreadForwarding
    include ThreadSelection
    include MediaLabels
    include DocumentSending
    include ThreadMedia
    include ThreadAttachments
    include ThreadVideo
    include ThreadVoice
    include ThreadTranscription
    include ThreadSchedule

    def initialize(hub, view, chat)
      @hub, @view, @chat = hub, view, chat
      @key = chat.key
      @source = @hub.thread_source(@key)
      @draft_revision = @hub.draft_revision(@key.first)
      @version = @hub.generation
      @name = @view.chat_name(chat)
      @timeline = CallTimeline.new(@hub, chat)
    end

    def run(reply: false, after_send: false, focus_id: nil, open_context: nil)
      @closed = false
      @session_revision = @hub.session_revision
      @hub.active = @key
      @hub.diagnostics.with_context(open_context || Diagnostics.current) do
        load_page(quiet: after_send, opening: true)
      end
      @timeline.refresh(@messages, force: true)
      @focus_index = @timeline.message_index(focus_id) if focus_id
      alert(Language.text("This message is outside the loaded history.")) if focus_id && !@focus_index
      form = build_form
      form.index = @edit if reply && @edit
      restore_recording
      Communicator.foreground? ? form.wait : form.wait_without_announcement
    ensure
      @edit&.flush_edits
      stop_read_timer(:thread_closed) if @watched&.since
      @closed = true
      @pending_video_error = nil
      close_link_check
      @bindings&.close
      prune_transcripts
      @transcripts = @transcript_consent = nil
      @voice_button.open_action = nil if @voice_button
      @recording&.close
      close_voice
      @hub.tick if @reading&.any?
      if @edit && (valid? || (same_session? && @hub.inbox.interrupted?(@chat)))
        @hub.save_draft(@key, @edit.text)
      elsif @edit
        @hub.save_interrupted_draft(@chat, @edit.text, revision: @draft_revision, session: @session_revision)
      end
      @hub.active = nil if @hub.active == @key
    end

    private

    def leave_thread(reason = :thread_closed)
      # Elten runs the form's timers once more after handling Escape.
      stop_read_timer(reason) if @watched&.since
      @closed = true
      @form.resume
    end

    def same_session?
      version = @hub.check_session
      return false unless @source && @source.equal?(@hub.thread_source(@key))
      if @version != version
        return false unless @hub.active == @key
        @reading.clear
        @version = version
      end
      true
    end

    def valid?
      return false unless same_session?
      current = @hub.inbox.chats[@key]
      return false unless @chat.same_thread?(current)
      if current.title != @chat.title
        @name = @view.chat_name(current)
        @list.header = @name if @list
      end
      access_changed = @chat.writable? != current.writable?
      @chat = current
      refresh_composer if access_changed
      true
    end

    def empty_history
      @source.empty_history(@chat) if @messages.empty? && @source.is_a?(WhatsApp)
    end

    def empty_label
      return Language.text("No messages") unless @view.whatsapp?(@chat)
      history = empty_history
      reason = if @chat.unread.positive?
        history&.reminder ? Language.text("This conversation is marked as unread. No local history is available.") :
          Language.text("WhatsApp reports unread messages. EGK does not have their contents.")
      elsif history&.can_request || @hub.whatsapp_recovery == "partial"
        Language.text("No local history is available.")
      else
        return Language.text("No messages")
      end
      hint = if history&.can_recover_unread
        Language.text("Select “Retrieve the unread message from the phone” from the menu.")
      elsif history && !history.can_request
        Language.text("Check the conversation on your phone.")
      else
        Language.text("Select “Retrieve earlier messages from the phone” from the menu.")
      end
      if history&.read_token && @chat.unread.positive?
        hint += " " + Language.text("Press %{modifier}+W in the conversation list to mark the conversation as read.") % Communicator.shortcut_keys
      end
      "#{reason} #{hint}"
    end

    def build_form
      index = @focus_index || @timeline.newest_index
      @history_keys = history_keys
      @list = ListBox.new(history_labels, keys: @history_keys, header: @name,
        index: index, empty_label: empty_label, quiet: true)
      @list.extend(MessagePresentation)
      @list.message_rows = @timeline
      @list.announce_unread = !@hub.unread_sound?
      if @view.whatsapp?(@chat) || @view.messenger?(@chat)
        @list.add_tip(Language.text("Press Enter or Right Arrow on a call invitation to be asked whether to join. Details are available in the menu."))
      end
      @unread_status = ListBox.item_status(@hub.unread_sound? ? "listbox_itemnew" : nil, Language.text("New."), Language.text("New"))
      @reading = {}
      update_unread_states
      @list.add_tip(Communicator.message_list_tip)
      if @chat.group && @hub.whatsapp_groups?(@chat)
        @list.add_tip(Language.text("To mention someone, choose “Group members and settings” from the menu, open the member list and select a participant."))
      end
      @list.add_tip(Language.text("%{modifier}+U moves to the first unread message. %{modifier}+W marks messages up to and including the selected message as read. %{modifier}+R refreshes the list.") % Communicator.shortcut_keys)
      bind_voice
      @list.add_tip(Communicator.hide_chat_tip)
      bind_transcription if @hub.direct_network(@chat)
      @list.on(:focus) { follow_selection(:focus) unless @updating_rows }
      @list.on(:move) do
        next if @updating_rows
        pause_voice(:message_changed)
        follow_selection(:move)
      end
      @list.on(:blur) do
        pause_voice(:focus_lost) unless @detail_message
        trace_read_timer(@watched, :list_blur, :pending) if @watched&.since
      end
      @list.on(:expand) { show_older if older_selected? }
      @list.on(:select) do
        if older_selected?
          show_older
        elsif (call = selected_call)
          open_call(call, :join)
        elsif (message = selected_message) && valid?
          @hub.diagnostics.action(:message_select, network: @chat.account.network, surface: :messages,
            trigger: :enter, mine: message.mine, expected_unread: @chat.unread) do
            read_selected(message, trigger: :enter)
            show_message(message)
          end
        else
          @hub.diagnostics.detail(:selection, message ? :stale : :no_selection, network: @chat.account.network,
            surface: :messages, trigger: :enter)
        end
      end
      fields = [@list]
      if @chat.writable?
        @list.add_tip(Language.text("%{modifier}+O replies to the selected message.") % Communicator.shortcut_keys)
        @edit = Composer.new(editor_header, type: EditBox::Flags::MultiLine, text: @hub.drafts.fetch(@key, "").dup,
          detect_text_links: false)
        @previous_text = @edit.text.dup if @view.telegram?(@chat) || @view.whatsapp?(@chat)
        @edit.on(:select) { operate { submit_from_editor(:shortcut) } unless @recording || @opening_recorder }
        @edit.add_tip(Language.text("Choose “Schedule message” from the menu to send this text later. Manage messages and online alerts under “Scheduled messages”."))
        @edit.message_options = ->(menu) { schedule_options(menu, @chat) }
        @submit = Button.new(submit_label)
        @edit.trace_draft(@hub.diagnostics, @chat.account.network) do
          # Only crossing the empty/non-empty boundary changes the tab order.
          if @form && !@recording && @voice_button && @form.fields.include?(@voice_button) &&
              @form.fields.include?(@submit) == @edit.text_len.zero?
            refresh_composer
          end
        end
        @submit.on(:press) { operate { submit_message } }
        fields << @edit
        place_composer_buttons(fields)
        @remove_quote = Button.new(Language.text("Remove quoted message"))
        @remove_quote.on(:press) do
          operate do
            @form.index = @recording ? @voice_button : @edit
            set_reply_target(nil)
            @form.focus
          end
        end
      end
      close = Button.new(Language.text("Back to conversations"))
      fields << close
      @form = Form.new(fields, quiet: true)
      bind_record_shortcut
      @list.bind_context { |menu| message_menu(menu) }
      @form.cancel_button = close
      close.on(:press) do
        if @detail_message
          restore_message_list
          unless @form.fields[@form.index].equal?(@list)
            @form.index = @list
            @form.focus
          end
        elsif !@recording || confirm(Language.text("Discard the unsent recording and return to the conversation list?"))
          leave_thread
        end
      end
      update_message_controls
      @bindings = EltenAPI::Controls::FormBindings.new
      @bindings.timer(@form, 0.25, repeat: true) do
        next if @closed
        @hub.tick
        if !valid?
          retain_recording
          next leave_thread(:thread_invalidated)
        end
        refresh_thread
        reaction = @hub.take_reaction_announcement(@key)
        announce_update(reaction, @hub.reaction_kind(@chat)) if reaction
        check_voice
        check_typing if @view.telegram?(@chat) || @view.whatsapp?(@chat)
      end
      @bindings.timer(@form, 0, repeat: true) { check_read_time unless @closed }
      @form
    end

    def history_keys
      @cursor ? @timeline.keys + [:older] : @timeline.keys
    end

    def history_labels
      rows = @timeline.labels(labels)
      rows << Language.text("Show older") if @cursor
      rows
    end

    def older_selected?
      !@selection_lost && @cursor && @history_keys[@list.index] == :older
    end

    def show_older
      operate do
        next unless @cursor
        follow_older_row = older_selected?
        previous = @by_id
        load_page(@cursor)
        next unless follow_older_row
        # Land on the nearest unseen message in either display order.
        added = @messages.reverse_each.find { |item| !previous.key?(item.id) }
        if added
          jump_to(added.id)
        elsif !@cursor
          alert(Language.text("No earlier messages."))
        end
      end
    end

    def message_menu(menu)
      message = selected_message
      chat = @hub.inbox.chats[@key]
      return unless chat && valid?
      if (call = selected_call) && !@recording
        if call.incoming?
          @view.thread_call_options(call).each do |action, label|
            menu.option(label) { open_call(call, action) }
          end
        end
        menu.option(Language.text("Call information")) { open_call(call) }
      end
      if message
        if can_reply_to?(message)
          menu.option(Language.text("Reply"), nil, "o") do
            operate(:message_reply, trigger: :menu_or_shortcut) do
              raise Failure.new(:unsupported) unless can_reply_to?(message)
              raise Failure.new(:unavailable) unless @by_id.key?(message.id)
              read_selected(message, trigger: :menu_or_shortcut) if message.unread && !message.mine
              set_reply_target(message.id)
              @form.index = @recording ? @voice_button : @edit
              @form.focus
            end
          end
        end
        if @form.fields[@form.index].equal?(@list) && chat.unread.positive? && read_range(message).first
          menu.option(Language.text("Mark messages up to and including this one as read"), nil, "w") do
            operate do
              next unless !@closed && @hub.active == @key && @form.fields[@form.index].equal?(@list)
              next unless same_content?(message, selected_message)
              read_selected(message, trigger: :menu_or_shortcut)
            end
          end
        end
        selection_menu(menu, message)
        menu.option(Language.text("Message information"), nil, "i") { operate(:message_info, trigger: :menu_or_shortcut) { show_info(message) } } unless message.deleted
        media_menu(menu, message)
        attachment_menu(menu, message)
        message_actions(menu, message)
        if message.reply_to
          menu.option(Language.text("Show original message")) do
            operate do
              original = @by_id[message.reply_to] || @hub.message_info(@chat, message.reply_to).message
              display_text(message_text(original), header: sender(original))
            end
          end
        end
      end
      voice_menu(menu, message)
      transcription_menu(menu, message)
      poll_menu(menu, chat) if @edit && chat.writable? && !@reply_to
      schedule_options(menu, chat)
      extras_menu(menu, message)
      call_menu(menu, chat) unless @recording || call&.incoming?
      thread_actions(menu, message)
      if empty_history&.can_recover_unread && chat.group && chat.unread.positive?
        menu.option(Language.text("Retrieve the unread message from the phone")) { operate(:recover_unread) { |step| recover_unread(step) } }
      end
      if @cursor
        menu.option(Language.text("Load earlier messages")) { show_older }
      elsif @view.whatsapp?(chat) && empty_history&.can_request != false
        menu.option(Language.text("Retrieve earlier messages from the phone")) { operate(:older) { |step| request_older(step) } }
      end
      menu.option(Language.text("Refresh messages"), nil, "r") { operate(:refresh, trigger: :menu_or_shortcut) { load_page(keep_position: true) } }
      menu.option(Language.text("Conversation information")) { operate { @view.chat_details(@chat) } }
      if chat.group && !@recording && @hub.whatsapp_groups?(chat)
        menu.option(Language.text("Group members and settings")) do
          operate do
            result = action(:group_members, chat)
            load_page(quiet: true) if valid? && result == :mention
          end
        end
      end
      @view.mute_options(chat).each do |key, label|
        menu.option(label) { operate { action(key, chat) } }
      end
      Communicator.chat_visibility_option(menu) do
        next if @closed || @hub.active != @key || !@form.fields[@form.index].equal?(@list)
        operate do
          if @recording
            alert(Language.text("Send or discard the recording before hiding this conversation."))
          elsif action(:remove, chat)
            leave_thread(:hidden_chat)
          end
        end
      end
    end

    def call_menu(menu, chat)
      @view.live_call_options(chat).each do |action, label|
        menu.option(label) do
          operate do
            if chat.group_call_ref != @chat.group_call_ref
              raise Failure.new(chat.group_call_ref && @view.whatsapp?(chat) ? :join_unavailable : :group_changed)
            end
            with_call_view { @view.start_call(chat, action) }
          end
        end
      end
    end

    def action(name, chat)
      @view.chat_action(ChatCommand.new(name, chat, @version), surface: :messages,
        trigger: name == :remove ? :menu_or_shortcut : :menu)
    end

    def open_call(call, action = nil)
      return if @recording || !Communicator.foreground?
      operate do
        next unless selected_call&.key == call.key && @hub.calls.find(call.key).equal?(call)
        with_call_view { @view.show_thread_call(@chat, call, action) }
      end
    end

    def with_call_view
      pause_voice
      yield
      # The call form has its own history. Re-registering the thread's old
      # messages here would discard the live page collected during the call.
      refresh_thread if valid?
    end

    def refresh_thread
      page = @hub.take_live_page(@key)
      update_history(page) if page
      return unless Communicator.foreground?
      refresh_rows(force: @labels_day != Date.today)
      refresh_selection_controls if @selection_deferred
      refresh_linked_media
    end

    def confirm_history_request(step, prompt)
      accepted = confirm(prompt)
      step.result = :declined unless accepted
      @hub.diagnostics.detail(:read_decision, accepted ? :confirmed : :declined)
      accepted
    end

    def recover_unread(step = Diagnostics::Step.new)
      return unless confirm_history_request(step, Language.text("Ask your phone for the unread message from this group?"))
      raise Failure.new(:unavailable) unless valid? && empty_history&.can_recover_unread
      @hub.recover_unread(@chat)
      raise Failure.new(:unavailable) unless valid?
      load_page(quiet: true)
      @protected_read_id = selected_message&.id
      @protected_read_reason = :recovered_selection
      stop_read_timer(:recovered_selection) if @protected_read_id
      step.result = :unconfirmed if @messages.empty?
      alert(@messages.empty? ? empty_label : Language.text("Message retrieved from phone."))
    rescue Failure => e
      step.result = e.reason
      case e.reason
      when :unavailable then alert(Language.text("This message can no longer be retrieved. Refresh the conversation."))
      when :media_mismatch then alert(Language.text("Could not confirm that the phone returned the correct message."))
      else raise
      end
    end

    def request_older(step = Diagnostics::Step.new)
      return unless confirm_history_request(step, Language.text("Ask your phone for earlier messages in this conversation?"))
      raise Failure.new(:unavailable) unless valid?
      @hub.request_older(@chat)
      @requested_before = @messages.first&.time || @chat.time
      step.result = :queued
      alert(Language.text("Request sent to phone."))
    rescue Failure => e
      raise unless e.reason == :unavailable && valid?
      step.result = e.reason
      alert(Language.text("History unavailable. Try again when a new message arrives."))
    end

    def message_text(message)
      lines = [reference(message.reply_to), body(message), action_label(message), message_stamp(message)]
      lines.compact.join("\r\n")
    end

    def show_message(message)
      text = message_text(message)
      if message.voice_seconds && @hub.direct_network(@chat)
        return operate(:transcript, trigger: :enter) { |step| request_transcript(message, step: step) } if enter_transcribes?
        return operate { show_voice_message(message, text, trigger: :enter) }
      end
      if file_attachment?(message)
        return media_action(:attachment_preview, surface: :messages, trigger: :enter, kind: :text) do
          trace_video_text_selection(message)
          show_message_text(message, text)
        end
      end
      show_message_text(message, text)
    end

    def trace_video_text_selection(message)
      parts = attachment_parts(message)
      playable = parts.find { |part| VideoFile.available?(part) }
      video = playable || parts.find { |part| VideoFile.native?(part.media) || VideoFile.document?(part.media) }
      return unless video
      animation = video.media.kind == "animation"
      reason = if VideoFile.document?(video.media) then :document
      elsif !playable then :unavailable
      elsif message.attachment.is_a?(MediaGroup) then :grouped
      elsif animation || message.text.to_s.strip.empty? then :media_kind
      else :caption
      end
      media_detail(:media_selection, :skipped, kind: animation ? :animation : :video, reason: reason,
        action: :video, surface: :messages, trigger: :enter)
    end

    def show_message_text(message, text, transcript: false)
      return unless same_content?(message, selected_message)
      # As in Elten's inbox, only the history control changes. Tab still
      # reaches the same attachments, draft and send controls.
      heading = transcript ? Language.text("Transcript. %{sender}") % { sender: sender(message) } : sender(message)
      field = EditBox.new(heading, type: EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly, text: text, detect_text_links: !transcript)
      bind_video_detail(field, message) unless transcript
      @detail_message = message
      @form.cancel_button.label = Language.text("Back to message list")
      @form.replace_fields([field, *@form.fields.drop(1)])
    end

    def restore_message_list
      close_voice if @voice && @form.fields.first.equal?(@voice)
      @detail_message = nil
      @form.cancel_button.label = Language.text("Back to conversations")
      @form.replace_fields([@list, *@form.fields.drop(1)])
    end

    def reference(id)
      return unless id
      original = @by_id[id]
      return Language.text("Reply to a message outside the loaded history.") unless original
      Language.text("In reply to %{name}, “%{text}”.") %
        { name: sender(original), text: Communicator.label(body(original), 95) }
    end

    def editor_header
      @reply_to ? Language.text("Reply", :noun) : Language.text("Message")
    end

    def set_reply_target(id)
      @hub.diagnostics.detail(:draft_state, :changed, network: @chat.account.network, reason: :reply_changed,
        reply_to: !!id, has_draft: !@edit.text.empty?)
      @reply_to = id
      @edit.header = editor_header
      refresh_rows(force: true)
      fields = @form.fields - [@remove_quote]
      place_composer_buttons(fields)
      fields.insert(-2, @remove_quote) if id
      @form.replace_fields(fields)
    end

    def show_info(message)
      info = @hub.message_info(@chat, message.id)
      current = info.message
      lines = [Language.text("Message from %{name}.") % { name: sender(current) }, reference(current.reply_to)]
      lines << attachment_label(current, details: true) if current.attachment || current.voice_seconds
      lines << action_label(current)
      lines << info.group_call_info if info.respond_to?(:group_call_info)
      if current.mine
        lines.concat(receipt_lines(info))
      else
        time = message_time(current.time)
        lines << (time ? Language.text("Sent %{time}") % { time: time } : Language.text("Message received."))
      end
      display_text(lines.compact.join("\r\n"), header: Language.text("Message information"))
    end

    def operate(event = nil, trigger: :menu, surface: :messages)
      unless valid?
        @hub.diagnostics.detail(:message_check, :stale, network: @chat.account.network, surface: surface, action: event)
        raise Failure.new(:unavailable)
      end
      if event
        @hub.diagnostics.action(event, network: @chat.account.network, surface: surface, trigger: trigger) { |step| yield step }
      else
        yield
      end
    rescue MessageLimits::TooLong => e
      alert(e.hint)
    rescue AlbumFailure => e
      alert(Language.text("Sending confirmed for %{done} of %{total} files in the album. Check the conversation before sending again.") %
        { done: e.completed, total: e.total })
    rescue Failure => e
      alert(@view.error_text(e.reason))
    ensure
      if !@closed && @watched && @form.fields[@form.index].equal?(@list)
        watch_message(:operation_return, action: event)
      end
    end

    def submit_from_editor(trigger)
      @edit.with_draft_trace do
        @hub.diagnostics.action(:message_send, network: @chat.account.network, trigger: trigger, surface: :composer) do |step|
          send_reply(step)
        end
      end
    end

    def send_reply(step)
      text = @edit.message_text
      @hub.diagnostics.detail(:message_submit, text.strip.empty? ? :skipped : :ready,
        network: @chat.account.network, empty: text.strip.empty?, reply_to: !!@reply_to)
      if text.strip.empty?
        step.result = :skipped
        return alert(Language.text("Enter a message."))
      end
      raise Failure.new(:unavailable) unless valid?
      begin
        sent_id = @hub.send_text(@chat, text, reply_to: @reply_to)
      rescue Failure => e
        @hub.diagnostics.detail(:message_submit, e.reason, network: @chat.account.network, error: e,
          phase: :finish, reply_to: !!@reply_to, has_draft: !@edit.text.empty?)
        raise unless @reply_to && e.reason == :unavailable
        step.result = e.reason
        return alert(Language.text("Could not send the reply. Check the conversation and the quoted message. Your text remains in the edit box."))
      end
      set_reply_target(nil) if @reply_to
      @edit.reset_after_send
      refresh_composer
      @form.index = @edit unless @form.fields[@form.index].equal?(@edit)
      show_sent(sent_id)
    end

    def show_sent(sent_id = nil)
      log = @hub.diagnostics
      network = @chat.account.network
      log.detail(:send_display, :start, network: network, boundary: sent_id.is_a?(String))
      restore_message_list if @detail_message
      load_page(quiet: true) if @hub.direct_network(@chat)
      if sent_id.is_a?(String)
        visible = @by_id[sent_id]&.mine
        @hub.diagnostics.record(:ms_visible, visible ? :ok : :empty)
        log.detail(:send_display, visible ? :ok : :pending, network: network, visible: !!visible, accepted: true)
        return alert(Language.text("Sent. Waiting for synchronisation.")) unless visible
      else
        log.detail(:send_display, :completed, network: network, accepted: true, boundary: false)
      end
      alert(Language.text("Sent."))
    rescue Failure => e
      log.detail(:send_display, :sync_failed, network: network, accepted: true, error: e)
      @hub.diagnostics.record(:ms_visible, :error) if sent_id.is_a?(String)
      alert(Language.text("Sent. Could not refresh the conversation."))
    end

    def update_unread_states
      @timeline.rows.each_with_index do |row, index|
        @list.set_item_state(index, @unread_status, row.is_a?(Message) && row.unread && !row.mine)
      end
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def announce_update(text, kind)
      return unless Communicator.foreground? && !MessageNotices.quiet?(kind) && @hub.notify_chat?(@chat, kind)
      sound = @hub.sounds.notification(@chat.account.network, group: @chat.group, kind: kind)
      play_sound(sound) if sound
      return if @hub.thread_updates == "none"
      return if @hub.thread_updates == "messages" && %w[typing reaction group_reaction].include?(kind)
      notify(text)
    end

    def check_typing
      typing = @hub.typing?(@chat)
      recording = @hub.recording_voice?(@chat)
      if !!typing != !!@typing || !!recording != !!@recording_voice
        @hub.diagnostics.detail(:typing_state, :changed, network: @chat.account.network, incoming: true, active: !!(typing || recording))
        if recording && !@recording_voice
          announce_update(Language.text("Someone is recording a voice message."), "typing")
        elsif typing && !@typing
          announce_update(Language.text("Someone is typing."), "typing")
        end
      end
      @typing, @recording_voice = typing, recording
      if @last_typing && @view.whatsapp?(@chat) && (!@form.fields[@form.index].equal?(@edit) ||
          @edit.text.empty? || now - @last_change >= 5)
        @edit.with_draft_trace { @last_typing = nil if @hub.typing(@chat, cancel: true) }
      end
      return unless @edit && @edit.text != @previous_text
      @previous_text = @edit.text.dup
      return if @previous_text.empty? || !@form.fields[@form.index].equal?(@edit)
      @last_change = now
      return if @last_typing && now - @last_typing < 4
      @edit.with_draft_trace { @last_typing = now if @hub.typing(@chat) }
    end

    def read_selected(message, trigger: :timer)
      return stop_read_timer(:inactive_window, trigger: trigger) unless Communicator.foreground?
      auto = trigger == :timer
      elapsed = stop_read_timer(auto ? :threshold : :explicit_read, auto ? :completed : :superseded, trigger: trigger)
      @watched = ReadWatch.new(message.id)
      index = @messages.index { |entry| entry.id == message.id }
      unless index && same_content?(message, @messages[index])
        return @hub.diagnostics.detail(:read_check, :message_changed, network: @chat.account.network, trigger: trigger)
      end
      target, prefix = read_range(message, index)
      result, reason = if target
        @reading[target.id] ? [:already_pending, :read_pending] : [:ready, nil]
      elsif @chat.reminder
        [:skipped, :reminder]
      elsif @chat.unread.zero?
        [:no_unread, :already_read]
      else
        [index == @messages.length - 1 ? :no_target : :skipped, :no_target]
      end
      @hub.diagnostics.detail(:read_check, result, network: @chat.account.network, trigger: trigger, reason: reason,
        expected_unread: @chat.unread, through: prefix.size, reminder: @chat.reminder, mine: message.mine,
        cursor: !!@cursor, elapsed_ms: elapsed, unread: message.unread)
      return unless result == :ready
      @reading[target.id] = true
      @hub.visit_message(@chat, target, through: prefix.map(&:id), trigger: trigger) do |success|
        @reading.delete(target.id)
        if @closed || !valid?
          @hub.diagnostics.detail(:read_display, :skipped, network: @chat.account.network, accepted: !!success,
            reason: @closed ? :thread_closed : :thread_invalidated)
          next
        end
        unless success
          @hub.diagnostics.detail(:read_display, :unconfirmed, network: @chat.account.network, active: Communicator.foreground?)
          alert(Language.text("Could not mark the message as read.")) if Communicator.foreground?
          next
        end
        apply_receipt(target, prefix)
        if success == :sync_failed
          @hub.diagnostics.detail(:read_display, :sync_failed, network: @chat.account.network, active: Communicator.foreground?)
          alert(Language.text("Could not synchronise the read status.")) if Communicator.foreground?
        end
      end
    rescue Failure => e
      @reading.delete(target.id) if target
      @hub.diagnostics.detail(:read_display, e.reason, network: @chat.account.network, error: e)
      alert(@view.error_text(e.reason)) if Communicator.foreground?
    end

    def read_range(message, index = @messages.index { |entry| entry.id == message.id })
      return [nil, []] unless index
      prefix = @messages.take(index + 1).select { |entry| !entry.mine && entry.unread }
      [read_target(message, prefix, index), prefix]
    end

    def read_target(message, prefix, index)
      return if message.deleted
      # Use the actual boundary in the two bridges. TDLib and Beeper normally
      # receive the most recent incoming message covered by the selection.
      direct = @source.is_a?(WhatsApp) || @source.is_a?(Messenger)
      return direct ? message : prefix.last unless prefix.empty?
      return unless @chat.unread.positive? && !@chat.reminder
      # The unread count can include messages not present on this page.
      last = index == @messages.length - 1
      return message if direct && ((@cursor && @chat.unread > @messages.count(&:unread)) || (last && @chat.preview == message.id))
      return unless last && message.mine && @chat.last_mine
      message if direct || @source.is_a?(Telegram)
    end

    def apply_receipt(target, prefix)
      page = @hub.take_live_page(@key)
      update_history(page) if page
      unless same_content?(target, @by_id[target.id])
        return @hub.diagnostics.detail(:read_display, :message_changed, network: @chat.account.network, reason: :target_changed)
      end
      seen = prefix.to_h { |entry| [entry.id, entry] }
      marked = 0
      @messages.each_with_index do |entry, position|
        previous = seen[entry.id]
        next unless previous && entry.unread && same_content?(previous, entry)
        @messages[position] = @by_id[entry.id] = entry.with(unread: false)
        marked += 1
      end
      refresh_rows(force: true)
      @hub.watch_history(@chat, @messages, @cursor)
      @hub.diagnostics.detail(:read_display, :ok, network: @chat.account.network, marked: marked, through: prefix.size,
        actual_unread: @hub.inbox.chats[@key]&.unread)
    end

    def update_history(page, local_deletion: false)
      items = Page.retain_deletions(page.items, @by_id)
      @hub.watch_history(@chat, items, page.cursor)
      old_cursor = @cursor
      @cursor = page.cursor
      before = @requested_before
      if items == @messages
        clear_removed_content({}, page.removed_ids) unless local_deletion || page.removed_ids.empty?
        refresh_rows(force: true) if !!old_cursor != !!@cursor
        if before && @cursor
          @requested_before = nil
          alert(Language.text("Earlier messages are available at the end of the list.")) if Communicator.foreground?
        end
        return
      end
      last = @messages.last
      fresh = items.reverse_each.find do |item|
        !item.mine && !@by_id.key?(item.id) && (!last || item.time >= last.time) &&
          (!before || item.time > before)
      end
      older = before && items.first && items.first.time < before
      @requested_before = nil if older || @cursor
      previous = @by_id
      @messages = items
      @by_id = @messages.to_h { |item| [item.id, item] }
      clear_removed_content(previous, page.removed_ids) unless local_deletion
      refresh_rows(force: true)
      refresh_read_timer(previous, :history_arrived)
      if fresh&.unread && !@hub.notified_in_background?(fresh.id) && (!@chat.muted || @chat.preview == fresh.id)
        announce_update(@hub.message_announcement(@chat, fresh), @hub.notifications.message_kind(@chat))
      elsif older && Communicator.foreground?
        alert(Language.text("Earlier messages loaded."))
      end
    end

    def load_page(cursor = nil, keep_position: false, quiet: false, opening: false)
      @hub.diagnostics.action(:message_history, network: @chat.account.network, surface: :messages,
        trigger: opening ? :open : (keep_position ? :refresh : :automatic), cursor: !!cursor,
        quiet: quiet, opening: opening, expected_unread: @chat.unread) do
        load_history_page(cursor, keep_position, quiet, opening)
      end
    end

    def history_source(recent)
      case @source
      when WhatsApp then :local
      when Messenger then recent || :messenger
      when Telegram then :tdlib
      when Beeper then :beeper
      else :unknown
      end
    end

    def load_history_page(cursor, keep_position, quiet, opening)
      if !cursor && (opening || keep_position) && @source.is_a?(Messenger)
        page, recent = @hub.recent_messenger_history(@chat, opening: opening, quiet: quiet)
      else
        page = @hub.history(@chat, cursor, quiet: quiet)
      end
      @requested_before = nil
      @messages = if cursor
        Communicator.chronological(page.without_removed(Page.merge_rows(page.items, @messages)))
      else
        Page.retain_deletions(page.items, @by_id)
      end
      @cursor = page.cursor
      unseen = @messages.count(&:unread)
      counter = @hub.inbox.chats[@key]&.unread || @chat.unread
      missing = @messages.empty? && counter.positive? && !@chat.reminder
      @hub.diagnostics.detail(:history_page, missing ? :unread_missing : (@messages.empty? ? :empty : :ok),
        rows: page.items.length, history_rows: @messages.length, actual_unread: counter, unread_rows: unseen,
        omitted: [counter - unseen, 0].max, cursor: !!@cursor, reminder: @chat.reminder, group: @chat.group,
        recoverable: empty_history&.can_recover_unread, can_request: empty_history&.can_request,
        has_token: !!empty_history&.read_token, history_source: history_source(recent))
      if @messages.empty? && @view.whatsapp?(@chat) && @chat.unread.positive? && !empty_history&.reminder
        @hub.diagnostics.record(:wa_cache, :unread_missing)
      end
      @hub.watch_history(@chat, @messages, @cursor)
      previous = @by_id
      @by_id = @messages.to_h { |message| [message.id, message] }
      clear_removed_content(previous || {}, page.removed_ids) if @list || !page.removed_ids.empty?
      @edit.header = editor_header if @edit
      return unless @list
      refresh_rows(force: true, latest: !cursor && !keep_position, reload: true)
      if cursor
        alert(Language.text("Earlier messages loaded."))
      else
        if keep_position
          if @messages.empty? && @view.whatsapp?(@chat)
            alert(empty_label)
          else
            case recent
            when :ms_pin then alert(Language.text("Restore your history using the backup PIN in Messenger settings."))
            when :ms_cached then alert(Language.text("Messenger did not return the latest messages. Showing local history."))
            when :ms_local then alert(Language.text("Only local Messenger history was loaded."))
            else alert(Language.text("Messages refreshed."))
            end
          end
        end
      end
      refresh_read_timer(previous, :history_reload)
    end

    def selected_message
      @timeline.message(@list.index) if @list && !@selection_lost
    end

    def selected_call
      @timeline.call(@list.index) if @list && !@selection_lost
    end

    def follow_selection(reason = :jump)
      # Refocusing makes the fallback row available to explicit commands
      # again. Only a deliberate move or jump may arm its automatic receipt.
      lost, @selection_lost = @selection_lost, false
      if reason != :focus
        @protected_read_id = nil
      elsif lost
        @protected_read_id = selected_message&.id
        @protected_read_reason = :selection_lost
      end
      watch_message(reason)
      arm_voice_autoplay
      update_message_controls
    end

    def refresh_selection_controls
      @selection_deferred = false
      restore_message_list if @detail_message && !same_content?(@detail_message, selected_message)
      update_message_controls
    end

    def refresh_rows(force: false, latest: false, reload: false)
      if @messages.empty?
        label = empty_label
        @list.empty_label = label unless @list.empty_label == label
      end
      keys = @history_keys
      index = @list.index
      key = keys[index]
      previous = selected_message
      return unless @timeline.refresh(@messages, force: force)
      prune_transcripts
      begin
        @updating_rows = true
        options = history_labels
        @history_keys = history_keys
        keys_changed = keys != @history_keys
        @list.update_options(options, keys: @history_keys) if keys_changed || options != @list.options
        previous_key = key unless @selection_lost
        context = Diagnostics.current || @watched&.context
        path = :preserved
        if latest || keys.empty?
          @selection_lost = false
          @list.index = @timeline.newest_index
          path = :latest
        elsif key && !@history_keys.include?(key)
          path = recover_selection(previous)
        end
        trace_read_selection(path, previous_key, index, context) if reload || keys_changed || index != @list.index
        update_unread_states
        @selection_deferred = !Communicator.foreground?
        refresh_selection_controls unless @selection_deferred
      ensure
        @updating_rows = false
      end
    end

    def recover_selection(previous)
      if previous&.attachment.is_a?(MediaGroup)
        album = @messages.find { |item| previous.attachment.overlaps?(item.attachment) }
        if album
          @list.index = @timeline.message_index(album.id)
          return :album
        end
      end
      return :nearest if previous && @timeline.message(@list.index)
      # Losing a call key must never select a neighbouring message for
      # a read receipt, or turn a message action into a call.
      @selection_lost = true
      stop_read_timer(:selection_lost)
      pause_voice
      :lost
    end

    def labels
      @labels_day = Date.today
      @voice_labels = {}
      @messages.map do |message|
        marker = Language.text("You are replying to this message.") if @reply_to == message.id
        mark = Language.text("Bookmark.") if bookmarked?(message)
        name = list_sender(message)
        actions = action_label(message)
        time = message_time(message.time, @labels_day, compact: true)
        status = @view.delivery_label(@chat, message.status) if !message.deleted && message.mine && message.status != "SUCCESS"
        text = message_preview(body(message))
        line = [name, mark, marker, reference(message.reply_to), text].compact.join(" ")
        metadata = [actions, time, status].compact.join(" ")
        if message.voice_seconds && @hub.voice_autoplay != "never"
          voice_label = @view.telegram?(@chat) ? text : attachment_label(message)
          prompt = [name, mark, marker, voice_label].compact.join(" ")
          @voice_labels[message.id] = [prompt, metadata]
        end
        # ListBox preserves a paragraph break in plain speech and braille. Indexed
        # speech can expose private message text in the NVDA add-on's log.
        metadata.empty? ? line : "#{line}\r\n\r\n#{metadata}"
      end
    end

    def body(message)
      parts = [message.text]
      parts << attachment_label(message) if message.attachment || message.voice_seconds
      if @transcripts && @hub.transcription["inline"]
        items = message.voice_seconds ? [nil] : audio_parts(message)
        items.each do |part|
          text = transcript_for(message, part)
          parts << Language.text("Transcript. %{text}") % { text: text } if text
        end
      end
      result = parts.join("\n").strip
      result.empty? ? Language.text("Message without text") : result
    end
  end
end
