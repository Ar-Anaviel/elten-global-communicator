module Communicator
  # NTgCalls owns signalling. Only the local Elten audio graph
  # opens devices, so Telegram follows the same mute and routing policy.
  class TelegramPCM < VoiceStream
    def start_live(ticket, chat, invitation, token)
      raise Failure.new(:unavailable) if @ticket
      @ticket = ticket
      @group = !!chat&.group
      @attempted = true
      begin
        initial = @pipe.start_live(ticket, chat, invitation, token)
        token.raise_if_cancelled!
        result = update(initial)
      ensure
        end_live(ticket) unless result
      end
    end

    def control_live(ticket, action, token, options = {})
      if action == "raise_hand" || action == "request_speaker"
        @lock.synchronize do
          valid = action == "raise_hand" ? (!@hand_raised.nil? && options["enabled"] == !@hand_raised) : @can_request_speaker
          raise Failure.new(:unavailable) unless @group && ticket == @ticket && !@closed && @listen_only && valid
        end
        @pipe.control_live(ticket, action, token, options)
        # The participant update, not the command, confirms the new state.
        return @lock.synchronize { status }
      end
      super
    end

    private

    def request(action, token, fields = {}, timeout = nil)
      if action == "end"
        reply = @pipe.end_live(@ticket)
        return reply.is_a?(Hash) ? reply : { "state" => "ended" }
      end
      @pipe.control_live(@ticket, action, token, fields, timeout)
    end

    def receive_state(reply)
      @room_created = true if @group && reply["room_created"] == true && reply["group_call_id"].is_a?(Integer) &&
        reply["group_call_id"].between?(1, Telegram::MAX_SECONDS)
      @room_unconfirmed = true if @group && reply["room_unconfirmed"] == true
      if @group && !TERMINAL.include?(reply["state"])
        @listen_only = reply["listen_only"] != false
        @hand_raised = @listen_only ? reply["hand_raised"] : nil
        @can_request_speaker = @listen_only && reply["can_request_speaker"] == true
        if @listen_only && !@muted
          @audio.mute(true) if @worker && (!@ptt || @talking)
          @muted = true
          @talking = @armed = false
        end
      end
      # A signalling reconnect must keep the existing audio worker alive.
      # The bridge discards the microphone input until it reconnects.
      @reconnecting = @worker && reply["state"] == "connecting"
      super(@reconnecting ? reply.merge("state" => "connected") : reply)
    end

    def status
      result = super
      result["hand_raised"] = @hand_raised unless @hand_raised.nil?
      result["can_request_speaker"] = true if @can_request_speaker
      result["room_created"] = true if @room_created
      result["room_unconfirmed"] = true if @room_unconfirmed && !@room_created
      result.merge!("state" => "connecting", "media_started" => true) if @reconnecting && @state == "connected"
      result
    end
  end
end
