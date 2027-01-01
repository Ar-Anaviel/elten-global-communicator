require "socket"

module Communicator
  # Signals only shorten existing timers. They never authorise a login,
  # re-enable a cancelled session or reset its retry counter.
  module ResumeSignals
    private

    def reset_resume_signals
      @resume_probe&.cancel
      @resume_probe&.close
      @resume_probe = @resume_interfaces = @resume_last_tick = @resume_next_probe = nil
    end

    def resume_network_recovered(network)
      advance_resumes(:network_restored, except: network)
    end

    def advance_resumes(reason, except: nil)
      now = monotonic
      @resumes.each do |key, state|
        next unless state.retry_at && key != except && state.revision == @session_revision
        # A flapping interface or a repeatedly recovering peer must not
        # bypass backoff on every tick. Keep the original deadline if sooner.
        due = [now, state.earliest_retry, @resume_signal_after.fetch(key, now)].max
        next unless due < state.retry_at
        state.retry_at = due
        @resume_signal_after[key] = due + 60
        @diagnostics.detail(:session_state, :resumed, network: key, context: state.context,
          phase: :retry, reason: reason, delay_ms: ((due - now) * 1000).round, attempts: state.retries)
      end
    end

    def resume_wall_time = Time.now.to_f

    def tick_resume_signals
      unless @resumes.any? { |_, state| state.retry_at && state.retries > 1 }
        reset_resume_signals if @resume_last_tick
        return
      end
      # Some systems pause CLOCK_MONOTONIC during suspend. Use a long gap
      # in the app timer as a hint only, keeping deadlines monotonic.
      wall = resume_wall_time
      advance_resumes(:wake) if @resume_last_tick && wall - @resume_last_tick >= 30
      @resume_last_tick = wall
      if @resume_probe
        return unless @resume_probe.done?
        result = @resume_probe.take
        @resume_probe.close
        @resume_probe = nil
        if result && !result.error && result.value
          current = result.value
          advance_resumes(:network_restored) if @resume_interfaces && !(current - @resume_interfaces).empty?
          @resume_interfaces = current
        end
      end
      now = monotonic
      return if @operation || @pairing || @resumes.any? { |_, state| state.task }
      return if @resume_next_probe && now < @resume_next_probe
      return unless @resumes.any? { |_, state| state.retry_at && state.retry_at > now + 5 }
      @resume_next_probe = now + 5
      @resume_probe = EltenAPI::Tasks.start(timeout: 3) { resume_interfaces }
    rescue EltenAPI::Tasks::Busy
      # Session workers take priority. The normal timer remains armed.
    end

    def resume_interfaces(addresses = nil)
      # Enumerate local addresses off the UI thread, without DNS or test
      # traffic. Only process-local hashes survive this call, never in logs.
      (addresses || Socket.ip_address_list).filter_map do |address|
        if address.ipv4?
          next if address.ipv4_loopback? || address.ipv4_multicast? || address.ip_address.start_with?("169.254.", "0.")
        elsif address.ipv6?
          next if address.ipv6_loopback? || address.ipv6_linklocal? || address.ipv6_unspecified? || address.ipv6_multicast?
        else
          next
        end
        address.ip_address.hash
      end.uniq
    rescue SocketError, SystemCallError, NotImplementedError
      nil
    end
  end
end
