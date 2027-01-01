module Communicator
  module HiddenChatsView
    private

    def show_hidden_chats(network = nil)
      generation = @hub.check_session
      networks = @inbox.enabled.select { |key| @hub.connected_network?(key) }
      if networks.empty?
        @hub.diagnostics.detail(:hidden_rows, :unavailable, surface: :hidden, rows: 0)
        return
      end
      network ||= @inbox.chats[@inbox.selection]&.account&.network
      network ||= @inbox.filter.is_a?(Account) ? @inbox.filter.network : @inbox.filter
      unless networks.include?(network)
        used = @inbox.restorable.map { |entry| entry.account.network }.uniq
        network = used.one? ? used.first : networks.first
      end
      loop do
        return unless generation == @hub.check_session && networks.include?(network)
        return unless hidden_chat_list(network, generation, networks.size > 1)
        @hub.diagnostics.action(:switch_network, surface: :hidden, trigger: :button, network: network) do |step|
          index = choose_index(networks.map { |key| NETWORKS.fetch(key) },
            header: Language.text("Hidden conversations. Choose a messaging service"), start_index: networks.index(network))
          if index >= 0
            network = networks[index]
          else
            step.result = :cancelled
          end
        end
      end
    end

    def hidden_chat_label(entry)
      return chat_name(entry) if entry.is_a?(Chat)
      Language.text("Conversation outside the loaded list. %{account}. Hidden %{time}") %
        { account: account_label(entry.account), time: Time.at(entry.time).strftime("%d.%m.%Y, %H:%M:%S") }
    end

    def hidden_chat_list(network, generation, can_switch)
      header = Language.text("Hidden conversations. %{network}") % { network: NETWORKS.fetch(network) }
      empty = @inbox.hidden_storage_failed? ? Language.text("Could not read the list of hidden conversations.") : Language.text("No hidden conversations")
      list = ListBox.new([], keys: [], index: 0, header: header, empty_label: empty, quiet: true)
      list.extend(MessagePresentation)
      list.add_tip(Language.text("%{modifier}+H restores the selected conversation. Escape closes the list.") % Communicator.shortcut_keys)
      switch = Button.new(Language.text("Change messaging service")) if can_switch
      close = Button.new(Language.text("Close"))
      form = Form.new([list, switch, close].compact, quiet: true)
      form.cancel_button = close
      change = false
      close.on(:press) do
        @hub.diagnostics.action(:close, network: network, surface: :hidden, trigger: :button) { form.resume }
      end
      switch&.on(:press) { change = true; form.resume }
      state = { keys: [] }
      entries = {}
      refresh = proc do
        entries = @inbox.restorable.select { |entry| entry.account.network == network }.to_h do |entry|
          [entry.is_a?(Chat) ? entry.key : entry.token, entry]
        end
        replace_choices(list, state, entries.transform_values { |entry| hidden_chat_label(entry) })
        state[:revision] = @inbox.revision
        if state[:count] != entries.size
          state[:count] = entries.size
          @hub.diagnostics.detail(:hidden_rows, surface: :hidden, network: network, rows: entries.size,
            storage_error: !!@inbox.hidden_storage_failed?)
        end
      end
      refresh.call
      open = true
      current = proc { open && generation == @hub.check_session && @hub.connected_network?(network) }
      list.on(:move) { state.delete(:review) }
      list.bind_context do |menu|
        key = state[:keys][list.index]
        entry = entries[key]
        next unless entry && current.call
        Communicator.chat_visibility_option(menu, hidden: true) do
          begin
            @hub.diagnostics.action(:restore, network: network, surface: :hidden, trigger: :menu_or_shortcut,
                outside_page: entry.is_a?(HiddenChats::OutsidePage), rows: entries.size) do |step|
              unless current.call && form.fields[form.index].equal?(list)
                step.result = :inactive
                next
              end
              unless key == state[:keys][list.index] && selection_ready?(list, state)
                step.result = key == state[:keys][list.index] ? :review : :changed
                next
              end
              @inbox.restore(entry)
              refresh.call
              # The user removed this row deliberately. Announce the next one
              # and allow the next shortcut without a second selection check.
              state.delete(:review)
              selected = entries[state[:keys][list.index]]
              next_label = selected ? hidden_chat_label(selected) : empty
              alert([restored_chat_message(entry), next_label].join(" "))
            end
          rescue Failure => e
            alert(error_text(e.reason))
          end
        end
      end
      bindings = EltenAPI::Controls::FormBindings.new
      bindings.timer(form, 0.5, repeat: true) do
        @hub.tick
        unless current.call
          @hub.diagnostics.detail(:hidden_rows, :stale, surface: :hidden, network: network)
          next form.resume
        end
        refresh.call if state[:revision] != @inbox.revision
      end
      form.wait
      change
    ensure
      open = false
      bindings&.close
    end

    def restored_chat_message(entry)
      if entry.is_a?(HiddenChats::OutsidePage)
        @hub.diagnostics.detail(:hidden_restore, :pending, outside_page: true)
        Language.text("Conversation restored. It will appear when the messaging service loads it again.")
      elsif @inbox.visible.none? { |chat| chat.key == entry.key }
        @hub.diagnostics.detail(:hidden_restore, visible: false, filtered: !!@inbox.filter, searched: !@inbox.search.empty?)
        Language.text("Conversation restored. The current filters or search still exclude it.")
      else
        @hub.diagnostics.detail(:hidden_restore, visible: true)
        Language.text("Conversation restored.")
      end
    end
  end
end
