module Communicator
  module MessengerConnection
    class RetryLogin < Failure
    end

    def messenger?
      connected? && !@source.messenger.nil?
    end

    def direct_messenger?(chat)
      direct_network(chat) == "messenger"
    end

    def saved_messenger?
      Messenger.saved?(@host)
    end

    def messenger_needs_pin?
      messenger? && @source.messenger.needs_pin
    end

    def forget_messenger
      forget_saved_session("messenger", Language.text("Removing the local Messenger session"))
    end

    def restore_messenger_history(pin)
      check_session
      raise Failure.new(:unavailable) unless messenger_needs_pin?
      client = @source.messenger
      perform(Language.text("Opening the Messenger backup. Press Escape to cancel."), timeout: 55) do |token|
        client.restore_history(pin, token)
      end
      @next_poll = 0
      true
    ensure
      Secrets.erase(pin)
    end

    def connect_messenger(client = nil)
      version = check_session
      if messenger? || @operation || @pairing || resuming_messenger?
        AuthenticationTrace.reject_start(@diagnostics, "messenger", :busy)
      end
      unless @session && direct?("messenger")
        AuthenticationTrace.reject_start(@diagnostics, "messenger", :unavailable, @session ? :unavailable : :no_session)
      end
      cancel_messenger_resume
      profile = Messenger.profile
      saved = saved_messenger?
      log = @diagnostics
      log.begin_attempt
      log.track(:ms_keys) { SessionFiles.check_key_store } if Communicator.linux?
      client ||= new_messenger_client
      @pairing = client
      step = perform(Language.text("Connecting to Messenger. Press Escape to cancel."), timeout: 65) do |token|
        client.start(profile, saved, token)
      end
      18.times do
        break if step["step"] == "ready"
        input = yield step
        begin
          raise Failure.new(:interrupted) unless version == check_session && @pairing.equal?(client)
          unless input && step["step"] != "browser"
            log.record(:ms_confirm, input ? :browser_required : :interrupted)
            if saved && step["step"] == "browser" && version == @generation
              record_failure(["messenger"], :browser_required)
              connection_stopped("messenger", :browser_required)
            end
            return false
          end
          step = perform(Language.text("Confirming sign-in. Press Escape to cancel."), timeout: 85) do |token|
            client.advance(step, input, token)
          end
        rescue Failure => e
          if !saved && step["step"] == "credentials" && [:credentials, :rejected, :offline, :timeout, :service].include?(e.reason)
            raise RetryLogin.new(e.reason)
          end
          raise
        ensure
          values = input.is_a?(Hash) ? input.values : [input]
          values.each { |value| Secrets.erase(value) }
        end
      end
      raise Failure.new(:unsupported) unless step["step"] == "ready"
      limit = @inbox.limit
      page = perform(Language.text("Retrieving Messenger conversations")) { |token| client.snapshot(["messenger"], limit, token) }
      raise Failure.new(:interrupted) unless version == check_session && @pairing.equal?(client)
      attach_direct("messenger", client, page)
      log.record(:session, :ready)
      true
    rescue Failure => e
      if log && version == @generation && e.reason != :interrupted
        record_failure(["messenger"], e.reason)
        connection_stopped("messenger", e.reason) if saved && ConnectionProblems::AUTH_FAILURES.include?(e.reason)
      end
      raise
    ensure
      log&.preserve_login
      if client && @pairing.equal?(client)
        @pairing = nil
        Connections.close_client(client, log) unless messenger? && @source.messenger.equal?(client)
      end
    end
  end
end
