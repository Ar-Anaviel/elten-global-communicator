module Communicator
  def self.use_at_own_risk
    Language.text("You use EGK at your own risk. To the extent permitted by law, the author accepts no liability for the consequences of using unofficial libraries and clients.")
  end

  def self.meta_warning
    Language.text("Meta may block your account temporarily or permanently.")
  end

  def self.beeper_limits
    Language.text("When connected through Beeper, EGK cannot make or receive calls, record or play voice messages, download or send files, or create polls. Conversation history may be incomplete. Muting a conversation in Beeper may leave notifications active in the original app.")
  end

  module ConnectionStatus
    def connection_summary
      return Language.text("All messaging services are disabled") if @hub.configured.empty?
      grouped_status(@hub.configured)
    end

    def grouped_status(networks)
      networks.group_by { |key| brief_status(key) }.map do |detail, keys|
        Language.text("%{names}. %{detail}") % { names: keys.map { |key| NETWORKS.fetch(key) }.join(", "), detail: detail }
      end.join(". ")
    end

    def brief_status(key, reason = @hub.connection_failure(key))
      return Language.text("Connection lost. EGK will try again") if @hub.waiting_to_resume?(key)
      return Language.text("Some accounts are unavailable through Beeper Desktop") if !reason && @hub.partial_beeper_account?(key)
      return Language.text("Connected") if !reason && @hub.connected_network?(key)
      unless @hub.direct?(key)
        case reason
        when :unavailable then return Language.text("No account in Beeper")
        when :offline then return Language.text("Beeper is not responding")
        when :expired, :credentials then return Language.text("Access to Beeper has expired")
        when nil then return @hub.beeper? ? Language.text("Add an account in Beeper") : Language.text("Connect via Beeper Desktop")
        end
      end
      if key == "whatsapp" && @hub.direct?(key)
        return Language.text("Resuming session") if @hub.resuming_whatsapp?
        case reason
        when :wa_replaced then return Language.text("Session in use elsewhere")
        when :wa_outdated then return Language.text("Unsupported client version")
        when :wa_ban then return Language.text("Temporary account restriction")
        when :wa_refused then return Language.text("Connection refused")
        when :wa_unsaved
          return @hub.saved_whatsapp? ? Language.text("Session saved") : Language.text("Pairing confirmed. No saved session")
        when :storage then return Language.text("Problem saving or reading the session")
        when :wa_pair_offline, :wa_unconfirmed
          return @hub.saved_whatsapp? ? Language.text("Session saved") : Language.text("Pairing not confirmed. No saved session")
        when :expired then return @hub.saved_whatsapp? ? Language.text("Session expired") : Language.text("Code or session expired")
        when nil then return @hub.saved_whatsapp? ? Language.text("Session saved") : Language.text("No saved session")
        end
      end
      if key == "messenger" && @hub.direct?(key)
        return Language.text("Resuming session") if @hub.resuming_messenger?
        case reason
        when :credentials, :rejected then return Language.text("Sign-in details rejected")
        when :expired then return Language.text("Session or code expired")
        when :storage then return Language.text("Cannot read or save the session")
        when :invalid_code then return Language.text("Invalid code")
        when :rate_limited then return Language.text("Too many attempts")
        when :account_suspended then return Language.text("Account suspended")
        when :sms_unavailable then return Language.text("SMS code unavailable")
        when :denied then return Language.text("Sign-in not approved")
        when :encryption then return Language.text("Encrypted conversations are not connected")
        when :browser_required then return Language.text("Verify your identity with Meta")
        when :history_pin then return Language.text("Check your history backup PIN")
        when nil then return @hub.saved_messenger? ? Language.text("Session saved") : Language.text("Sign in")
        end
      end
      case reason
      when :elten_login then Language.text("Sign in to Elten")
      when :td_storage then Language.text("Problem with temporary files")
      when :td_state then Language.text("Could not start the sign-in process")
      when :td_account then Language.text("Could not retrieve the profile")
      when :td_chats then Language.text("Could not retrieve the conversation list")
      when :offline then Language.text("The service is not responding")
      when :busy then Language.text("The service is busy")
      when :service then Language.text("Service temporarily unavailable")
      when :timeout then Language.text("Request timed out")
      when nil then Language.text("Sign in")
      else error_text(reason).delete_suffix(".")
      end
    end

    def connection_status
      return Language.text("All messaging services are disabled. Select a module in Settings") if @hub.configured.empty?
      @hub.configured.map { |key| service_status(key) }.join(". ")
    end

    def service_status(key)
      name = NETWORKS.fetch(key)
      reason = @hub.connection_failure(key)
      if @hub.waiting_to_resume?(key)
        detail = Language.text("Connection lost. EGK will try again")
      elsif (key == "messenger" && @hub.resuming_messenger?) || (key == "whatsapp" && @hub.resuming_whatsapp?)
        detail = Language.text("Resuming the saved session")
      elsif reason
        detail = connection_error(key, reason)
      elsif @hub.partial_beeper_account?(key)
        detail = Language.text("Some accounts are unavailable through Beeper Desktop")
      elsif @hub.connected_network?(key)
        detail = @hub.direct?(key) ? Language.text("Connected directly") : Language.text("Connected via Beeper Desktop")
      elsif !@hub.direct?(key)
        detail = @hub.beeper? ? Language.text("Add an account from Beeper Desktop") : Language.text("Connect via Beeper Desktop")
      elsif key == "telegram"
        detail = Language.text("Sign in via TDLib")
      elsif key == "messenger"
        detail = @hub.saved_messenger? ? Language.text("Session saved on this computer. Resume the connection") :
          Language.text("Sign in directly via Messagix")
      elsif @hub.saved_whatsapp?
        detail = Language.text("Session saved on this computer. Resume the connection")
      else
        detail = Language.text("No saved session on this computer. Pair WhatsApp using your phone number")
      end
      Language.text("%{name}. %{detail}") % { name: name, detail: detail.delete_suffix(".") }
    end

    def connection_error(key, reason)
      return error_text(reason) if reason == :td_sim
      if @hub.connected_network?(key) && Inbox::TRANSIENT_ERRORS.include?(reason)
        return Language.text("Could not refresh conversations. EGK will try again.")
      end
      if !@hub.direct?(key)
        case reason
        when :unavailable then Language.text("Beeper Desktop does not provide a local account for this service. Check the account in Beeper on this device.")
        when :offline then Language.text("Cannot connect to the local Beeper Desktop API. Check that the application is running and the API is enabled.")
        when :expired, :credentials then Language.text("Access to Beeper Desktop has expired or been revoked. Reconnect.")
        else Language.text("Beeper Desktop. %{error}") % { error: error_text(reason) }
        end
      elsif key == "whatsapp"
        case reason
        when *WhatsAppPipe::STOP_REASONS then ConnectionRecovery.whatsapp_stop(reason)
        when :wa_unconfirmed, :wa_pair_offline, :wa_unsaved
          return Language.text("WhatsApp has confirmed pairing. The session has been saved. Select Resume.") if @hub.saved_whatsapp?
          reason_text = case reason
          when :wa_unsaved then Language.text("WhatsApp has confirmed pairing. EGK cannot find a saved session on this computer.")
          when :wa_pair_offline then Language.text("The connection was lost before the session could be saved.")
          else Language.text("EGK did not receive confirmation of pairing in time. No session was saved.")
          end
          reason_text + " " + Language.text("Check Linked devices on your phone. Before pairing again, sign out only the device you recognise from this pairing attempt.")
        when :timeout
          @hub.saved_whatsapp? ? Language.text("WhatsApp did not respond in time. Your session has been saved. Select Resume when your network connection is restored.") :
            Language.text("WhatsApp did not respond in time. Check the stage in Diagnostics.")
        when :interrupted
          @hub.saved_whatsapp? ? Language.text("Connection interrupted. Your WhatsApp session has been saved. You can resume it.") : error_text(reason)
        when :expired
          @hub.saved_whatsapp? ? Language.text("Your WhatsApp session has expired. To pair again, delete the keys and local history in WhatsApp settings.") :
            Language.text("Your WhatsApp code or session has expired. Pair again using your phone number.")
        when :offline
          @hub.saved_whatsapp? ? Language.text("WhatsApp is not responding. Your session has been saved. Try resuming it.") :
            Language.text("Could not connect to WhatsApp. Try pairing again.")
        else error_text(reason)
        end
      elsif key == "messenger"
        if [:credentials, :expired].include?(reason) && @hub.saved_messenger?
          return Language.text("Your saved Messenger session is invalid. Delete the keys and local history in Messenger settings, then sign in again.")
        end
        case reason
        when :offline then Language.text("Messenger is not responding. Try reconnecting.")
        when :storage then Language.text("Could not read or save your Messenger session on this computer.")
        when :credentials, :rejected then Language.text("Meta rejected your sign-in details. Check your account.")
        when :expired then Language.text("Your Messenger session or code has expired. Sign in again.")
        when :invalid_code then Language.text("Invalid Messenger verification code.")
        when :rate_limited then Language.text("Too many sign-in attempts. Try again later.")
        when :account_suspended then Language.text("Meta has suspended your account. Check its status on Facebook before trying again.")
        when :sms_unavailable then Language.text("Facebook cannot send an SMS code at present. Choose another verification method or try again later.")
        when :denied then Language.text("Messenger sign-in was not approved.")
        when :encryption then Language.text("Could not connect to encrypted Messenger conversations. Try resuming the connection.")
        when :browser_required then Language.text("Verify your identity in the official Facebook app or on the Facebook website, then try signing in to EGK again.")
        when :history_pin then Language.text("Invalid Messenger history backup PIN.")
        when :history_missing then Language.text("Messenger could not find a PIN-protected history backup.")
        when :history_unavailable then Language.text("History recovery is unavailable in this Messenger session.")
        when :history_exhausted then Language.text("You have no attempts left. Check your PIN settings in Messenger on a connected device.")
        when :history_failed then Language.text("Could not open the Messenger history backup.")
        when :unsupported then Language.text("EGK does not support this verification method. Check your notifications from Meta.")
        else error_text(reason)
        end
      elsif reason == :offline
        Language.text("Telegram is not responding. Try reconnecting.")
      else
        error_text(reason)
      end
    end

    def connection_actions
      items = {}
      if @hub.direct?("whatsapp") && !@hub.whatsapp?
        status = grouped_status(["whatsapp"])
        if @hub.resuming_whatsapp?
          items[:cancel_wa_resume] = status + ". " + Language.text("Cancel reconnection")
        elsif @hub.connection_failure("whatsapp") == :expired && @hub.saved_whatsapp?
          items[:settings] = status + ". " + Language.text("Open settings")
        else
          label = @hub.saved_whatsapp? ? Language.text("Resume connection") : Language.text("Pair using phone number")
          items[:pair_whatsapp] = status + ". " + label
        end
      end
      if @hub.direct?("telegram") && !@hub.telegram?
        items[:connect_telegram] = @hub.connection_failure("telegram") ?
          grouped_status(["telegram"]) + ". " + Language.text("Connect via TDLib") : service_status("telegram")
      end
      if @hub.direct?("messenger") && !@hub.messenger?
        reason = @hub.connection_failure("messenger")
        if @hub.resuming_messenger?
          items[:cancel_ms_resume] = grouped_status(["messenger"]) + ". " + Language.text("Cancel reconnection")
        elsif [:expired, :credentials].include?(reason) && @hub.saved_messenger?
          networks = items.key?(:settings) ? %w[whatsapp messenger] : ["messenger"]
          items[:settings] = grouped_status(networks) + ". " + Language.text("Open settings")
        else
          items[:connect_messenger] = reason ? grouped_status(["messenger"]) + ". " + Language.text("Reconnect") :
            service_status("messenger")
        end
      end
      networks = @hub.pending_beeper
      if networks.any?
        key = @hub.beeper? ? :extend_beeper : :connect
        items[key] = grouped_status(networks)
        items[key] += ". " + Language.text("Retry connection") if networks.any? { |network| @hub.connection_failure(network) }
      end
      items
    end
  end
end
