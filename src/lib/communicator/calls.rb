require "securerandom"

module Communicator
  class CallHistory
    LIMIT = 80
    LIFETIME = 60
    STATES = %w[incoming answered declined missed ended].freeze
    Entry = Struct.new(:key, :network, :id, :chat, :name, :video, :time, :state, :rejectable,
      :path, :silent, :outgoing, :voice, :duration, :reported_at, :chat_key, :group, :failure) do
      attr_accessor :diagnostic_context
      def incoming? = state == "incoming"
      def voice_offer? = CallHistory.voice_offer?(network, voice, video, group)
      def belongs_to?(account)
        account && network == account.network && (!chat_key || chat_key == [network, account.id, chat])
      end
      def leave_ringing(new_state)
        self.state = new_state
        self.voice = self.rejectable = false
      end
      def alert_kind = incoming? ? "ring" : "missed"
      def inspect = "#<Call #{network} #{state}>"
    end

    def self.voice_offer?(network, voice, video, group)
      voice == true && (!video || (network == "messenger" && !group))
    end

    def initialize
      @entries = {}
    end

    def self.messenger_path?(path)
      path.is_a?(String) && path.match?(%r{\A/messages/e2ee/t/[1-9][0-9]{0,18}/\z}) &&
        path.split("/").last.to_i < (1 << 63)
    end

    def find(key)
      @entries.values.find { |call| call.key == key }
    end

    def list
      @entries.values.each_with_index.sort_by do |call, index|
        [call.incoming? ? 0 : 1, -call.time, -index]
      end.map(&:first)
    end

    def remove(networks)
      @entries.delete_if { |(network, _), _| networks.include?(network) }
    end

    def for_chat(chat)
      return [] if chat.account.is_a?(BeeperWhatsAppAccount)
      key = chat.key
      @entries.values.select do |call|
        call.network == chat.account.network && call.chat == chat.id && (!call.chat_key || call.chat_key == key)
      end
    end

    def outgoing(chat, at: Time.now.to_i)
      entry = Entry.new(SecureRandom.hex(12), chat.account.network, SecureRandom.hex(16),
        chat.id, chat.title, false, at, "active", false, nil, true, true)
      entry.chat_key = chat.key
      entry.group = chat.group
      store(entry)
    end

    def expire(now)
      @entries.each_value do |call|
        next unless call.incoming? && (now - call.time >= LIFETIME || call.time > now + 10)
        call.leave_ringing("ended")
        yield call if block_given?
      end
    end

    def receive(network, event, now)
      return unless event.is_a?(Hash) && event["event"] == "call" && NETWORKS.key?(network)
      id, state, time = event.values_at("id", "state", "time")
      return unless id.is_a?(String) && id.match?(/\A[0-9a-f]{32}(?:[0-9a-f]{32})?\z/) && STATES.include?(state)
      return unless time.is_a?(Integer) && time.between?(now - 86_400, now + 10)
      key = [network, id]
      seconds = event["duration"]
      seconds = nil unless network == "messenger" && %w[answered ended].include?(state) &&
        seconds.is_a?(Integer) && seconds.between?(1, 86_400)
      if (call = @entries[key])
        return if time < (call.reported_at || call.time)
        return if event["chat"] && call.chat && event["chat"] != call.chat
        if state == "incoming"
          # A notification can beat the usable offer. Keep the same prompt,
          # original expiry and ringtone only for the same call and medium.
          return unless %w[whatsapp messenger].include?(network) && call.incoming? &&
            call.chat && call.chat == event["chat"] && now - call.time < LIFETIME &&
            call.video == event["video"] && call.group == event.fetch("group", false)
          return if call.voice || !voice_offer?(network, event)
          call.voice = true
          call.rejectable = true if !call.group && event["rejectable"] == true
          return call
        end
        if seconds && %w[answered ended active].include?(call.state)
          call.duration = seconds
          call.reported_at = time
          return call
        end
        return unless call.incoming? || (call.state == "ended" && !call.duration && state != "ended")
        call.leave_ringing(state)
        call.reported_at = time
        call.duration = seconds
        return call
      end
      return if state == "incoming" && now - time >= LIFETIME
      return unless [true, false].include?(event["video"])
      path = event["thread_path"]
      path = nil unless network == "messenger" && CallHistory.messenger_path?(path)
      chat = event["chat"]
      chat = nil unless chat.is_a?(String) && chat.bytesize.between?(1, 512) && !chat.match?(/[[:cntrl:]]/)
      name = event["name"].is_a?(String) ? Communicator.label(event["name"]) : ""
      voice = state == "incoming" && voice_offer?(network, event)
      group = event["group"] == true
      rejectable = state == "incoming" && !group && event["rejectable"] == true && (network != "messenger" || voice)
      store(Entry.new(SecureRandom.hex(12), network, id, chat, name, event["video"],
        time, state, rejectable, path, event["muted"] == true, false, voice, seconds, time, nil, group))
    end

    private

    def voice_offer?(network, event)
      CallHistory.voice_offer?(network, event["voice"], event["video"], event["group"])
    end

    def store(entry)
      if @entries.size >= LIMIT
        oldest = @entries.find { |_, old| !old.incoming? && old.state != "active" }
        return unless oldest
        @entries.delete(oldest.first)
      end
      @entries[[entry.network, entry.id]] = entry
    end
  end

  # Outgoing calls use the conference theme sound, independently of the
  # incoming ringtone and its output device. Never take over Elten's player.
  class CallRingback
    def initialize(diagnostics, output)
      @diagnostics, @output = diagnostics, output
    end

    def update
      return if @failed
      stage = :update
      volume = Configuration.volume.to_f / 200.0
      return close if !Configuration.soundthemeactivation || !volume.positive? || EltenAPI::UI.calls_muted?
      if @player
        stage = :volume
        @player.volume = volume if volume != @volume
      else
        stage = :open_output
        data = getsound("calling")
        raise Failure.new(:unavailable) unless data && !data.empty?
        device = AudioDevices.outputs.fetch(@output) if @output
        @player = Sound.new(loop: true, stream: data, output_device: device)
        raise Failure.new(:unavailable) unless @player.opened?
        stage = :volume
        @player.volume = volume
        stage = :playback
        @player.play
      end
      @volume = volume
    rescue StandardError => e
      @diagnostics.detail(:call_ringback, :error, audio_stage: stage, error: e)
      close
      failed(e)
    end

    def close
      player, @player = @player, nil
      player&.close
    rescue StandardError => e
      @diagnostics.detail(:call_ringback, :error, audio_stage: :close, error: e)
      failed(e)
    end

    private

    def failed(error)
      @diagnostics.record(:ringtone, :error, error: error) unless @failed
      @failed = true
    end
  end

  module RingtonePlayback
    private

    def ringtone_level
      level = readconfig("SoundCard", "RingtoneVolume", "100").to_i.clamp(0, 100)
      Configuration.volume.to_f / 200.0 * level / 100.0
    end

    def ringtone_player(tone, sounds, preview: false, stream: nil)
      if stream
        data = stream.dup
      elsif tone == "ringing" || sounds.events.key?(tone)
        data = getsound(tone)
        raise Failure.new(:unavailable) if !data || data.empty?
      else
        file = tone
      end
      return open_call_sound(file, data) unless preview

      # Elten's incoming-call helper always loops. For a single preview use
      # the same named output, falling back to Elten's device as it does.
      name = readconfig("SoundCard", "RingtoneDevice", "")
      unless name.empty?
        begin
          device = Sound.output_devices.find { |output| output.enabled? && output.name == name }
          return Sound.new(file, stream: data, output_device: device) if device
        rescue RuntimeError
          # An output may have disappeared while the list was open.
        end
      end
      Sound.new(file, stream: data)
    end
  end

  class CallAlerts
    include RingtonePlayback
    Prompt = Struct.new(:state, :notified, :notice, :preview, :notice_context)

    def initialize(host)
      @host = host
      @prompts = {}
      @missed = {}
    end

    def viewed(key)
      return unless @host.hub.calls.find(key)&.incoming?
      (@prompts[key] ||= Prompt.new).state = :viewed
    end

    # Elten may revoke an item on selection, before it dispatches the action.
    # Check the issued handle and current policy, not the revoked flag.
    def notice_block(call, handle)
      return :muted if call.silent
      now = Time.now.to_i
      if call.incoming?
        return :expired if now - call.time >= CallHistory::LIFETIME
        current = @prompts[call.key]&.notice
      elsif call.state == "missed" && !call.outgoing
        return :expired if now - (call.reported_at || call.time) >= 300
        current, preview = @missed[call.key]
        return :stale_preview if preview && !@host.hub.previews.include?(preview)
      end
      :stale_handle unless current && (!handle || current.equal?(handle))
    end

    def window_closed(key)
      @foreground = nil if @foreground == key
      prompt = @prompts[key]
      # Elten queues the scene. The call may have become temporarily
      # unavailable before its form was shown.
      if prompt&.state == :queued
        prompt.state = nil
        prompt.notified = false unless prompt.notice
      end
    end

    def update(calls, now, new_missed)
      ringing = calls.select { |c| c.incoming? && !c.silent }
      @ringing = ringing.map(&:key)
      audible = EltenAPI::UI.calls_muted? ? [] : ringing.select { |call| @host.hub.ring_call?(call) }
      sound(audible.map(&:network).uniq)
      (@prompts.keys - @ringing).each do |key|
        @foreground = nil if @foreground == key
        prompt = @prompts[key]
        next unless prompt
        # A temporary mute may hide a call the user has already dismissed.
        @prompts.delete(key) unless @host.hub.calls.find(key)&.incoming?
        revoke_prompt(prompt)
      end
      missed = calls.select do |call|
        call.state == "missed" && !call.silent && !call.outgoing && now - (call.reported_at || call.time) <= 300
      end
      visible = missed.map(&:key)
      @missed.delete_if do |key, (notice, preview, context)|
        next false if visible.include?(key) && (!preview || @host.hub.previews.include?(preview))
        MessageNotices.revoke_local(notice, context: context, kind: "missed")
        true
      end
      missed.each do |call|
        next unless new_missed.include?(call.key) && !@missed.key?(call.key)
        body = CallLabels.missed(call.video, false)
        name = @host.hub.caller_name(call, automatic: true)
        body = Language.text("%{name}. %{event}") % { name: name, event: body } unless name.empty?
        issued = nil
        notice = MessageNotices.post_local(@host, body, "missed", title: NETWORKS.fetch(call.network),
          log: @host.hub.diagnostics, network: call.network, context: call.diagnostic_context, preview: !name.empty?,
          sound: @host.hub.sounds.notification(call.network, kind: "missed"),
          action: ["call", call.key], expires_in: 300) { |context| issued = context }
        @missed[call.key] = [notice, (call.network unless name.to_s.empty?), issued]
      end
      ringing.each do |call|
        next unless @ringing.include?(call.key) && call.incoming?
        prompt = @prompts[call.key] ||= Prompt.new
        redacting = prompt.preview && !@host.hub.previews.include?(call.network)
        if redacting
          revoke_prompt(prompt)
          prompt.notified = false
        end
        next if prompt.state
        remaining = call.time + CallHistory::LIFETIME - [now, Time.now.to_i].max
        next unless remaining.positive?
        if show_window(call, prompt)
          revoke_prompt(prompt)
        elsif !prompt.notified && @ringing.include?(call.key)
          notify_ringing(call, prompt, remaining, quiet: redacting)
        end
      end
    end

    private

    def notify_ringing(call, prompt, remaining, quiet: false)
      # A busy keyboard or modal form only delays the window. Keep one
      # actionable notification even if posting it re-enters the event loop.
      prompt.notified = true
      body = call.video ? Language.text("Incoming video call") : Language.text("Incoming voice call")
      name = @host.hub.caller_name(call, automatic: true)
      prompt.preview = !name.empty?
      body = Language.text("%{name}. %{event}") % { name: name, event: body } if prompt.preview
      notice = MessageNotices.post_local(@host, body, "ring", quiet: quiet, title: NETWORKS.fetch(call.network), sound: nil,
        log: @host.hub.diagnostics, network: call.network, context: call.diagnostic_context, preview: prompt.preview,
        action: ["call", call.key], expires_in: [remaining, CallHistory::LIFETIME].min) { |ctx| prompt.notice_context = ctx }
      if @ringing.include?(call.key) && @foreground != call.key
        prompt.notice = notice
      else
        MessageNotices.revoke_local(notice, context: prompt.notice_context, kind: "ring")
      end
    end

    def revoke_prompt(prompt)
      notice, prompt.notice = prompt.notice, nil
      prompt.preview = false
      MessageNotices.revoke_local(notice, context: prompt.notice_context, kind: "ring") if notice
      prompt.notice_context = nil
    end

    def show_window(call, prompt)
      return false if @foreground || @opening || !@host.hub.call_window?(call)
      return false if $recording || Conference.opened? || call_window_active? || modal_interaction_active? ||
        scene_restart_requested? || !keyboard_input_idle?
      # Inserting a scene can pump the event loop before it returns.
      prompt.state = :queued
      @opening = @foreground = call.key
      begin
        @host.open(["incoming", call.key])
      ensure
        @opening = nil
      end
      true
    rescue StandardError => e
      @foreground = nil if @foreground == call.key
      prompt.state = :failed
      log = @host.hub.diagnostics
      log.detail(:call_window, :open_failed, context: call.diagnostic_context, network: call.network, error: e)
      log.record(:calls, :error, network: call.network, error: e)
      false
    end

    def stop_sound
      player, @player = @player, nil
      @tone = nil
      player&.close
    end

    def sound(networks)
      stage = :update
      if networks.empty? || !Configuration.volume.to_f.positive?
        @source = nil
        stage = :close
        return stop_sound
      end
      sounds = @host.hub.sounds
      volume = ringtone_level
      source = [networks, sounds, Configuration.soundthemeactivation, volume]
      return if @source == source
      @source = source
      stage = :close
      return stop_sound if volume.zero?
      stage = :open_output
      tone = networks.lazy.map { |network| sounds.ringtone(network) }.find do |choice|
        choice && sounds.audible?(choice)
      end
      unless tone == @tone
        stage = :close
        stop_sound
      end
      return unless tone
      starting = !@player
      if starting
        stage = :open_output
        @player = ringtone_player(tone, sounds)
        @tone = tone
      end
      stage = :volume
      @player.volume = volume
      return unless starting
      stage = :playback
      raise Failure.new(:unavailable) unless @player.opened?
      @player.play
    rescue StandardError => e
      network = networks.first if networks.one?
      @host.hub.diagnostics.detail(:call_ringtone, :error, network: network, audio_stage: stage, error: e)
      stop_sound
      @host.hub.diagnostics.record(:ringtone, :error, network: network, error: e)
    end
  end

  module PhoneCalls
    attr_reader :calls, :call_notifications, :window_modes, :group_calls

    def call_viewed(key)
      @call_alerts.viewed(key)
    end

    def call_window_closed(key)
      @call_alerts.window_closed(key)
    end

    def restore_window?(network)
      mode = @window_modes.fetch(network)
      mode == "restore" || (mode == "elten" && Configuration.showwindowonincomingcall == true)
    end

    def ring_call?(call)
      return true unless call.group
      mode = @group_calls.fetch(call.network)
      mode == "ring" || (mode == "elten" && Configuration.incominggroupcalls == :ring)
    end

    def call_window?(call)
      return false unless call&.incoming? && !call.silent && ring_call?(call) && call_alert_enabled?(call)
      return false if @operation || @pairing || live_call? || EltenAPI::UI.calls_muted?
      # A group call can have a window inside Elten without restoring the
      # application over another window. Keep the notification until focus returns.
      restore_window?(call.network) || (call.group && Communicator.foreground?)
    end

    def caller_name(call, automatic: false)
      return "" if automatic && !@previews.include?(call.network)
      name = call_chat(call)&.title.to_s
      name.empty? ? call.name.to_s : name
    end

    def call_chat(call)
      return unless call.chat
      return @inbox.known_chats[call.chat_key] if call.chat_key
      @inbox.known_chats.values.find { |chat| chat.account.network == call.network && chat.id == call.chat }
    end

    def handoff_source(chat, invitation = nil)
      return unless connected? && !live_call?
      if invitation
        return unless invitation.incoming? && @calls.find(invitation.key).equal?(invitation)
        network = invitation.network
      else
        current = @inbox.chats[chat.key] if chat
        return unless current && current.account == chat.account && current.title == chat.title &&
          current.group == chat.group && !current.readonly
        network = chat.account.network
      end
      source = @source.for_network(network)
      return if invitation&.chat_key && (!source.respond_to?(:account) || !invitation.belongs_to?(source.account))
      source if source.respond_to?(:call_handoff?) && source.call_handoff?(chat, invitation)
    end

    def handoff_call(source, chat, invitation)
      check_session
      tick_calls if invitation
      raise Failure.new(:unavailable) unless source && source.equal?(handoff_source(chat, invitation))
      path = perform(nil) { |token| source.call_handoff(chat, invitation, token) }
      tick_calls if invitation
      raise Failure.new(:unavailable) unless source.equal?(handoff_source(chat, invitation))
      path
    end

    def tick_calls
      now = Time.now.to_i
      missed = []
      if connected?
        NETWORKS.each_key do |network|
          source = @source.for_network(network)
          next unless source.respond_to?(:drain_calls)
          begin
            source.drain_calls.each do |event|
              changed = @calls.receive(network, event, now)
              if changed
                state = DiagnosticTrace::ENUMS[:call_state].find { |item| item.to_s == event["state"] }
                @diagnostics.detail(:call_offer, :ok, network: network, context: changed.diagnostic_context,
                  call_state: state, kind: changed.video ? :video : :voice, group: changed.group,
                  ready: changed.voice_offer?, muted: changed.silent) { |context| changed.diagnostic_context ||= context }
              end
              if network == "messenger" && changed&.incoming?
                @diagnostics.with_context(changed.diagnostic_context) do
                  @diagnostics.record(:ms_incoming, changed.video ? :incoming_video : :incoming_voice)
                end
              end
              if changed&.chat && source.respond_to?(:account) && source.account
                changed.chat_key ||= [network, source.account.id, changed.chat].freeze
              end
              if changed && (changed.incoming? || changed.state == "missed")
                blocked = changed.silent ? :muted : call_alert_block(changed)
                blocked ||= :expired if changed.state == "missed" && now - changed.reported_at > CallHistory::LIFETIME + 10
                MessageNotices.trace(@diagnostics, :notice_decision, :skipped, context: changed.diagnostic_context,
                  network: network, kind: changed.alert_kind, reason: blocked) if blocked
              end
              missed << changed.key if changed&.state == "missed" && now - changed.reported_at <= CallHistory::LIFETIME + 10
            end
          rescue StandardError => e
            @diagnostics.record(:calls, :error, network: network, error: e)
          end
        end
      end
      @calls.expire(now) do |call|
        @diagnostics.detail(:call_offer, :stopped, network: call.network, context: call.diagnostic_context,
          call_state: :ended, call_block: :stale_invitation, timeout_ms: CallHistory::LIFETIME * 1000)
      end
      update_call_alerts(now, missed)
    end

    def reject_source(call)
      return unless call&.incoming? && call.rejectable && @calls.find(call.key).equal?(call)
      client = @source&.for_network(call.network)
      return if call.chat_key && (!client.respond_to?(:account) || !call.belongs_to?(client.account))
      if call.network == "messenger"
        client if client.is_a?(Messenger) && client.voice_target?(call_chat(call), call)
      else
        client if client.respond_to?(:reject_call)
      end
    end

    def call_action(key, action)
      check_session
      tick_calls
      call = @calls.find(key)
      @diagnostics.with_context(call&.diagnostic_context || Diagnostics.current) do
        @diagnostics.action(:calls, surface: :call, network: call&.network, call_action: action, incoming: true) do
          apply_call_action(call, action)
        end
      end
    end

    private

    def apply_call_action(call, action)
      unless call&.incoming?
        @diagnostics.detail(:call_request, :stale, call_block: :stale_invitation)
        raise Failure.new(:unavailable)
      end
      case action
      when :silence
        call.silent = true
      when :reject
        client = reject_source(call)
        unless client
          @diagnostics.detail(:call_request, :unavailable, call_block: :unsupported)
          raise Failure.new(:unavailable)
        end
        chat = call_chat(call)
        perform(nil, timeout: 10) do |token|
          @diagnostics.track(:reject_call, network: call.network) do
            call.network == "messenger" ? client.reject_voice(chat, call, token) : client.reject_call(call.id, token)
          end
        end
        call.leave_ringing("declined") if call.incoming?
      end
      update_call_alerts
    end

    def clear_calls(networks = NETWORKS.keys)
      @calls.remove(networks)
      update_call_alerts
    end

    def call_alert_enabled?(call)
      !call_alert_block(call)
    end

    def call_alert_block(call)
      return :disabled unless @notifications.allow?(call.network, call.alert_kind)
      chat = call_chat(call)
      return :muted if chat&.muted
      return (@inbox.hidden?(chat.key) ? :hidden : nil) if chat
      client = @source&.for_network(call.network)
      account = client.account if client.respond_to?(:account)
      :hidden if account && call.chat && @inbox.hidden?([call.network, account.id, call.chat])
    end
    private :call_alert_block

    def update_call_alerts(now = Time.now.to_i, missed = [])
      active = @calls.list.select do |call|
        (call.incoming? || call.state == "missed") && call_alert_enabled?(call)
      end
      @call_alerts.update(active, now, missed)
    rescue StandardError
      @diagnostics.record(:calls, :error)
    end
  end
end
