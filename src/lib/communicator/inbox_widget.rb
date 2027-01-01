module Communicator
  # A single main tab shares the inbox data, commands and background poller.
  class InboxWidget < InboxView
    def register(extension)
      visible = proc { @hub.diagnostics.guard(:widget_visible) { visible? } }
      extension.main_tab("inbox", label: proc { Language.text("Conversations") }, visible: visible) do |context|
        @hub.diagnostics.guard(:widget_control) { control(context) }
      end
      reason = visibility_reason
      log_visibility(reason)
      extension.tick(interval: 0.5) do
        next if @stopped
        @hub.diagnostics.guard(:widget_tick) do
          @hub.tick
          current = visibility_reason
          discard if @list && (!shown?(current) || @generation != @hub.generation)
          if reason != current
            changed = shown?(current) != shown?(reason)
            reason = current
            log_visibility(reason)
            @host.registration.refresh_ui! if changed
          end
        end
      end
      extension.stop do
        @stopped = true
        begin
          @hub.diagnostics.guard(:widget_stop) { discard }
        ensure
          begin
            @hub.diagnostics.guard(:widget_stop) { @hub.disconnect }
          ensure
            @hub.diagnostics.close
          end
        end
      end
    end

    def control(context)
      generation = @hub.check_session
      discard if @list && (!visible? || generation != @generation || !@list.equal?(context.current_control))
      return unless visible?
      if @list && current_rows?(@state)
        selection_ready?(@list, @state) if @state[:review]
        return @list
      end
      rows = entries
      header = list_header(Language.text("Conversations"))
      if @list
        @list.header = header
        reset = @state[:filter] != @inbox.filter && !@inbox.selection
        # A stable :more key would otherwise keep focus below the new page.
        expanded = rows.keys.index(@inbox.selection) if @state[:keys][@list.index] == :more
        update(@list, @state, rows)
        if reset || expanded
          @list.index = expanded || 0
          @inbox.selection = @state[:keys][@list.index]
          @state[:review] = true
        end
      else
        @generation = generation
        @session_revision = @hub.session_revision
        @state = context.state
        list = nil
        active = proc { @list.equal?(list) && @hub.check_session == generation && visible? }
        list = build_list(@state, rows, header, active: active) do |intent, trigger|
          next unless active.call
          if @host.respond_to?(:open_inbox)
            @host.open_inbox(intent, trigger)
          else
            @host.open(intent)
          end
        end
        @list = list
        @state[:review] = true if @review_on_rebuild == @session_revision
        @review_on_rebuild = nil
      end
      @state[:filter] = @inbox.filter
      @list
    end

    private

    def log_visibility(reason)
      unread = hidden = 0
      @inbox.chats.each do |key, chat|
        next unless chat.unread.positive?
        unread += 1
        hidden += 1 if @inbox.hidden?(key)
      end
      @hub.diagnostics.detail(:widget_visibility, surface: :widget, visible: shown?(reason), visibility: reason,
        enabled: !!@hub.visible?, ready: @hub.ready?, filtered: !!@hub.hide_empty_widget, errors: @inbox.errors.size,
        unread_rows: unread, hidden_count: hidden, remaining: unread - hidden)
    end

    def shown?(reason) = reason != :disabled && reason != :no_unread
    def visible? = shown?(visibility_reason)

    def visibility_reason
      return :disabled if @stopped || !@host.hub.equal?(@hub) || !@hub.visible?
      return :always unless @hub.hide_empty_widget
      return :not_ready unless @hub.ready?
      # Never hide the way back to a module that is loading or disconnected.
      return :errors if @inbox.errors.any?
      return :disconnected if @hub.configured.any? { |key| !@hub.connected_network?(key) }
      if @unread_revision != @inbox.revision
        @has_unread = @inbox.chats.any? { |key, chat| chat.unread.positive? && !@inbox.hidden?(key) }
        @unread_revision = @inbox.revision
      end
      @has_unread ? :unread : :no_unread
    end

    # Elten retains a hidden tab's control and state for the lifetime of the
    # main scene. Drop private labels and invalidate its outstanding callbacks.
    def discard
      return unless @list
      list, @list = @list, nil
      if visible? && @generation != @hub.generation && @session_revision == @hub.session_revision
        selected = @state[:keys][list.index]
        @review_on_rebuild = @session_revision if @state[:review] || selected != @inbox.selection
      end
      @state.clear
      @state = nil
      list.header = Language.text("Conversations")
      list.update_options([], keys: [])
    end
  end
end
