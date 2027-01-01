module Communicator
  module ConnectionRoutes
    DEFAULT_ROUTES = { "whatsapp" => "direct", "telegram" => "direct", "messenger" => "direct" }.freeze

    attr_reader :routes, :wa_auto, :ms_auto

    def direct_available?(network)
      DEFAULT_ROUTES.key?(network)
    end

    def direct?(network)
      @configured.include?(network) && @routes[network] == "direct" && direct_available?(network)
    end

    def beeper_networks
      (@configured & BEEPER_NETWORKS).select { |key| @routes[key] == "beeper" }
    end

    def pending_beeper
      beeper_networks - (beeper? ? @source.via_beeper : [])
    end

    def extend_beeper
      check_session
      enabled = pending_beeper
      raise Failure.new(:unavailable) unless beeper? && enabled.any?
      client = @source.beeper
      limit = @inbox.limit
      result = perform(Language.text("Retrieving selected Beeper Desktop accounts")) do |token|
        client.snapshot(enabled, limit, token)
      end
      attach_beeper(client, result, enabled)
    rescue Failure => e
      record_failure(enabled, e.reason) if client && beeper? && @source.beeper.equal?(client)
      raise
    end

    def connected_network?(network)
      connected? && !!@source.for_network(network)
    end

    def connection_failure(network)
      @inbox.errors.assoc(network)&.last || @connection_failures[network] || (@blocked_sessions[network] if direct?(network))
    end

    # A cheap snapshot for UI timers. Only rebuild labels (including checks
    # for saved sessions) when a connection or a pending recovery changes.
    def connection_state
      [@generation, @configured, @routes, whatsapp?, messenger?, resuming_whatsapp?, resuming_messenger?,
        messenger_needs_pin?, NETWORKS.keys.map do |network|
          [connected_network?(network), waiting_to_resume?(network), connection_failure(network), partial_beeper_account?(network)]
        end]
    end

    private

    def initial_routes(settings)
      raw = settings["routes"]
      if legacy_settings?
        raw = {} unless raw.is_a?(Hash)
        if Array(settings["enabled"]).include?("messenger")
          # Messenger originally ran through Beeper before route selection existed.
          raw = { "messenger" => "beeper" }.merge(raw)
        elsif raw["messenger"] == "beeper"
          # Older builds saved Beeper even when Messenger had never been enabled.
          raw = raw.except("messenger")
        end
      end
      # Missing keys in a newly opened profile belong to its own defaults.
      # Only edits within a profile may inherit its previous route choices.
      normalise_routes(raw, current: DEFAULT_ROUTES)
    end

    def normalise_routes(raw, current: @routes)
      raw = {} unless raw.is_a?(Hash)
      DEFAULT_ROUTES.to_h do |network, fallback|
        allowed = direct_available?(network) ? %w[direct beeper] : %w[beeper]
        fallback = current.fetch(network, fallback) unless raw.key?(network)
        [network, allowed.include?(raw[network]) ? raw[network].dup.freeze : fallback]
      end.freeze
    end

    def record_failure(networks, reason)
      networks.each { |key| @connection_failures[key] = reason }
      @inbox.invalidate
    end

    def change_routes(removed)
      cancel_poll
      cancel_reads(removed)
      clear_recipients
      @generation += 1
      self.active = nil if @active && removed.include?(@active.first)
      if connected?
        remaining = @source.keep_routes(beeper_networks, @diagnostics) { |network| direct?(network) }
        @source = remaining.empty? ? nil : remaining
      end
      @connection_failures.delete_if { |key, _| removed.include?(key) }
      @inbox.reconfigure(@configured, removed)
      @drafts.delete_if { |key, _| removed.include?(key.first) }
      notice_keys.each { |key| revoke(key) if removed.include?(key.first) }
      @next_poll = 0
    end
  end
end
