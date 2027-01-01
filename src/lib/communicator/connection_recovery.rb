module Communicator
  module ConnectionRecovery
    def self.whatsapp_stop(reason)
      case reason
      when :wa_replaced then Language.text("Another connection has taken over this WhatsApp session. Close the other connection before resuming here.")
      when :wa_outdated then Language.text("WhatsApp no longer supports this version of the client. Check for an EGK update.")
      when :wa_ban then Language.text("WhatsApp has temporarily restricted this account. Check the restriction in WhatsApp before reconnecting.")
      when :wa_refused then Language.text("WhatsApp refused the connection without confirming a logout. Check the account in WhatsApp before reconnecting.")
      end
    end

    def self.description(problem)
      return Communicator.telegram_sim_prompt if problem.mode == :sim
      return Language.text("Connection lost. Automatic reconnection is still in progress.") if problem.mode == :retrying
      return Language.text("EGK has been unable to refresh conversations for at least a minute. It will keep trying.") if problem.mode == :refresh
      return Language.text("Some accounts are no longer available through Beeper Desktop. Check their status in Beeper Desktop. Other accounts remain connected.") if problem.missing_ids
      return Language.text("Beeper Desktop is no longer providing this account. Check the account in Beeper Desktop.") if problem.mode == :account
      if problem.route == "beeper"
        return Language.text("Access to Beeper Desktop has expired or been revoked. Authorise EGK again.") if ConnectionProblems::AUTH_FAILURES.include?(problem.reason)
        return Language.text("Lost connection to Beeper Desktop. Check whether it is running and reconnect.")
      end
      case problem.reason
      when *WhatsAppPipe::STOP_REASONS then whatsapp_stop(problem.reason)
      when :expired
        problem.key == "whatsapp" ? Language.text("This device is no longer linked. Pair WhatsApp again.") : Language.text("Your session has expired or been revoked. Sign in again.")
      when :credentials, :rejected then Language.text("The service rejected the saved sign-in details. Sign in again.")
      when :denied then Language.text("The service rejected the connection. Check your account before signing in again.")
      when :browser_required then Language.text("Meta requires identity verification. Verify your identity on Facebook, then reconnect.")
      when :account_suspended then Language.text("Meta suspended the account. Check your account on Facebook.")
      when :rate_limited then Language.text("The service has limited sign-in attempts. Try again later.")
      when :missing_file then Language.text("The saved session is missing. Sign in again.")
      when :storage, :td_storage, :secret_tool then Language.text("EGK could not read or save the session. Check the technical log.")
      when :encryption then Language.text("The connection to encrypted Messenger conversations failed. Reconnect to Messenger.")
      when :offline then Language.text("Connection lost. Reconnect to receive messages.")
      else Language.text("EGK could not restore the connection. Check the technical log.")
      end
    end

    private

    def review_connection_problems(reviewed)
      return if @hub.live_call?
      @hub.connection_problems.each do |problem|
        break if @hub.live_call?
        next if reviewed[problem.key].equal?(problem) || !@hub.current_problem?(problem)
        reviewed[problem.key] = problem
        recover_connection(problem)
      end
    end

    def recover_connection(problem, notification: nil)
      return unless @hub.current_problem?(problem)
      key = problem.key
      header = Language.text("%{service}. %{reason}") % { service: NETWORKS.fetch(key), reason: ConnectionRecovery.description(problem) }
      action, label = recovery_action(problem)
      parent = notification if @hub.diagnostics.active_context?(notification)
      @hub.diagnostics.detail(:connection_alert, :review, network: key, phase: :before, alert_type: problem.mode,
        reason: problem.reason, trigger: notification ? :click : :open, context: parent)
      choice = choose_index([label, Language.text("Remind me next time I open EGK"), Language.text("Dismiss this alert")], header: header)
      return unless @hub.current_problem?(problem)
      result = { 0 => :confirmed, 2 => :cancelled }.fetch(choice, :skipped)
      @hub.diagnostics.detail(:connection_alert, result, network: key, phase: :response,
        alert_type: problem.mode, reason: problem.reason, action: action)
      case choice
      when 0
        return @hub.retry_now(problem) if action == :retry_now
        return unless prepare_sign_in(problem)
        dispatch(action)
      when 2
        @hub.dismiss_problem(problem)
      end
    rescue Failure => e
      alert(connection_error(key, e.reason))
    end

    def recovery_action(problem)
      case problem.mode
      when :retrying then return [:retry_now, Language.text("Try reconnecting now")]
      when :refresh, :account, :sim then return [:refresh, Language.text("Refresh conversations")]
      end
      if problem.route == "beeper"
        return [@hub.beeper? ? :extend_beeper : :connect, Language.text("Reconnect")]
      end
      case problem.key
      when "whatsapp"
        return [:about, Language.text("About")] if problem.reason == :wa_outdated
        label = !@hub.saved_whatsapp? || invalid_saved_session?(problem) ? Language.text("Pair WhatsApp again") : Language.text("Resume connection")
        [:pair_whatsapp, label]
      when "messenger"
        label = !@hub.saved_messenger? || invalid_saved_session?(problem) ? Language.text("Sign in again") : Language.text("Reconnect")
        [:connect_messenger, label]
      when "telegram" then [:connect_telegram, Language.text("Connect via TDLib")]
      end
    end

    def invalid_saved_session?(problem)
      problem.mode == :stopped && problem.route == "direct" && [:expired, :credentials, :rejected].include?(problem.reason)
    end

    def confirm_session_removal(key, warning, step = nil, problem: nil)
      owner = @hub.saved_session_owner(key)
      return false unless owner && (step ? confirm_action(warning, step) : confirm(warning))
      return true if owner == @hub.saved_session_owner(key) &&
        (!problem || (@hub.current_problem?(problem) && !@hub.connected_network?(key)))
      step.result = :changed if step
      alert(Language.text("The connection status has changed. Check the current status before continuing."))
      false
    end

    # A notification or a menu choice alone never authorises key removal.
    def prepare_sign_in(problem)
      return true unless invalid_saved_session?(problem)
      key = problem.key
      return true unless key == "whatsapp" && @hub.saved_whatsapp? || key == "messenger" && @hub.saved_messenger?
      revision = @hub.session_revision
      warning = if key == "whatsapp"
        Language.text("To pair WhatsApp again, EGK must remove the saved keys and WhatsApp conversation history from this computer. Remove them and proceed to pairing?")
      else
        Language.text("To sign in again, EGK must remove the saved keys and Messenger conversation history from this computer. Remove them and proceed to sign-in?")
      end
      return false unless confirm_session_removal(key, warning, problem: problem)
      cleared = key == "whatsapp" ? @hub.forget_whatsapp : @hub.forget_messenger
      alert(Language.text("Could not remove all files from the cache. Try again in the media storage settings.")) unless cleared
      revision == @hub.session_revision && @hub.direct?(key) && !@hub.connected_network?(key)
    end
  end
end
