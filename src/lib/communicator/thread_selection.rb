module Communicator
  module ThreadSelection
    private

    def selectable_message?(item)
      @hub.forwardable?(@chat, item) || @hub.can_delete_message?(@chat, item)
    end

    def selection_menu(menu, item)
      if @hub.forwardable?(@chat, item)
        menu.option(Language.text("Forward message")) { operate(:message_forward) { forward_selection([item]) } }
      end
      if @messages.any? { |entry| selectable_message?(entry) }
        menu.option(Language.text("Select messages")) { operate(:message_select) { select_messages(item) } }
      end
    end

    def select_messages(item)
      # Keep the original display order and IDs even if the outer form receives a live page.
      chat, generation = @chat, @version
      rows = @messages.zip(labels).select { |entry, _| selectable_message?(entry) }
      raise Failure.new(:unavailable) if rows.empty?
      newest_first = @hub.newest_first?
      rows.reverse! if newest_first
      current = rows.index { |entry, _| entry.id == item.id }
      list = ListBox.new(rows.map(&:last), header: Language.text("Select messages"),
        keys: rows.map { |entry, _| entry.id }, index: current || 0, flags: ListBox::Flags::MultiSelection, quiet: true)
      list.extend(MessagePresentation)
      list.limit = 100 if @view.telegram?(chat)
      list.selected[current] = true if current
      forward = Button.new(Language.text("Forward selected messages")) if rows.any? { |entry, _| @hub.forwardable?(chat, entry) }
      remove = Button.new(Language.text("Delete selected messages")) if rows.any? { |entry, _| @hub.can_delete_message?(chat, entry) }
      list.add_tip(Language.text("Tab moves to the buttons for the selected messages."))
      list.add_tip(Language.text("Press Delete to review and confirm the deletion of selected messages.")) if remove
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([list, forward, remove, cancel].compact, quiet: true)
      form.accept_button = forward if forward
      form.cancel_button = cancel
      cancel.on(:press) { form.resume }
      selection = lambda do
        items = rows.each_index.filter_map { |index| rows[index].first if list.selected[index] }
        newest_first ? items.reverse : items
      end
      forward&.on(:press) do
        items = selection.call
        if items.empty?
          alert(Language.text("Select at least one message."))
        elsif !items.all? { |entry| @hub.forwardable?(chat, entry) }
          alert(Language.text("Some selected messages cannot be forwarded. Deselect them to continue."))
        else
          done = @hub.diagnostics.action(:message_forward, network: chat.account.network, surface: :messages,
            trigger: :button, selected: items.size) { forward_selection(items) }
          form.resume if done
        end
      end
      if remove
        list.bind_context do |menu|
          menu.option(Language.text("Delete selected messages"), nil, :del) { remove.press }
        end
        remove.on(:press) do
          items = selection.call
          if items.empty?
            alert(Language.text("Select at least one message."))
            next
          end
          done = @hub.diagnostics.action(:message_delete, network: chat.account.network, surface: :messages,
            trigger: :menu_or_shortcut, selected: items.size) do |step|
            delete_selection(chat, generation, items, step) { selection.call == items }
          end
          form.resume if done
        rescue Failure => e
          alert(@view.error_text(e.reason))
          form.resume unless e.reason == :interrupted
        end
      end
      form.wait
    end
  end
end
