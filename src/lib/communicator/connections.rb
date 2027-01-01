module Communicator
  class Connections
    attr_reader :via_beeper

    def initialize(whatsapp: nil, beeper: nil, telegram: nil, messenger: nil, via_beeper: BEEPER_NETWORKS)
      @clients = { whatsapp:, telegram:, messenger:, beeper: }.compact.freeze
      @via_beeper = (beeper ? (via_beeper & BEEPER_NETWORKS) - @clients.keys.map(&:to_s) : []).freeze
    end

    def whatsapp = @clients[:whatsapp]
    def telegram = @clients[:telegram]
    def messenger = @clients[:messenger]
    def beeper = @clients[:beeper]
    def empty? = @clients.empty?

    def direct_client(network)
      @clients[network.to_sym] if NETWORKS.key?(network)
    end

    def for_network(network)
      return beeper if network == "beeper" || @via_beeper.include?(network)
      direct_client(network)
    end

    def accounts
      direct = @clients.except(:beeper).values.filter_map { |client| client.account if client.respond_to?(:account) }
      return direct unless beeper.respond_to?(:snapshot_accounts)
      direct + beeper.snapshot_accounts.select { |account| @via_beeper.include?(account.network) }
    end

    def with(via_beeper: @via_beeper, **clients)
      Connections.new(**@clients.merge(clients), via_beeper:)
    end

    def without(client)
      remaining = @clients.reject { |_, source| source.equal?(client) }
      Connections.new(**remaining, via_beeper: @via_beeper)
    end

    # A failed shutdown must not keep another module connected or leave
    # the previous profile's inbox and notification actions accessible.
    def self.close_client(client, diagnostics)
      client&.close
    rescue StandardError => e
      raise unless diagnostics
      network = case client
      when WhatsApp then "whatsapp"
      when Messenger then "messenger"
      when Telegram then "telegram"
      when Beeper then "beeper"
      end
      diagnostics.record(:session, :connection_cleanup_failed, network: network, error: e)
    end

    def keep_routes(via_beeper, diagnostics = nil)
      via_beeper = @via_beeper & via_beeper
      beeper.retain_networks(via_beeper) if beeper.respond_to?(:retain_networks)
      remaining = @clients.select { |key, _| key == :beeper ? via_beeper.any? : yield(key.to_s) }
      @clients.except(*remaining.keys).each_value { |client| Connections.close_client(client, diagnostics) }
      Connections.new(**remaining, via_beeper:)
    end

    def close(diagnostics = nil)
      @clients.each_value { |client| Connections.close_client(client, diagnostics) }
    end

    def snapshot(networks, limit, token, active: nil, held_beeper: nil)
      pages = []
      failures = []
      @clients.each do |key, source|
        direct = key != :beeper
        selected = networks & (direct ? [key.to_s] : @via_beeper)
        next if selected.empty?
        token.raise_if_cancelled!
        pages << if !direct && held_beeper
          held_beeper
        elsif direct && active && selected.include?(active.first)
          source.snapshot(selected, limit, token, active: active)
        else
          source.snapshot(selected, limit, token)
        end
      rescue Failure => e
        # A 400/403 from one Telegram chat does not invalidate the account.
        reason = key == :telegram && [:rejected, :denied].include?(e.reason) ? :td_chats : e.reason
        selected.each { |network| failures << [network, reason] }
      end
      raise Failure.new(failures.first.last) if pages.empty? && failures.any? && failures.map(&:last).uniq.one?
      Snapshot.new(pages.flat_map(&:chats), failures + pages.flat_map(&:errors), pages.any?(&:more),
        pages.flat_map(&:reaction_events), pages.flat_map(&:missing_accounts))
    end
  end

  module DirectConnection
    def whatsapp?
      connected? && !@source.whatsapp.nil?
    end

    def beeper?
      connected? && !@source.beeper.nil?
    end

    def check_whatsapp
      check_session
      raise Failure.new(:busy) if @operation || @pairing
      probe = new_whatsapp_client
      perform(Language.text("WhatsApp module test"), timeout: 15) { |token| probe.verify_binary(token) }
    ensure
      Connections.close_client(probe, @diagnostics)
    end

    def forget_whatsapp
      forget_saved_session("whatsapp", Language.text("Removing the saved WhatsApp connection"))
    end

    def manual_whatsapp_login
      raise Failure.new(:busy) if resuming_whatsapp?
      cancel_whatsapp_resume
    end

    def pair_whatsapp(phone, client = nil, remember: false, restore: false)
      version = check_session
      if @operation || @pairing || whatsapp? || resuming_whatsapp?
        AuthenticationTrace.reject_start(@diagnostics, "whatsapp", :busy)
      end
      unless @session && direct?("whatsapp")
        AuthenticationTrace.reject_start(@diagnostics, "whatsapp", :unavailable, @session ? :unavailable : :no_session)
      end
      manual_whatsapp_login
      log = @diagnostics
      log.begin_attempt
      log.track(:wa_save) { SessionFiles.check_key_store } if Communicator.linux? && (remember || restore)
      client ||= new_whatsapp_client
      @pairing = client
      profile = WhatsApp.profile if remember || restore
      if restore
        perform(Language.text("Resuming WhatsApp"), timeout: 45) { |token| client.restore(profile, token) }
      else
        # Keep ownership even when perform rejects a late result after
        # an Elten login change. Do not retain the code during pairing.
        code = nil
        begin
          perform(Language.text("Retrieving the WhatsApp code"), timeout: 45) do |token|
            code = client.request_code(phone, token, profile: profile)
            true
          end
          return false unless yield code
        ensure
          Secrets.erase(code)
        end
      end
      raise Failure.new(:interrupted) unless version == check_session && @pairing.equal?(client)
      limit = @inbox.limit
      result = perform(Language.text("Waiting for WhatsApp to connect. Press Escape to cancel."), timeout: 65) do |token, progress|
        snapshot = client.initial_snapshot(limit, token, progress: progress, pairing: remember && !restore)
        token.raise_if_cancelled!
        client.remember(profile, token) if remember && !restore
        snapshot
      end
      attach_direct("whatsapp", client, result)
      log.record(:session, :ready)
      true
    rescue Failure => e
      if log && version == @generation
        if code && remember && !saved_whatsapp?
          if client.pairing_confirmed?
            record_failure(["whatsapp"], :wa_unsaved)
            raise Failure.new(:wa_unsaved)
          elsif [:offline, :timeout, :expired, :interrupted].include?(e.reason)
            log.record(:wa_paired, e.reason, error: e)
            reason = e.reason == :offline ? :wa_pair_offline : :wa_unconfirmed
            log.detail(:auth_state, reason, network: :whatsapp, auth_field: :session, phase: :response)
            record_failure(["whatsapp"], reason)
            raise Failure.new(reason)
          end
        end
        record_failure(["whatsapp"], e.reason)
        connection_stopped("whatsapp", e.reason) if restore && ConnectionProblems::MANUAL_RECOVERY.include?(e.reason)
      end
      raise
    ensure
      log&.preserve_login
      if client && @pairing.equal?(client)
        @pairing = nil
        Connections.close_client(client, log) unless whatsapp? && @source.whatsapp.equal?(client)
      end
    end

    def leave_whatsapp
      check_session
      return unless whatsapp?
      raise Failure.new(:busy) if @operation || @pairing
      cancel_whatsapp_resume
      current = @source.whatsapp
      # Persist the opt-out before asking a helper that may be offline or
      # interrupted to destroy the session. Preserve the user's preference
      # for future pairings only after removal has been confirmed.
      if @wa_auto && saved_whatsapp?
        begin
          configure(@configured, @visible, @notifying, wa_auto: false)
          suspended = true
        rescue StandardError
          # A read-only settings file must not prevent removal of the keys.
          @wa_auto = false
          @diagnostics.record(:wa_logout, :storage)
        end
      end
      cache = @media_cache
      perform(Language.text("Unlinking the device from WhatsApp")) { |token| current.logout(token) }
      cleared = clear_session_media(cache, "whatsapp")
      raise Failure.new(:storage) if saved_whatsapp?
      if suspended
        configure(@configured, @visible, @notifying, wa_auto: true)
      end
      cleared
    ensure
      detach("whatsapp") if current && whatsapp? && current.equal?(@source.whatsapp)
    end

    def detach(network, reason = nil)
      leaving = @source.for_network(network) if connected?
      removed = leaving ? @configured.select { |key| @source.for_network(key).equal?(leaving) } : [network]
      clear_retained_drafts(removed) unless reason == :offline
      return unless leaving
      finish_live_call(@live_session, failure: reason) if live_call? && @live_session.source.equal?(leaving)
      remaining = @source.without(leaving)
      cancel_schedule_work(removed)
      cancel_poll
      cancel_reads(removed)
      removed.each { |key| cancel_resume(key) if @resumes.key?(key) && direct?(key) }
      clear_calls(removed)
      record_failure(removed, reason) if reason
      clear_recipients if @recipient_client.equal?(leaving)
      Connections.close_client(leaving, @diagnostics)
      @generation += 1
      remember_notice_boundaries(removed, reason)
      suspend_drafts(removed) if reason == :offline
      @inbox.reconfigure(@inbox.enabled, removed)
      self.active = nil if @active && removed.include?(@active.first)
      @source = remaining.empty? ? nil : remaining
      @drafts.delete_if { |key, _| !remaining.for_network(key.first) }
      removed.each do |key|
        @connection_delays.delete(key)
        if !reason
          clear_connection_problem(key)
        elsif reason != :offline || !schedule_resume(key, reason)
          connection_stopped(key, reason)
        end
      end
      unless @source
        clear_recipients
        @diagnostics.record(:session, reason || :disconnected)
        @inbox.reset_session
        @inbox.enable(@configured)
        revoke_all
        return
      end
      keep = @inbox.chats.values.select { |chat| @source.for_network(chat.account.network) }
      apply(Snapshot.new(keep, @inbox.errors.reject { |key, _| removed.include?(key) }, false))
      @next_poll = 0
    end

    private

    def attach_direct(network, client, result)
      clear_retained_drafts([network], keep_account: client.account) if client.respond_to?(:account)
      sources = (@source || Connections.new).with(network.to_sym => client)
      attach(sources, result, [network])
    end

    def attach_beeper(client, result, networks)
      sources = @source || Connections.new
      attach(sources.with(beeper: client, via_beeper: sources.via_beeper | networks), result, networks)
    end

    def attach(sources, result, networks)
      cancel_poll
      if connected?
        replaced = networks.select do |network|
          current = @source.for_network(network)
          current && !current.equal?(sources.for_network(network))
        end
        cancel_reads(replaced)
      end
      clear_calls(networks)
      keep = @inbox.chats.values.reject { |chat| networks.include?(chat.account.network) }
      errors = @inbox.errors.reject { |network, _| networks.include?(network) }
      networks.each do |network|
        restored = @connection_failures.delete(network)
        next if result.errors.assoc(network)
        resume_network_recovered(network) if restored
        clear_connection_problem(network, direct_session: direct?(network))
      end
      unless connected?
        @inbox.hidden_store = HiddenChats.new(@host, @settings_path, diagnostics: @diagnostics) { @source if connected? }
      end
      @source = sources
      # Even an empty snapshot replaces the account's connection actions.
      @inbox.invalidate
      apply(Snapshot.new(keep + result.chats, errors + result.errors, result.more || @inbox.more?, [], result.missing_accounts))
    end
  end
end
