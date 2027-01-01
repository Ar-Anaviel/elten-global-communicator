module Communicator
  ChatCommand = Data.define(:action, :chat, :generation)

  class InboxView
    include MessageTimes
    include FormChoices

    def initialize(view, host)
      @view, @host = view, host
      @hub = host.hub
      @inbox = @hub.inbox
    end

    def run
      @position = 0
      @inbox.selection = nil
      loop do
        intent = choose
        if !intent || intent == :home
          @hub.diagnostics.action(:close, surface: :inbox, trigger: @trigger || :dispatch) { nil }
          break
        end
        @view.dispatch(intent, surface: :inbox, trigger: @trigger)
        @position = 0 if intent == :filter && !@inbox.selection
      end
    end

    def entries(widget: true)
      rows = {}
      today = Date.today
      if @hub.ready?
        @inbox.visible.each do |entry|
          chat = @inbox.preview_for(entry)
          name = @view.chat_name(chat)
          details = [name, @view.last_author(chat), @view.delivery_label(chat, chat.last_status)].compact
          details << Language.text("Pinned in Elten") if @inbox.pinned?(chat.key)
          details << @view.network_pin_label(chat) if chat.network_pin
          details << @view.unread_label(chat) if chat.unread.positive?
          details << Language.text("Favourite") if @inbox.lists.include?(:favourites, chat.key)
          details << Language.text("Bookmarks") if @inbox.bookmarked?(chat.key)
          details << Language.text("Draft") if @hub.drafts.key?(chat.key)
          if chat.muted
            details << if @view.whatsapp?(chat)
              Language.text("Muted in WhatsApp")
            elsif @view.telegram?(chat)
              Language.text("Muted in Telegram")
            elsif @view.messenger?(chat)
              Language.text("Muted in Messenger")
            else
              Language.text("Muted in Beeper")
            end
          end
          details << Language.text("Read-only") if chat.readonly
          details << message_time(chat.time, today) if chat.time.to_i > 0
          rows[chat.key] = details.join(". ")
        end
        @inbox.errors.each do |network, reason|
          message = if Inbox::TRANSIENT_ERRORS.include?(reason)
            @view.brief_status(network, reason)
          else
            @view.connection_error(network, reason).delete_suffix(".")
          end
          label = reason == :td_sim ? Language.text("%{network}. %{message}.") : Language.text("%{network}. %{message}. Refresh the list.")
          rows[[:error, network, reason]] = label % { network: NETWORKS.fetch(network), message: message }
        end
        if rows.empty?
          if @inbox.enabled.empty?
            rows[:home] = Language.text("All modules are disabled. Return to the main menu")
          elsif !@inbox.search.empty?
            rows[:search] = Language.text("No matching conversations. Change the search")
          elsif @inbox.filter
            rows[:filter] = Language.text("No conversations match this filter. Change the filter")
          elsif @inbox.restorable.any?
            rows[:hidden_chats] = Language.text("No visible conversations. Hidden conversations")
          elsif (@inbox.unread_networks & @inbox.enabled).any?
            rows[:home] = Language.text("No visible conversations. Check the filters in the module settings. Return to the main menu")
          elsif @hub.whatsapp_recovery == "empty"
            rows[:wa_history_help] = Language.text("WhatsApp did not return earlier conversations. What can I do?")
          else
            rows[:refresh] = case @hub.whatsapp_recovery
            when "pending" then Language.text("WhatsApp. Restoring the conversation list. Refresh")
            when "failed" then Language.text("WhatsApp. Could not restore the conversation list. Refresh")
            else Language.text("No conversations. Refresh")
            end
          end
        end
      end
      rows.merge!(@view.connection_actions)
      unless @hub.ready?
        rows[:settings] ||= @hub.configured.empty? ? Language.text("All messaging services are disabled. Open settings") : Language.text("Messaging service settings")
      end
      rows[:more] = older_label if @hub.ready? && @inbox.more?
      rows
    end

    def actions
      items = {}
      if @hub.ready?
        items[:new_chat] = Language.text("New conversation") unless @hub.new_chat_networks.empty?
        items[:filter] = Language.text("Filter conversations. Current filter. %{filter}") % { filter: @view.filter_name(@inbox.filter) }
        items[:search] = @inbox.search.empty? ? Language.text("Search for a conversation") : Language.text("Change conversation search")
        items[:clear_search] = Language.text("Clear search") unless @inbox.search.empty?
        items[:refresh] = Language.text("Refresh conversations")
        items[:more] = older_label if @inbox.more?
        items[:hidden_chats] = Language.text("Hidden conversations") if @hub.connected?
      end
      items
    end

    def context_menu(menu, key, widget: false, &choose)
      chat = @inbox.chats[key]
      generation = @hub.generation
      if chat
        options = { open: Language.text("Open conversation") }
        options[:reply] = Language.text("Reply") if chat.writable?
        options.merge!(@view.live_call_options(chat))
        if chat.unread.positive?
          options[:read] = Language.text("Mark as read")
        elsif !@view.messenger?(chat)
          options[:unread] = Language.text("Mark as unread")
        end
        options[:chat_details] = Language.text("Conversation information")
        options[:group_members] = Language.text("Group members and settings") if chat.group && @hub.whatsapp_groups?(chat)
        options[:calls] = Language.text("Call history") if @hub.calls.list.any? { |call| @hub.call_chat(call)&.key == key }
        options[:discard_draft] = Language.text("Delete draft") if @hub.drafts.key?(key)
        options[:pin] = @inbox.pinned?(key) ? Language.text("Unpin conversation in Elten") : Language.text("Pin conversation in Elten for this session")
        options[:favourite] = @inbox.lists.include?(:favourites, key) ? Language.text("Remove from favourites in Elten") : Language.text("Add to favourites in Elten")
        options[:lists] = Language.text("My conversation lists for this session")
        network_pin = @view.network_pin_action(chat)
        options[:network_pin] = network_pin if network_pin
        options.merge!(@view.mute_options(chat))
        options.each do |action, label|
          shortcut = { read: "w", reply: "o" }.fetch(action, "")
          trigger = shortcut.empty? ? :menu : :menu_or_shortcut
          menu.option(label, nil, shortcut) { choose.call(ChatCommand.new(action, chat, generation), trigger) }
        end
        Communicator.chat_visibility_option(menu) do
          choose.call(ChatCommand.new(:remove, chat, generation), :menu_or_shortcut)
        end
      end
      if @hub.ready?
        menu.option(Language.text("Mark the entire inbox as read"), nil, "W") { choose.call(:read_all, :menu_or_shortcut) }
      end
      if chat && @inbox.visible.size > 1
        menu.option(Language.text("Select multiple conversations")) { choose.call(:organise) }
      end
      menu.option(Language.text("Keyboard shortcuts")) { choose.call(:shortcuts) }
      unless chat
        @view.connection_actions.each { |action, label| menu.option(label) { choose.call(action) } }
      end
      if widget
        menu.option(Language.text("Open inbox")) { choose.call(:inbox) }
        menu.option(Language.text("Open Elten Global Communicator")) { choose.call(:home) }
      elsif !chat && !@hub.ready?
        menu.option(Language.text("Return to the main menu")) { choose.call(:home) }
      end
      actions.each do |action, label|
        intent = action == :hidden_chats && chat ? ChatCommand.new(action, chat, generation) : action
        shortcut = { refresh: "r", search: "f", filter: "F", new_chat: "n" }.fetch(action, "")
        menu.option(label, nil, shortcut) { choose.call(intent, shortcut.empty? ? :menu : :menu_or_shortcut) }
      end
    end

    private

    def older_label
      Language.text("Show older")
    end

    def current_rows?(state)
      state[:revision] == @inbox.revision && state[:day] == Date.today &&
        state[:recovery] == @hub.whatsapp_recovery && state[:polish] == Language.polish?
    end

    def remember_rows(state)
      state[:revision] = @inbox.revision
      state[:day] = Date.today
      state[:recovery] = @hub.whatsapp_recovery
      state[:polish] = Language.polish?
    end

    def list_header(header)
      if @inbox.hidden_storage_failed?
        header = Language.text("%{header}. Could not read the list of hidden conversations. Hidden conversations may be visible.") % { header: header }
      end
      header = Language.text("%{header}. %{filter}") % { header: header, filter: @view.filter_name(@inbox.filter) } if @inbox.filter
      header = Language.text("%{header}. Search. %{query}") % { header: header, query: @inbox.search } unless @inbox.search.empty?
      header
    end

    def choose
      @trigger = nil
      state = {}
      rows = entries(widget: false)
      chosen = nil
      form = nil
      select = proc do |intent, trigger = :button|
        next if chosen
        @trigger = trigger
        chosen = intent
        @position = list_index(state)
        form.resume
      end
      header = Language.text("Inbox")
      list = build_list(state, rows, list_header(header), widget: false, &select)
      state[:review] = true if @review_after_redraw && @review_after_redraw != state[:keys][list.index]
      @review_after_redraw = nil
      controls = [list]
      actions.each do |action, label|
        next if rows.key?(action) || action == :refresh
        button = Button.new(label)
        button.on(:press) { select.call(action) }
        controls << button
      end
      close = Button.new(Language.text("Return to the main menu"))
      close.on(:press) { select.call(:close) }
      form = Form.new(controls + [close], quiet: true)
      form.cancel_button = close
      bindings = EltenAPI::Controls::FormBindings.new
      generation = @hub.generation
      bindings.timer(form, 0.5, repeat: true) do
        next if chosen
        @hub.tick
        selected = state[:keys][list.index]
        if generation != @hub.check_session
          @review_after_redraw = selected
          select.call(:redraw)
        elsif !current_rows?(state)
          updated = entries(widget: false)
          if state[:buttons] != button_keys(updated)
            @review_after_redraw = selected
            select.call(:redraw)
          else
            list.header = list_header(header)
            update(list, state, updated)
          end
        elsif state[:review] && form.fields[form.index].equal?(list)
          selection_ready?(list, state)
        end
      end
      state[:buttons] = button_keys(rows)
      # A timer or a closing thread can recreate the inbox while Elten is in the background.
      Communicator.foreground? ? form.wait : form.wait_without_announcement
      chosen == :close ? nil : chosen
    ensure
      bindings&.close
    end

    def button_keys(rows)
      actions.keys - rows.keys - [:refresh]
    end

    def list_index(state)
      state[:keys].index(@inbox.selection) || 0
    end

    def build_list(state, rows, header, widget: true, active: nil, &choose)
      keys = rows.keys
      index = keys.index(@inbox.selection) || [@position.to_i, keys.size - 1].min
      list = ListBox.new(rows.values, header: header, keys: keys, index: index, quiet: true)
      list.extend(MessagePresentation)
      list.add_tip(Language.text("%{modifier}+Shift+F filters conversations. %{modifier}+F searches for a conversation.") % Communicator.shortcut_keys)
      list.add_tip(Communicator.hide_chat_tip)
      state[:keys] = keys
      remember_rows(state)
      @inbox.selection = keys[index]
      surface = widget ? :widget : :inbox
      @hub.diagnostics.detail(:inbox_rows, surface: surface, rows: keys.size, ready: @hub.ready?,
        filtered: !!@inbox.filter, searched: !@inbox.search.empty?, more: @inbox.more?, errors: @inbox.errors.size)
      unread_sounds(list, keys)
      list.on(:focus) { state.delete(:review) if Communicator.foreground? }
      list.on(:move) do
        next if active && !active.call
        state.delete(:review)
        @inbox.selection = state[:keys][list.index]
      end
      list.on(:key_right) do
        next if active && !active.call
        key = state[:keys][list.index]
        next unless key == :more || @inbox.chats.key?(key)
        list.request_select if keyboard_binding_pressed?([:right], first: true)
      end
      list.on(:select) do
        next unless inbox_selection?(list, state, active, surface, :select)
        key = state[:keys][list.index]
        @inbox.selection = key
        choose.call(key, :select) if key
      end
      list.bind_context do |menu|
        next if active && !active.call
        key = state[:keys][list.index]
        @inbox.selection = key
        context_menu(menu, key, widget: widget) do |intent, trigger = :menu|
          next unless inbox_selection?(list, state, active, surface, trigger, intent)
          if key != state[:keys][list.index]
            blocked_selection(:changed, surface, trigger, intent)
            next
          end
          choose.call(intent, trigger)
        end
      end
      list
    end

    def inbox_selection?(list, state, active, surface, trigger, intent = nil)
      if active && !active.call
        blocked_selection(:inactive, surface, trigger, intent)
      elsif !selection_ready?(list, state)
        blocked_selection(Communicator.foreground? ? :review : :inactive, surface, trigger, intent)
      else
        true
      end
    end

    def blocked_selection(reason, surface, trigger, intent)
      action = intent.is_a?(ChatCommand) ? intent.action : intent
      @hub.diagnostics.detail(:inbox_select, reason, surface: surface, trigger: trigger, action: action)
      false
    end

    def unread_sounds(list, keys)
      status = ListBox.item_status("listbox_itemnew", "", "")
      keys.each_with_index do |key, index|
        chat = @inbox.chats[key]
        list.set_item_state(index, status, !!(@hub.unread_sound? && chat && @inbox.preview_for(chat).new_incoming?))
      end
    end

    def update(list, state, rows)
      replace_choices(list, state, rows)
      unread_sounds(list, state[:keys])
      remember_rows(state)
      @inbox.selection = state[:keys][list.index]
    end
  end
end
