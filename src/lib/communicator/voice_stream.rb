module Communicator
  # Elten owns both devices. The local bridge opens a ticket-bound media
  # channel before the ordinary command pipe carries the invitation.
  class VoiceStream
    STATES = %w[dialling ringing connecting connected ended missed declined failed].freeze
    TERMINAL = %w[ended missed declined failed].freeze
    MESSENGER_STAGES = {
      "invitation" => :waiting_invitation, "offer" => :preparing_offer, "join" => :sending_join,
      "join_sent" => :join_sent, "joined" => :joined, "connected" => :media_connected
    }.freeze
    PERIOD = 0.020
    HEARTBEAT_LIMIT = 8
    FRAME_LIMIT = 4
    MESSENGER_GROUP_PEERS = 7

    def initialize(pipe, account, output: nil, audio: nil, diagnostics: nil, verify: nil)
      @pipe, @account, @verify = pipe, account, verify
      @dial_stage, @answer_stage, @audio_stage = case account.network
      when "whatsapp" then [:wa_dial, :wa_answer, :wa_call_audio]
      when "messenger" then [:ms_dial, :ms_answer, :ms_call_audio]
      when "telegram" then [:calls, :calls, :calls]
      else raise Failure.new(:unsupported)
      end
      @log = diagnostics || Diagnostics.new
      @audio = audio || CallAudio.new(output: output, diagnostics: @log, network: account.network)
      @lock = Mutex.new
      @frames = EltenAPI::Tasks::CancellationToken.new
      @preferences = CallPreferences.new(false, nil, 100)
      @muted = @peer_muted = false
    end

    def inspect = "#<VoiceStream>"

    def configure_audio(preferences)
      raise Failure.new(:unavailable) if @ticket
      @preferences = preferences
      @muted = preferences.muted
      @ptt = preferences.keys
    end

    def start_live(ticket, chat, invitation, token)
      raise Failure.new(:unavailable) if @ticket || (@verify && !@verify.call(chat, invitation))
      group_dial = !invitation && chat&.group && !@verify.nil? && %w[whatsapp messenger].include?(@account.network)
      if chat
        raise Failure.new(:unavailable) unless chat.account == @account && !chat.readonly
        if group_dial
          raise Failure.new(:unavailable) if chat.title.empty?
        elsif chat.group || invitation&.group
          raise Failure.new(:unavailable) unless invitation&.group && chat.group && !chat.title.empty?
          if @account.network == "messenger"
            raise Failure.new(:unavailable) unless @verify && invitation.id.match?(/\A[0-9a-f]{64}\z/)
          else
            raise Failure.new(:unavailable) unless invitation.id.match?(/\A[0-9a-f]{32}\z/)
          end
        end
      elsif !(@verify && invitation && @account.network == "messenger")
        raise Failure.new(:unavailable)
      elsif invitation.group && (invitation.chat_key != ["messenger", @account.id, invitation.chat] ||
          !invitation.id.match?(/\A[0-9a-f]{64}\z/))
        raise Failure.new(:unavailable)
      end
      fields = { "chat" => chat ? chat.id : invitation.chat }
      joining = group_dial && @account.network == "whatsapp" && chat.group_call_ref
      if joining
        raise Failure.new(:unavailable) unless joining.is_a?(String) && joining.match?(/\A[0-9a-f]{32}\z/)
        fields["id"] = joining
      end
      if group_dial && @account.network == "messenger"
        ref = chat.group_call_ref
        raise Failure.new(:unavailable) unless ref.is_a?(String) && ref.match?(/\A[0-9a-f]{64}\z/)
        fields["id"] = ref
      end
      if invitation
        raise Failure.new(:unavailable) unless invitation.incoming? && invitation.voice_offer? &&
          invitation.belongs_to?(@account) && fields["chat"] == invitation.chat
        fields["id"] = invitation.id
      end
      @ticket = ticket
      @joining_room = !!joining
      @group = group_dial || invitation&.group == true
      begin
        token.raise_if_cancelled!
        if @pipe.respond_to?(:open_voice_channel)
          @log.observe(:call_audio, network: @account.network, audio_stage: :channel) do
            @pipe.open_voice_channel(@ticket, token)
          end
        end
        token.raise_if_cancelled!
        @attempted = true
        response = @log.track(invitation || joining ? @answer_stage : @dial_stage, network: @account.network) do |step|
          action = if invitation then "accept"
          elsif joining then "join_group"
          elsif group_dial then "dial_group"
          else "dial"
          end
          result = request(action, token, fields, 16)
          step.result = :voice_call if result["state"] == "failed"
          result
        end
        token.raise_if_cancelled!
        initial = update(response)
      ensure
        end_live(ticket) unless initial
      end
    end

    # Once the pump owns the channel, its last result is also the UI's
    # snapshot. Only the application's own ticks renew the UI heartbeat.
    def live_snapshot(ticket)
      raise Failure.new(:unavailable) unless ticket && ticket == @ticket
      return unless @worker || @closed || TERMINAL.include?(@state)
      @lock.synchronize do
        @heartbeat = now
        status
      end
    end

    def control_live(ticket, action, token, options = {})
      token.raise_if_cancelled!
      raise Failure.new(:unavailable) unless ticket == @ticket
      if action == "poll"
        active = live_snapshot(ticket)
        return active if active
        begin
          return update(request("poll", token))
        rescue Failure => e
          raise unless e.reason == :voice_encryption
          @log.record(@audio_stage, e.reason, error: e, network: @account.network)
          return @lock.synchronize do
            @state = "failed"
            @failure = e.reason
            status
          end
        end
      end
      @lock.synchronize do
        raise Failure.new(:unavailable) unless @state == "connected" && !@closed
        case action
        when "mute"
          enabled = options.fetch("enabled")
          raise Failure.new(:format) unless [true, false].include?(enabled)
          raise Failure.new(:unavailable) if !enabled && @listen_only
          raise Failure.new(:unavailable) if !enabled && @ptt == []
          if @ptt
            # Resuming PTT arms the shortcut. It must not open the device.
            @audio.mute(true) if @talking
            @armed = @talking = false
            @muted = enabled
          else
            @muted = @audio.mute(enabled)
          end
          # Discard any audio still waiting to enter the media channel.
          @frames.cancel
          @frames = EltenAPI::Tasks::CancellationToken.new
        when "mute_peer" then @peer_muted = @audio.mute_peer(options.fetch("enabled"))
        when "mute_member"
          index = options.fetch("index")
          enabled = options.fetch("enabled")
          unless @muted_members && @participants.equal?(options["participants"]) && index.is_a?(Integer) &&
              index.between?(0, @participants.size - 1) && [true, false].include?(enabled)
            raise Failure.new(:unavailable)
          end
          slot = @participant_slots ? @participant_slots.fetch(index) : index
          @muted_members = (enabled ? @muted_members | [slot] : @muted_members - [slot]).freeze
        when "volume" then return status.merge("level" => @audio.volume(options["level"]))
        else raise Failure.new(:unsupported)
        end
        status
      end
    end

    def stop_capture(ticket)
      return unless ticket && @ticket == ticket
      @lock.synchronize do
        return if @closed
        @closed = true
        @frames.cancel
        @state = "ended" unless TERMINAL.include?(@state)
      end
      @audio.close
    rescue StandardError => e
      @log.record(@audio_stage, :cleanup_failed, network: @account.network, error: e)
    end

    def end_live(ticket)
      return unless ticket && @ticket == ticket
      stop_capture(ticket)
      @lock.synchronize do
        return if @ending
        @ending = true
      end
      begin
        if @worker && !@worker.equal?(Thread.current) && !@worker.join(0.5)
          @log.record(@audio_stage, :cleanup_slow, network: @account.network)
        end
        if @attempted
          reply = request("end", EltenAPI::Tasks::CancellationToken.new, {}, 3)
          raise Failure.new(:format) unless TERMINAL.include?(reply["state"])
        end
      rescue StandardError => error
        # A remote hangup already releases the ticket in the WhatsApp
        # bridge. No such ticket also means a rejected dial never opened.
        @log.record(@audio_stage, :cleanup_failed, network: @account.network, error: error) unless error.is_a?(Failure) && error.reason == :unavailable
      ensure
        begin
          @pipe.close_voice_channel(@ticket) if @pipe.respond_to?(:close_voice_channel)
        rescue StandardError => e
          @log.record(@audio_stage, :cleanup_failed, network: @account.network, error: e)
        end
      end
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def request(action, token, fields = {}, timeout = 3)
      payload = fields.merge("op" => "voice_call", "action" => action, "account" => @account.id, "ticket" => @ticket)
      reply = @pipe.call(payload, token, timeout: timeout)
      unless reply["ticket"] == @ticket && STATES.include?(reply["state"]) &&
          (!reply.key?("audio") || (action == "audio" && reply["state"] == "connected"))
        Secrets.erase(reply["audio"])
        raise Failure.new(:format)
      end
      reply
    rescue Failure => e
      raise Failure.new(:join_unavailable), cause: nil if e.reason == :group_unavailable && action == "join_group"
      raise Failure.new(:ms_group_unavailable), cause: nil if e.reason == :group_unavailable && @account.network == "messenger"
      raise Failure.new(:voice_encryption), cause: nil if e.reason == :encryption && @account.network == "messenger"
      if %w[dial dial_group join_group accept].include?(action) && %i[service unavailable].include?(e.reason)
        raise Failure.new(:voice_call), cause: nil
      end
      raise
    end

    def status
      result = { "state" => @state, "muted" => @muted, "peer_muted" => @peer_muted }
      if @ptt
        result["push_to_talk"] = @ptt.empty? ? :unavailable : :enabled
        result["talking"] = !!@talking
      end
      result["duration"] = @duration if @duration
      result["failure"] = @failure if @failure
      result["listen_only"] = true if @listen_only
      result["stage"] = @last_stage if @last_stage
      result["participants"] = @participants if @participants
      result["participant_slots"] = @participant_slots if @participant_slots
      if @muted_members
        result["individual_mute"] = true
        result["muted_members"] = @muted_members
      end
      result
    end

    def receive_state(response)
      if @group && response["state"] == "failed"
        @failure = :group_changed if response["reason"] == "group_changed"
        if response["reason"] == "group_unavailable"
          @failure = @account.network == "messenger" ? :ms_group_unavailable : :group_unavailable
          @failure = :join_unavailable if @joining_room
        end
      end
      if @account.network == "messenger"
        stage = MESSENGER_STAGES[response["stage"]]
        if stage && stage != @last_stage
          @last_stage = stage
          @log.record(:ms_setup, stage)
        end
        if response["state"] == "ringing" && @state != "ringing"
          @log.record(:ms_setup, :peer_ringing)
        end
      end
      @state = response.fetch("state")
      receive_members(response) if @group && !TERMINAL.include?(@state)
      seconds = response["duration"]
      @duration = seconds if @state == "ended" && seconds.is_a?(Integer) && seconds.between?(1, 86_400)
    end

    def receive_members(response)
      messenger = @account.network == "messenger"
      individual = messenger && response["individual_mute"] == true
      return group_changed if @muted_members && response.key?("individual_mute") && !individual
      # A missing snapshot means no change. An empty one clears the list.
      return unless response.key?("participants") || (messenger && response.key?("participant_slots"))
      names = response["participants"]
      if messenger && (@participant_slots || response.key?("participant_slots"))
        # A ticket uses either stable slots or a fixed, index-based roster.
        # Mixing these formats could transfer a mute to a different person.
        slots = response["participant_slots"]
        return group_changed if @muted_members && !@participant_slots
        # Audio replies can repeat the same snapshot every 20 ms. Use
        # strict equality so that e.g. 1.0 cannot pass for slot 1.
        return if @participant_slots && individual && slots.eql?(@participant_slots) && names.eql?(@participants)
        return group_changed unless individual && names.is_a?(Array) && slots.is_a?(Array) &&
          slots.size == names.size && slots.size <= MESSENGER_GROUP_PEERS &&
          slots.all? { |s| s.is_a?(Integer) && s.between?(0, MESSENGER_GROUP_PEERS - 1) } &&
          slots.uniq.size == slots.size
      end
      members = if names.is_a?(Array) && names.size <= 256
        names.map do |raw|
          name = raw.is_a?(String) && raw.valid_encoding? ? Communicator.label(raw) : ""
          (name.include?("@") || name.match?(%r{\A[-+0-9 ()/.]+\z}) ? "" : name).freeze
        end.freeze
      end
      return group_changed if @muted_members && !slots && members != @participants
      # A menu refers to this exact snapshot, even for identical display names.
      if @participants != members || @participant_slots != slots
        @participants = members
        @participant_slots = slots&.dup&.freeze
      end
      if individual && (slots || (members && members.size.between?(1, MESSENGER_GROUP_PEERS)))
        @muted_members ||= [].freeze
      end
    end

    def group_changed
      @failure = :group_changed
      @state = "failed"
    end

    def update(response)
      # The stream lock also guards stop_capture. Do not wait for storage
      # here, particularly between opening the input and starting the pump.
      @log.defer_writes do
        @lock.synchronize do
          raise Failure.new(:unavailable) if @closed
          receive_state(response)
          if @state == "connected" && !@worker
            @log.track(@audio_stage, network: @account.network) do |step|
              @audio.start(muted: @muted || !@ptt.nil?, level: @preferences.level)
              step.result = :ready
            end
            @log.detail(:call_audio, :ready, network: @account.network, muted: @muted || !@ptt.nil?,
              ptt: !!@ptt, listen_only: !!@listen_only, volume: @preferences.level)
            @last_frame = @heartbeat = now
            @exchange = CallAudio::Counters.new(@log, :audio_exchange, @account.network, @last_frame)
            context = Diagnostics.current
            @worker = Thread.new do
              @log.with_context(context) { @log.defer_writes { pump } }
            end
          end
          status
        end
      end
    end

    # A UI timer cannot deliver audio at a stable 20 ms cadence. Only this
    # worker may transfer frames. Never log frames, payloads or identifiers.
    def pump
      deadline = now
      loop do
        break unless exchange
        completed = now
        @exchange.report(completed)
        deadline = [deadline + PERIOD, completed].max
        remaining = deadline - now
        sleep(remaining) if remaining.positive?
      end
    rescue EltenAPI::Tasks::Cancelled
      nil
    rescue StandardError => e
      @lock.synchronize do
        unless @closed
          @state = "failed"
          if e.is_a?(Failure) && (%i[voice_encryption control_lost frames_lost].include?(e.reason) ||
              CallAudio::DEVICE_FAILURES.include?(e.reason))
            @failure = e.reason
          end
          result = e.is_a?(Failure) ? e.reason : :error
          timeout = { control_lost: HEARTBEAT_LIMIT, frames_lost: FRAME_LIMIT }[result]
          gap = now - (result == :control_lost ? @heartbeat : @last_frame) if timeout
          @log.detail(:call_audio, result, network: @account.network, audio_stage: :exchange,
            timeout_ms: timeout && timeout * 1000, gap_ms: gap && (gap * 1000).round,
            ipc_issue: e.is_a?(Failure) && e.ipc_issue, error: e)
          @log.record(@audio_stage, result, network: @account.network, error: e)
        end
      end
    ensure
      begin
        @exchange.report(now, finish: true)
      ensure
        end_live(@ticket) unless @closed
      end
    end

    # Sample the same global chord as Elten on the existing 20 ms pump.
    # Require a fresh press after connecting or resuming, including if
    # the key used to confirm the call is part of the shortcut.
    def transmitting?
      return false if @muted
      return true unless @ptt
      held = @preferences.held?
      if held != true
        @armed = held == false
        @audio.mute(true) if @talking
        @talking = false
      elsif @armed && !@talking
        @armed = false
        @talking = !@audio.mute(false)
      end
      @talking
    end

    def exchange
      pcm = encoded = nil
      fields = {}
      token = @lock.synchronize do
        return false if @closed
        cycle_start = now
        raise Failure.new(:control_lost) if cycle_start - @heartbeat > HEARTBEAT_LIMIT
        if @previous_cycle
          cycle = cycle_start - @previous_cycle
          @exchange.peak(:max_cycle_ms, cycle)
          # A scheduling delay spans at least one entire extra 20 ms period.
          @exchange.disruption(:delayed_frames) if cycle >= PERIOD * 2
        end
        @previous_cycle = cycle_start
        @exchange.count(:total)
        if transmitting?
          # A temporary input underrun is silence, not a request to flush
          # the microphone's entire codec queue as an explicit mute does.
          pcm = @audio.capture
          @exchange.count(:padding_frames) unless pcm
          pcm ||= "\0".b * CallAudio::FRAME_BYTES
          fields["audio"] = encoded = [pcm].pack("m0") if !@ptt || transmitting?
        end
        @exchange.count(@muted ? :input_silent : :held_frames) unless encoded
        # A local listening preference, independent of microphone mute.
        # The array is immutable for the lifetime of this frame.
        fields["muted"] = @muted_members if @muted_members&.any?
        @frames
      end
      started = now
      begin
        reply = request("audio", token, fields, 1)
      ensure
        @exchange.peak(:max_exchange_ms, now - started)
      end
      remote = reply["audio"]
      data = nil
      @lock.synchronize do
        return false if @closed
        @last_frame = now
        @exchange.count(:sent_frames) if encoded
        receive_state(reply)
        return false if TERMINAL.include?(@state)
        raise Failure.new(:service) unless @state == "connected"
        @exchange.count(:reconnecting_frames) if @reconnecting
        if remote
          raise Failure.new(:format) unless remote.is_a?(String) && remote.bytesize == 2560
          data = remote.unpack1("m0")
          raise Failure.new(:format) unless data.bytesize == CallAudio::FRAME_BYTES
          @exchange.count(:received_frames)
          # A local mute may have changed while the bridge mixed this frame.
          if @peer_muted
            @exchange.count(:peer_silent)
          elsif @muted_members&.any? && fields["muted"] != @muted_members
            @exchange.count(:mix_skips)
          else
            @audio.play(data)
          end
        elsif !@reconnecting
          # Absence of remote PCM is a valid reply, not proof of packet loss.
          @exchange.count(:empty_replies)
        end
        true
      end
    rescue Failure => e
      # Never resend stale speech. An unresponsive app and a media outage
      # are distinct failures, neither is an ordinary hangup.
      raise unless %i[busy timeout].include?(e.reason)
      @exchange.disruption(e.reason == :busy ? :busy_frames : :timed_out_frames)
      @lock.synchronize do
        return false if @closed
        raise Failure.new(:control_lost) if now - @heartbeat > HEARTBEAT_LIMIT
        raise Failure.new(:frames_lost) if now - @last_frame >= FRAME_LIMIT
        true
      end
    rescue EltenAPI::Tasks::Cancelled
      @lock.synchronize do
        retrying = !@closed && !@frames.equal?(token)
        @exchange.count(:cancelled_frames) if retrying
        retrying
      end
    ensure
      Secrets.erase(pcm)
      Secrets.erase(encoded)
      Secrets.erase(remote)
      Secrets.erase(data)
    end
  end
end
