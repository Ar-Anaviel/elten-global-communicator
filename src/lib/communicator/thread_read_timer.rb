# frozen_string_literal: true

module Communicator
  module ThreadReadTimer
    READ_DELAY = 3
    ReadWatch = Struct.new(:id, :since, :context)

    private

    def read_block_reason(message)
      return @protected_read_reason if message && message.id == @protected_read_id
      return ::EltenWindow.minimized? ? :minimized : :inactive_window unless Communicator.foreground?
      return :selection_lost if @selection_lost
      return :older_row if older_selected?
      return :call_row if selected_call
      field = @form.fields[@form.index]
      unless field.equal?(@list)
        # Tab may keep an existing selection, but opening directly in the
        # composer must never start a receipt for an unseen default row.
        if message && @watched&.id == message.id
          return if !@watched.since || @form.fields.first.equal?(@list)
        end
        return :message_detail if @detail_message
        return :voice_review if @recording && field.equal?(@voice_button)
        return :editor if @edit && field.equal?(@edit)
        return :list_blur
      end
      return if message
      @messages.empty? ? :empty_history : :no_selection
    end

    def blocked_read_timer(reason, read_event:, action: nil)
      # As in Elten, a non-message row is not a new message. Keep the
      # original timestamp, but never send a receipt from that row.
      if @watched && (reason == :older_row || reason == :call_row)
        return if @read_block == reason && read_event == :timer
        @read_block = reason
        return trace_read_timer(@watched, reason, :pending, read_event: read_event, action: action)
      end
      stop_read_timer(reason, read_event: read_event, action: action)
    end

    def watch_message(reason, action: nil)
      message = selected_message
      blocked = read_block_reason(message)
      return blocked_read_timer(blocked, read_event: reason, action: action) if blocked
      tick = now
      if @watched&.id == message.id
        @read_block = nil
        return unless @watched.since
        trace_read_timer(@watched, reason, :resumed, tick: tick, action: action)
        @last_read_check = tick
        return
      end
      stop_read_timer(reason, :superseded, tick: tick, action: action) if @watched&.since
      @read_block = nil
      @last_read_check = tick
      @watched = ReadWatch.new(message.id, tick)
      @hub.diagnostics.detail(:read_timer, :start, context: nil, network: @chat.account.network,
        surface: :messages, reason: reason, action: action, delay_ms: READ_DELAY * 1000, mine: message.mine,
        unread: message.unread, expected_unread: @chat.unread, reminder: @chat.reminder, cursor: !!@cursor,
        group: @chat.group, latest: message.id == @messages.last&.id, newest_first: @hub.newest_first?) do |context|
        @watched.context = context
      end
    end

    def stop_read_timer(reason, result = :cancelled, tick: now, trigger: nil, action: nil, read_event: nil)
      watch, @watched = @watched, nil
      # Repeated timer checks are silent. A new move or focus can encounter
      # the same obstacle again, for instance on a second call row.
      return if !watch && @read_block == reason && (read_event.nil? || read_event == :timer)
      @read_block = reason
      trace_read_timer(watch, reason, result, tick: tick, trigger: trigger, action: action, read_event: read_event)
    end

    def trace_read_timer(watch, reason, result, tick: now, trigger: nil, action: nil, read_event: nil)
      elapsed = ((tick - watch.since) * 1000).round if watch&.since
      @hub.diagnostics.detail(:read_timer, elapsed ? result : :skipped, context: watch&.context,
        network: @chat.account.network, surface: :messages, trigger: trigger, action: action, reason: reason,
        elapsed_ms: elapsed, remaining_ms: elapsed && [READ_DELAY * 1000 - elapsed, 0].max,
        gap_ms: elapsed && ((tick - @last_read_check) * 1000).round, expected_unread: @chat.unread,
        read_event: read_event, group: @chat.group, focused: @form.fields[@form.index].equal?(@list))
      elapsed
    end

    # A reload can also change the watched message while the cursor is
    # on "Show older". Compare the records by ID, never by list position.
    def refresh_read_timer(previous, event)
      if @watched
        before = previous[@watched.id]
        after = @by_id[@watched.id]
        selected = selected_message
        reason = if !after || (selected && selected.id != @watched.id) then :selection_changed
        elsif !before || !same_content?(before, after) then :content_changed
        elsif after.unread && !before.unread then :unread_again
        end
        return if !reason && event == :history_arrived
        stop_read_timer(reason) if reason
      end
      watch_message(reason || event) if @form.fields[@form.index].equal?(@list)
    end

    def read_row_kind(key)
      case key
      when nil then :none
      when :older then :older
      when Array then :call
      else :message
      end
    end

    # ListBox can retain a key at a different index or choose a nearby row
    # without a move event. Compare keys here and keep both out of the log.
    def trace_read_selection(path, key, index, context)
      current = @history_keys[@list.index] unless @selection_lost
      kept = !key.nil? && key == current
      result = current.nil? ? :skipped : (kept ? :ok : :changed)
      @hub.diagnostics.detail(:read_selection, result, context: context, network: @chat.account.network,
        surface: :messages, selection_path: path, row_before: read_row_kind(key), row_after: read_row_kind(current),
        key_kept: kept, index_changed: index != @list.index, group: @chat.group, newest_first: @hub.newest_first?,
        focused: @form.fields[@form.index].equal?(@list))
    end

    def check_read_time
      message = selected_message
      blocked = read_block_reason(message)
      return blocked_read_timer(blocked, read_event: :timer) if blocked
      return watch_message(:selection_changed) unless @watched && @watched.id == message.id
      return unless @watched.since
      tick = now
      if @read_block || tick - @last_read_check > READ_DELAY
        trace_read_timer(@watched, @read_block ? :selection_changed : :gap, :resumed, tick: tick, read_event: :timer)
        @read_block = nil
      end
      if tick - @watched.since > READ_DELAY && valid?
        @hub.diagnostics.with_context(@watched.context) { read_selected(message) }
      end
      @last_read_check = tick
    end
  end
end
