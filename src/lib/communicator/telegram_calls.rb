module Communicator
  module TelegramCalls
    LIVE_STATES = %w[dialling ringing connecting connected ended failed missed declined].freeze
    CallPoll = Struct.new(:context, :queued_at, :started_at, :worker)
    private_constant :CallPoll

    def live_pcm? = @live_pcm && !@closed && @auth&.step == :td_ready
    def live_group_audio? = @live_group_audio && live_pcm?
    def live_group_channel? = @live_group_channel && live_group_audio?
    def live_group_create? = @live_group_create && live_group_audio?

    def start_live(ticket, peer, invitation, token, group_call_id: nil, channel: false)
      @lock.synchronize do
        raise Failure.new(:unsupported) unless live_pcm?
        raise Failure.new(:unsupported) if channel && (!group_call_id || !live_group_channel?)
        data = { "peer" => peer, "microphone" => true, "pcm" => true }
        action = invitation ? "accept" : "dial"
        if group_call_id
          raise Failure.new(:unsupported) unless live_group_audio? && !invitation
          raise Failure.new(:unavailable) unless peer.is_a?(Integer) && peer.between?(-Telegram::MAX_ID, -1)
          if group_call_id == :create
            raise Failure.new(:unsupported) unless live_group_create?
            action = "create_room"
          else
            unless group_call_id.is_a?(Integer) && group_call_id.between?(1, Telegram::MAX_SECONDS)
              raise Failure.new(:unavailable)
            end
            data["id"] = group_call_id
            action = "join"
          end
          data["channel"] = true if channel
        elsif invitation
          local_id, call = pending_invitation(invitation, token)
          raise Failure.new(:unavailable) unless call["chat"] == peer.to_s
          data["id"] = local_id
        end
        @call_lock.synchronize do
          raise Failure.new(:busy) if @live_ticket
          @live_ticket = ticket
        end
        begin
          reply = live_request(ticket, action, token, data)
          token.raise_if_cancelled!
          if invitation
            @call_lock.synchronize do
              @incoming_calls.delete(local_id)
              @call_events.delete(invitation)
            end
          end
          result = reply
        ensure
          end_live(ticket) unless result
        end
      end
    end

    def end_live(ticket)
      return if @closed || !ticket
      @call_lock.synchronize do
        return unless @live_ticket == ticket && !@ending_live
        @ending_live = true
      end
      begin
        live_request(ticket, "end", EltenAPI::Tasks::CancellationToken.new, {})
      rescue StandardError => e
        # A missing ticket means this attempt never opened a device.
        if e.is_a?(Failure) && e.reason == :unavailable
          @log.detail(:call_cleanup, :skipped, network: :telegram, call_action: :hangup,
            reason: :unavailable, handled: true, error: e)
        else
          @log.record(:calls, :cleanup_failed, network: :telegram, error: e)
          @pipe.close
        end
      ensure
        @call_lock.synchronize do
          @live_ticket = nil
          @ending_live = false
        end
      end
    end

    def control_live(ticket, action, token, options = {}, timeout = nil)
      deadline = now + timeout if action == "audio" && timeout
      raise Failure.new(:unsupported) unless %w[poll mute end].include?(action) ||
        (action == "raise_hand" && live_group_audio? && [true, false].include?(options["enabled"])) ||
        (action == "request_speaker" && live_group_audio? && options.empty?) ||
        (action == "audio" && live_pcm?)
      @call_lock.synchronize { raise Failure.new(:unavailable) unless @live_ticket == ticket && !@ending_live }
      # BridgePipe serialises commands. A hangup or mute must not wait behind
      # a slow TDLib history query. Only one reader ever drains TDLib events.
      now_at = now
      if (action == "poll" || (action == "audio" && (!@next_drain || now_at >= @next_drain))) && @lock.try_lock
        begin
          @next_drain = now_at + 0.1
          drain_locked(token, action == "audio" ? 4 : 32, deadline: deadline)
        ensure
          @lock.unlock
        end
      end
      live_request(ticket, action, token, options, deadline: deadline)
    end

    # Received alongside ordinary TDLib replies, never by a second reader.
    # Keep only the signalling metadata. A ready call can include its key.
    def drain_calls
      return [] if @closed || @auth&.step != :td_ready
      poll_call_updates
      @call_lock.synchronize do
        events = @call_events.values
        @call_events.clear
        events
      end
    end

    def reject_call(id, token)
      @lock.synchronize do
        token.raise_if_cancelled!
        check_ready
        local_id, call = pending_invitation(id, token)
        result = request_locked({ "@type" => "discardCall", "call_id" => local_id,
          "is_disconnected" => false, "invite_link" => "", "duration" => 0,
          "is_video" => call["video"], "connection_id" => "0" }, token)
        raise Failure.new(:format) unless result["@type"] == "ok"
        @call_lock.synchronize do
          finish_call(local_id, "declined") if @incoming_calls[local_id].equal?(call)
        end
        true
      end
    end

    private

    def pending_invitation(id, token)
      deadline = now + 5
      until drain_locked(token, 32)
        raise Failure.new(:timeout) if now >= deadline
      end
      found = @call_lock.synchronize { @incoming_calls.find { |_, entry| entry["id"] == id } }
      raise Failure.new(:unavailable) unless found
      found
    end

    def remaining_live_time(deadline)
      remaining = deadline - now
      raise Failure.new(:timeout) unless remaining.positive?
      remaining
    end

    def live_request(ticket, action, token, options, deadline: nil)
      check_ready unless action == "end"
      query = options.merge("ticket" => ticket, "action" => action)
      timeout = deadline ? remaining_live_time(deadline) : 5
      reply = @pipe.call({ "op" => "live", "query" => query }, token, timeout: timeout)
      if deadline && now >= deadline
        Secrets.erase(reply["audio"])
        raise Failure.new(:timeout)
      end
      if reply.key?("audio") && (action != "audio" || reply["state"] != "connected")
        Secrets.erase(reply["audio"])
        raise Failure.new(:format)
      end
      unless reply["ticket"] == ticket && LIVE_STATES.include?(reply["state"]) &&
          (!reply.key?("hand_raised") || (reply["listen_only"] == true && [true, false].include?(reply["hand_raised"]))) &&
          [true, false].include?(reply["muted"])
        Secrets.erase(reply["audio"])
        raise Failure.new(:format)
      end
      # Never announce a successful mute or capture change on a stale reply.
      case action
      when "end"
        unless %w[ended failed missed declined].include?(reply["state"]) && !reply["media_started"]
          raise Failure.new(:format)
        end
      when "mute"
        raise Failure.new(:format) unless reply["muted"] == options["enabled"]
      end
      reply
    end

    def initialize_calls
      @call_lock = Mutex.new
      @incoming_calls = {}
      @call_events = {}
    end

    def close_calls
      @call_task&.cancel
      @call_task&.close
      @call_task = @call_poll = @call_queue_busy = nil
      @call_lock.synchronize do
        @incoming_calls.clear
        @call_events.clear
      end
    end

    def poll_call_updates
      if @call_task
        return unless @call_task.done?
        task, @call_task = @call_task, nil
        previous, @call_poll = @call_poll, nil
        outcome = task.take
        task.close
        report_call_poll(previous, outcome) if !outcome || outcome.error
      end
      return if @closed || @lock.locked?
      context = @log.poll_context(network: :telegram)
      poll = CallPoll.new(context, Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond))
      @call_task = EltenAPI::Tasks.start(timeout: 15) do |token|
        poll.started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
        poll.worker = Thread.current
        @log.with_context(context) do
          next unless @lock.try_lock
          begin
            drain_locked(token, 16, updates_only: true) unless @closed
          ensure
            @lock.unlock
          end
        end
      rescue StandardError => e
        # A late exception can be discarded by Handle after a timeout or close.
        result = @log.trace_error(e)
        @log.detail(:td_call_poll, result, context: context, network: :telegram,
          phase: :execute, handled: result != :error, error: e)
        raise
      ensure
        poll.worker = nil
      end
      @call_queue_busy = false
      @call_poll = poll
      @call_task
    rescue EltenAPI::Tasks::Busy => e
      # The next hub tick or ordinary Telegram operation will read the events.
      unless @call_queue_busy
        @log.detail(:td_call_poll, :busy, context: context, network: :telegram,
          phase: :enqueue, handled: true, reason: :worker_busy, retry: true, error: e)
        @call_queue_busy = true
      end
      nil
    end

    def report_call_poll(poll, outcome)
      context = poll&.context
      unless outcome
        return @log.detail(:td_call_poll, :skipped, context: context, network: :telegram,
          phase: :finish, reason: :missing_result, handled: true)
      end
      # Tasks::Handle preserves the exception in Outcome, outside a rescue.
      error = outcome.error
      result = @log.trace_error(error)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - poll.queued_at if poll
      wait = poll.started_at - poll.queued_at if poll&.started_at
      worker = poll&.worker if result == :timeout
      @log.detail(:td_call_poll, result, context: context, network: :telegram, phase: :finish,
        handled: result != :error, elapsed_ms: elapsed, wait_ms: wait, timeout_ms: 15_000, worker_stack: worker)
      @log.record(:poll, result, context: context, network: :telegram, error: error)
    end

    def update_call(call)
      return unless call.is_a?(Hash) && call["@type"] == "call" && call["is_outgoing"] == false
      local_id, peer, state = call.values_at("id", "user_id", "state")
      return unless local_id.is_a?(Integer) && local_id.between?(1, 2_147_483_647)
      return unless peer.is_a?(Integer) && peer.between?(1, Telegram::MAX_ID) && state.is_a?(Hash)
      @call_lock.synchronize do
        return if @closed || @auth.step != :td_ready
        current = @incoming_calls[local_id]
        return if current && current["chat"] != peer.to_s
        case state["@type"]
        when "callStatePending"
          return if current || @incoming_calls.size >= 16 || ![true, false].include?(call["is_video"])
          event = { "event" => "call", "id" => SecureRandom.hex(16).freeze, "chat" => peer.to_s.freeze,
            "name" => "", "state" => "incoming", "video" => call["is_video"],
            "time" => Time.now.to_i, "rejectable" => true }
          @incoming_calls[local_id] = event
          queue_call(event)
        when "callStateExchangingKeys", "callStateReady"
          finish_call(local_id, "answered")
        when "callStateDiscarded"
          reason = state["reason"]
          status = case reason.is_a?(Hash) && reason["@type"]
          when "callDiscardReasonMissed" then "missed"
          when "callDiscardReasonDeclined" then "declined"
          else "ended"
          end
          finish_call(local_id, status)
        when "callStateHangingUp", "callStateError"
          finish_call(local_id, "ended")
        end
      end
    end

    def finish_call(local_id, status)
      call = @incoming_calls.delete(local_id)
      queue_call(call.merge("state" => status, "rejectable" => false)) if call
    end

    def queue_call(event)
      # Coalesce a call that stopped ringing before the next UI tick.
      @call_events[event["id"]] = event.freeze
      @call_events.shift while @call_events.size > 64
    end
  end
end
