module Communicator
  module MessageActions
    private

    def action_label(message)
      state = message.actions
      return unless state
      parts = []
      parts << Language.text("Edited.") if state.edited
      summary = Reactions.summary(state)
      parts << summary if summary
      parts.join(" ") unless parts.empty?
    end

    def message_actions(menu, item)
      if @hub.can_delete_message?(@chat, item)
        chat, generation = @chat, @version
        menu.option(Language.text("Delete message"), nil, :del) do
          operate(:message_delete, trigger: :menu_or_shortcut) { |step| delete_selected(chat, generation, item, step) }
        end
      end
      return unless item.actions
      if @chat.writable? && item.mine && item.actions.editable && !item.attachment && !item.text.empty?
        menu.option(Language.text("Edit message"), nil, "e") { operate(:message_edit, trigger: :menu_or_shortcut) { edit_selected(item) } }
      end
      if @chat.writable? && item.actions.reactable
        label = @view.telegram?(@chat) || !item.actions.reaction ? Language.text("Add reaction") : Language.text("Change reaction")
        menu.option(label, nil, "k") { operate(:message_react, trigger: :menu_or_shortcut) { choose_reaction(item) } }
        if item.actions.reaction
          menu.option(Language.text("Remove my reaction")) { operate(:message_react) { change_reaction(item, "") } }
        end
      end
      menu.option(Language.text("Who reacted"), nil, "K") { operate(:reaction_info, trigger: :menu_or_shortcut) { show_reactions(item) } }
    end

    def check_deletion_target(chat, generation, items, batch)
      unless !@closed && valid? && @version == generation && @hub.active == chat.key &&
          chat.same_thread?(@chat) && chat.title == @chat.title && @form.fields[@form.index].equal?(@list)
        raise Failure.new(:unavailable)
      end
      items.each { |item| MessageDeletion.check!(item, batch ? @by_id[item.id] : selected_message) }
    end

    def delete_selected(chat, generation, item, step)
      delete_selection(chat, generation, [item], step, batch: false)
    end

    def delete_selection(chat, generation, items, step, batch: true)
      check_deletion_target(chat, generation, items, batch)
      choices = @hub.deletion_choices(chat, items)
      check_deletion_target(chat, generation, items, batch)
      if choices.empty?
        alert(batch ? Language.text("None of the selected messages can be deleted.") : Language.text("This message cannot be deleted."))
        return false
      end
      scope = choices.keys.first
      if choices.size > 1
        options = choices.map do |key, targets|
          label = key == :me ? Language.text("Delete for me") : Language.text("Delete for everyone")
          batch ? Language.text("%{action} (%{count})") % { action: label, count: targets.size } : label
        end
        index = choose_index(options, header: batch ? Language.text("Delete selected messages") : Language.text("Delete message"))
        scope = index && index >= 0 ? choices.keys[index] : nil
      end
      check_deletion_target(chat, generation, items, batch)
      targets = choices[scope]
      unless targets && confirm(deletion_prompt(scope, targets, items.size, batch))
        @hub.diagnostics.detail(:delete_decision, :cancelled, delete_scope: scope)
        step.result = :cancelled
        return false
      end
      check_deletion_target(chat, generation, items, batch)
      raise Failure.new(:unavailable) if block_given? && !yield
      @hub.diagnostics.detail(:delete_decision, :confirmed, delete_scope: scope, count: targets.size, total: items.size)
      result = @hub.delete_messages(chat, targets, scope)
      show_deletions(result.changes) if !@closed && valid? && @version == generation
      if scope == :me && chat.account.network == "whatsapp"
        step.result = :partial if result.reason
        status = if batch
          Language.text("WhatsApp accepted the deletion requests. EGK removed %{done} of %{total} messages.") %
            { done: result.changes.size, total: items.size }
        else
          Language.text("WhatsApp accepted the deletion request. The message has been removed from EGK.")
        end
        info = Language.text("Deletion on your other devices has not been confirmed.")
        alert([status, info, (@view.error_text(result.reason) if result.reason)].compact.join(" "))
      elsif result.reason
        step.result = :partial
        alert((Language.text("Deletion requests accepted for %{done} of %{total} messages. No further requests were sent.") %
          { done: result.changes.size, total: targets.size }) + " " + @view.error_text(result.reason))
      elsif batch
        alert(Language.text("Deletion requests accepted. %{done} of %{total} selected messages.") %
          { done: result.changes.size, total: items.size })
      else
        alert(scope == :me ? Language.text("Deleted for you.") : Language.text("Request to delete for everyone accepted."))
      end
      true
    end

    def deletion_prompt(scope, targets, total, batch)
      if batch
        prompt = if scope == :me
          Language.text("Delete messages only for you in %{chat}? This will affect %{count} of %{total} selected messages.")
        else
          Language.text("Delete messages for everyone in %{chat}? This will affect %{count} of %{total} selected messages. This cannot be undone. Saved copies may remain.")
        end
        return prompt % { chat: @name, count: targets.size, total: total }
      end
      question = if scope == :me
        Language.text("Delete this message from your history in %{chat}? This only affects your account.")
      else
        Language.text("Delete this message for everyone in %{chat}? This cannot be undone. Saved copies may remain.")
      end
      item = targets.first
      (question % { chat: @name }) + " " + [sender(item), message_time(item.time)].compact.join(", ")
    end

    def show_deletions(changes)
      selected = selected_message
      release_message_controls(changes)
      remaining = @messages.filter_map { |entry| changes.fetch(entry.id, entry) }
      # WhatsApp uses the first visible row as an exclusive history cursor.
      # Beeper uses opaque cursors and Messenger uses timestamps.
      cursor = @cursor
      cursor = remaining.first&.id if @source.is_a?(WhatsApp) && changes.key?(cursor) && !changes[cursor]
      update_history(Page.new(remaining, cursor), local_deletion: true)
      if selected && changes.key?(selected.id) && (next_item = selected_message)
        @protected_read_id, @protected_read_reason = next_item.id, :selection_lost
        stop_read_timer(:selection_lost)
      end
    end

    def clear_removed_content(previous, deleted_ids = {})
      removed = previous.select do |id, old|
        !old.deleted && (deleted_ids.key?(id) || @by_id[id]&.deleted)
      end
      fresh = deleted_ids.keys.reject { |id| @cleared_deletions&.key?(id) }
      @hub.forget_deleted_ids(@chat, removed.keys | fresh) unless removed.empty? && fresh.empty?
      @cleared_deletions = deleted_ids
      return if removed.empty?
      release_message_controls(removed)
      prune_transcripts
    end

    def release_message_controls(removed)
      close_voice(:message_changed) if removed.key?(@voice_item&.id) || removed.key?(@auto_item&.id)
      set_reply_target(nil) if @reply_to && removed.key?(@reply_to) && @edit
    end

    def show_reactions(item)
      current = @by_id[item.id]
      raise Failure.new(:unavailable) unless current && current.time == item.time && current.mine == item.mine
      rows = @hub.message_reactions(@chat, current)
      raise Failure.new(:unavailable) unless valid? && @by_id.key?(item.id)
      return alert(Language.text("No reactions.")) if rows.empty?
      display_list(rows.map { |row| Reactions.description(row) }, header: Language.text("Who reacted"), quiet: true)
    end

    def edit_selected(item)
      ensure_target(item)
      field = Composer.new(Language.text("Edit message"), type: EditBox::Flags::MultiLine, text: item.text.dup,
        detect_text_links: false)
      log = @hub.diagnostics
      field.trace_draft(log, @chat.account.network, action: :message_edit)
      field.index = field.check = field.text_len
      save = Button.new(Language.text("Save"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([field, save, cancel], quiet: true)
      form.cancel_button = cancel
      saved = nil
      saving = false
      submit = proc do
        next if saving || saved
        text = field.message_text
        if text.strip.empty?
          log.detail(:message_submit, :skipped, empty: true, action: :message_edit)
          alert(Language.text("The message cannot be empty."))
          form.index = field
          next
        end
        if text == item.text.gsub(/\r\n?/, "\n")
          log.detail(:message_submit, :skipped, reason: :unchanged, action: :message_edit)
          next form.resume
        end
        saving = true
        begin
          current = ensure_target(item)
          @hub.edit_message(@chat, current, text)
          saved = current
          form.resume
        rescue MessageLimits::TooLong => e
          form.index = field
          alert(e.hint)
        ensure
          saving = false
        end
      end
      field.on(:select, &submit)
      save.on(:press, &submit)
      cancel.on(:press) do
        log.detail(:message_submit, :cancelled, action: :message_edit)
        form.resume
      end
      form.wait
      refresh_changed(saved, Language.text("Saved.")) if saved
    ensure
      field&.flush_edits
    end

    def choose_reaction(item)
      choices = @hub.available_reactions(@chat, ensure_target(item))
      @hub.diagnostics.detail(:reaction_change, choices.empty? ? :empty : :ready, count: choices.size)
      return alert(Language.text("No reactions available.")) if choices.empty?
      names = choices.map do |emoji|
        name = Reactions.name(emoji)
        emoji == Reactions.normalise(item.actions.reaction) ? Language.text("%{name}. Your reaction") % { name: name } : name
      end
      index = choose_index(names, header: Language.text("Reaction to message"))
      @hub.diagnostics.detail(:reaction_change, :cancelled) if index < 0
      change_reaction(item, choices.fetch(index)) if index >= 0
    end

    def change_reaction(item, emoji)
      if !emoji.empty? && emoji == Reactions.normalise(item.actions.reaction)
        return @hub.diagnostics.detail(:reaction_change, :skipped, reason: :unchanged)
      end
      current = ensure_target(item)
      @hub.diagnostics.observe(:reaction_change, network: @chat.account.network, empty: emoji.empty?) do
        @hub.react(@chat, current, emoji)
      end
      refresh_changed(item, Language.text("Reaction change accepted."))
    end

    def ensure_target(item)
      current = @by_id[item.id]
      unless valid? && current && current.mine == item.mine && current.time == item.time &&
          current.text == item.text && current.actions&.same_controls?(item.actions)
        @hub.diagnostics.detail(:message_check, :stale, reason: :target_changed)
        raise Failure.new(:unavailable)
      end
      current
    end

    def refresh_changed(item, notice)
      current = @hub.message_info(@chat, item.id).message
      unless valid? && @by_id.key?(item.id)
        return @hub.diagnostics.detail(:send_display, :stale, accepted: true, reason: :target_changed)
      end
      updated = @messages.map { |entry| entry.id == current.id ? current : entry }
      update_history(Page.new(updated, @cursor))
      @hub.diagnostics.detail(:send_display, :ok, accepted: true, visible: true)
      alert(notice)
    rescue Failure => e
      @hub.diagnostics.detail(:send_display, :sync_failed, accepted: true, error: e)
      alert(Language.text("Change accepted. Could not refresh the message."))
    end
  end
end
