module Communicator
  module MessageReads
    PendingRead = Data.define(:chat, :message, :through, :session_revision, :source, :callback, :context, :queued_at, :worker_busy, :played)

    def visit_message(chat, message, through: nil, trigger: :automatic, &callback)
      check_session
      if !through && (message.mine || !message.unread)
        return @diagnostics.detail(:read_check, :skipped, network: chat.account.network, trigger: trigger,
          reason: message.mine ? :own_message : :already_read, mine: message.mine)
      end
      current = @inbox.chats[chat.key]
      unless chat.same_thread?(current)
        return @diagnostics.detail(:read_check, :stale, network: chat.account.network, trigger: trigger, reason: :wrong_thread)
      end
      key = [chat.key, message.id]
      @diagnostics.action(:message_read, network: chat.account.network, surface: :messages,
        trigger: trigger, expected_unread: current.unread,
        through: through&.size || 1, mine: message.mine) do |step|
        request = PendingRead.new(current, message, through || [message.id], @session_revision,
          thread_source(chat.key), callback, Diagnostics.current, monotonic, false, false)
        if (previous = @read_queue[key])
          if @reading == key
            # Only the callback is being replaced. Keep the identity, unread
            # boundary and trace of the request actually in flight.
            request = previous.with(callback: callback)
            step.result = :already_pending
          else
            @diagnostics.detail(:read_queue, :superseded, context: previous.context, phase: :enqueue,
              reason: :replaced_request, elapsed_ms: read_elapsed_ms(previous), applied: false)
          end
        end
        @read_queue[key] = request
        if @reading != key && (@operation || @read_task || @read_queue.each_key.first != key)
          @diagnostics.detail(:read_queue, :pending, phase: :enqueue, queue_depth: @read_queue.size,
            reason: @operation ? :operation_busy : :read_pending)
        end
        step.result ||= :queued
      end
      process_reads unless @operation || @read_task
    end

    private

    def queue_played(chat, message)
      check_session
      source = thread_source(chat.key)
      return unless @active == chat.key && source.is_a?(WhatsApp) && chat.same_thread?(@inbox.chats[chat.key])
      key = [chat.key, message.id, :played]
      @read_queue[key] ||= PendingRead.new(chat, message, nil, @session_revision, source, nil, Diagnostics.current, monotonic, false, true)
      process_reads unless @operation || @read_task
    end

    def read_elapsed_ms(request) = ((monotonic - request.queued_at) * 1000).round

    # Compare only the latest local receipt per thread with the next fresh
    # inbox snapshot. Keep no additional copy of the chat or message.
    def follow_read(chat, count, context)
      @read_checks ||= {}
      if (previous = @read_checks[chat.key])
        @diagnostics.detail(:read_sync, :superseded, context: previous.first, reason: :replaced_request)
      end
      @read_checks[chat.key] = [context, count, monotonic]
    end

    def compare_reads(previous, held_beeper)
      return if !@read_checks || @read_checks.empty?
      @read_checks.delete_if do |key, (context, count, started)|
        next true unless @diagnostics.active_context?(context)
        next false if held_beeper && beeper? && @source.via_beeper.include?(key.first)
        next false if @inbox.errors.any? { |network, _| network == key.first }
        before, current = previous[key], @inbox.chats[key]
        same = !!before&.same_thread?(current)
        boundary = same && before.same_read_boundary?(current)
        result, reason = if !current
          [:missing, :no_target]
        elsif !same
          [:stale, :wrong_thread]
        elsif !boundary
          [:changed, :boundary_changed]
        elsif current.reminder != before.reminder
          [:changed, :reminder]
        elsif current.unread > count
          [:unconfirmed, :unread_again]
        else
          [:ok, nil]
        end
        @diagnostics.detail(:read_sync, result, context: context, reason: reason, network: key.first,
          expected_unread: count, actual_unread: same ? current.unread : nil, group: before&.group,
          boundary: boundary, reminder: same ? current.reminder : nil, incoming: same ? current.new_incoming? : nil,
          more: @inbox.truncated?, elapsed_ms: ((monotonic - started) * 1000).round)
        true
      end
    end

    # A shared Beeper client can lose just one route. Only a full disconnect
    # invalidates receipts for every network in the Elten session.
    def cancel_reads(networks = nil)
      return if networks&.empty?
      affected = ->(chat_key) { !networks || networks.include?(chat_key.first) }
      @read_checks&.delete_if { |key, _| affected.call(key) }
      @read_queue.delete_if do |key, request|
        next false unless affected.call(key.first)
        @diagnostics.detail(:read_queue, :cancelled, context: request.context, phase: :cancel, reason: :cancelled,
          active: @reading == key, elapsed_ms: read_elapsed_ms(request), applied: false)
        true
      end
      cancel_read_task if @reading && affected.call(@reading.first)
    end

    def cancel_read_task
      @read_task&.cancel
      @read_task&.close
      @read_task = nil
      @reading = nil
    end

    def supersede_reads(chat)
      if (pending = @read_checks&.delete(chat.key))
        @diagnostics.detail(:read_sync, :superseded, context: pending.first, reason: :manual_override)
      end
      @read_queue.delete_if do |key, request|
        next false unless key.first == chat.key && !request.played
        @diagnostics.detail(:read_queue, :superseded, context: request.context, phase: :cancel,
          reason: :manual_override, active: @reading == key, elapsed_ms: read_elapsed_ms(request), applied: false)
        true
      end
      cancel_read_task if @reading&.first == chat.key && !@read_queue.key?(@reading)
    end

    def stale_read_reason(request, chat)
      return :no_session if request.session_revision != @session_revision
      return :wrong_thread unless request.chat.same_thread?(chat)
      return :unavailable unless request.source && request.source.equal?(thread_source(chat.key))
    end

    def process_reads
      if @read_task
        return true unless @read_task.done?
        task = @read_task
        @read_task = nil
        outcome = task.take
        task.close
        request = @read_queue.delete(@reading)
        @reading = nil
        if request
          @diagnostics.with_context(request.context) { finish_read(request, outcome&.value, outcome&.error) }
        end
      end
      while (key = @read_queue.keys.first)
        request = @read_queue[key]
        chat = @inbox.chats[request.chat.key]
        if (reason = stale_read_reason(request, chat))
          @diagnostics.detail(:read_queue, :stale, context: request.context, phase: :before,
            reason: reason, elapsed_ms: read_elapsed_ms(request), applied: false)
          @read_queue.delete(key)
          next
        end
        cancel_poll
        begin
          log = @diagnostics
          source = request.source
          timeout = direct_messenger?(chat) ? 55 : 18
          @read_task = DiagnosticWorker.start(:message_read, context: request.context, timeout: timeout) do |token|
            log.with_context(request.context) do
              log.detail(:read_queue, :start, wait_ms: read_elapsed_ms(request), retry: request.worker_busy,
                timeout_ms: timeout * 1000, route: source.is_a?(Beeper) ? :beeper : :direct)
              if request.played
                source.voice_played(chat, request.message, token)
              elsif source.is_a?(Beeper)
                source.read_message(chat, request.message, token, through: request.through)
              else
                source.read_message(chat, request.message, token)
              end
            end
          end
        rescue EltenAPI::Tasks::Busy
          # No task was started. Keep the receipt queued for the next tick.
          unless request.worker_busy
            @read_queue[key] = request.with(worker_busy: true)
            @diagnostics.detail(:read_queue, :pending, context: request.context, phase: :retry, reason: :worker_busy,
              wait_ms: read_elapsed_ms(request), queue_depth: @read_queue.size, retry: true)
          end
          return true
        end
        @reading = key
        return true
      end
      false
    end

    def finish_read(request, count, error)
      elapsed = read_elapsed_ms(request)
      chat = @inbox.chats[request.chat.key]
      if (reason = stale_read_reason(request, chat))
        result = reason == :no_session ? :session_changed : :stale
        return @diagnostics.detail(:read_apply, result, reason: reason, applied: false, elapsed_ms: elapsed)
      end
      if request.played
        @diagnostics.record(:receipt, @diagnostics.trace_error(error), network: :whatsapp, error: error) if error
        return
      end
      if !error && count.is_a?(WhatsApp::PartialRead)
        remaining = count.remaining
        applied = remaining.positive? && chat.same_read_target?(request.chat, remaining: remaining)
        @inbox.set_unread(chat.key, remaining, reminder: chat.reminder) if applied
        @diagnostics.detail(:read_apply, :sync_failed, reason: :sync_failed, expected_unread: request.chat.unread,
          actual_unread: chat.unread, remaining: remaining, applied: applied, elapsed_ms: elapsed)
        request.callback.call(:sync_failed)
      elsif error || !count.is_a?(Integer) || count.negative?
        reason = count.nil? ? :missing_result : :invalid_count
        result = error ? @diagnostics.trace_error(error) : :format
        @diagnostics.detail(:read_apply, result, error: error,
          reason: error ? :service_failure : reason, applied: false, elapsed_ms: elapsed)
        @diagnostics.record(:receipt, result, error: error, network: chat.account.network)
        request.callback.call(false)
      else
        applied = chat.same_read_target?(request.chat, remaining: count)
        if applied
          @inbox.set_unread(chat.key, count, reminder: chat.reminder)
          revoke(chat.key) if count.zero?
        end
        reason = chat.same_read_boundary?(request.chat) ? :target_changed : :boundary_changed unless applied
        @diagnostics.detail(:read_apply, applied ? :ok : :stale, reason: reason, expected_unread: request.chat.unread,
          actual_unread: chat.unread, remaining: count, applied: !!applied, elapsed_ms: elapsed) do |context|
          follow_read(chat, count, context) if applied
        end
        request.callback.call(true)
      end
      @next_poll = 0
    end
  end
end
