module Communicator
  class TelegramAuthorization
    STATES = {
      "authorizationStateWaitTdlibParameters" => :td_parameters,
      "authorizationStateWaitPhoneNumber" => :td_phone,
      "authorizationStateWaitEmailAddress" => :td_email,
      "authorizationStateWaitEmailCode" => :td_email_code,
      "authorizationStateWaitCode" => :td_code,
      "authorizationStateWaitPassword" => :td_password,
      "authorizationStateWaitOtherDeviceConfirmation" => :td_other_device,
      "authorizationStateReady" => :td_ready,
      "authorizationStateLoggingOut" => :td_closing,
      "authorizationStateClosing" => :td_closing,
      "authorizationStateClosed" => :td_closed
    }.freeze
    INPUTS = {
      td_phone: ["setAuthenticationPhoneNumber", "phone_number"],
      td_email: ["setAuthenticationEmailAddress", "email_address"],
      td_email_code: ["checkAuthenticationEmailCode", "code"],
      td_code: ["checkAuthenticationCode", "code"],
      td_password: ["checkAuthenticationPassword", "password"]
    }.freeze
    FIELDS = { td_phone: :phone, td_email: :email, td_code: :code, td_email_code: :email_code,
      td_password: :password, td_parameters: :credentials, td_other_device: :device }.freeze

    attr_reader :step, :fault

    def initialize(client_id, diagnostics)
      raise Failure.new(:format) unless client_id.is_a?(Integer) && client_id.positive?
      @client_id = client_id
      @diagnostics = diagnostics
      @step = :td_initial
    end

    def accept(event)
      return false if @step == :td_closed
      return false unless event.is_a?(Hash) && event["@client_id"] == @client_id
      if event["@type"] == "updateAuthorizationState"
        state = event["authorization_state"]
        raise Failure.new(:format) unless state.is_a?(Hash)
        target = STATES.fetch(state["@type"], :td_unsupported)
        return false if target == @step || (@step == :td_closing && target != :td_closed)
        @pending = nil
        @fault = target == :td_unsupported ? :unsupported : nil
        @step = target
        @diagnostics.record(@step, @fault || :ok)
        return true
      end
      return false unless @pending && event["@extra"] == @pending
      case event["@type"]
      when "ok"
        @diagnostics.record(@step, :ok)
      when "error"
        @fault = case event["code"]
        when 429 then :busy
        when 400, 401 then :rejected
        else :service
        end
        @pending = nil
        @diagnostics.detail(:auth_submit, @fault, network: "telegram", auth_field: FIELDS[@step], phase: :response)
        @diagnostics.record(@step, @fault)
      else
        return false
      end
      true
    end

    def request(expected, value)
      raise Failure.new(:interrupted) if @step != expected
      raise Failure.new(:busy) if @pending || @fault == :busy
      payload = if @step == :td_parameters
        parameters(value)
      else
        method, key = INPUTS.fetch(@step) { raise Failure.new(:unsupported) }
        raise Failure.new(:format) unless value.is_a?(String) && !value.empty?
        field = @step == :td_email_code ? { "@type" => "emailAddressAuthenticationCode", "code" => value } : value
        data = { "@type" => method, key => field }
        data["settings"] = { "@type" => "phoneNumberAuthenticationSettings" } if @step == :td_phone
        data
      end
      @fault = nil
      @pending = SecureRandom.hex(16)
      @diagnostics.detail(:auth_submit, :start, network: "telegram", auth_field: FIELDS[@step], phase: :before)
      @diagnostics.record(@step, :start)
      payload.merge("@extra" => @pending)
    rescue Failure => e
      issue = case e.reason
      when :busy then :busy
      when :interrupted then :step_changed
      when :unsupported then :unsupported_method
      else value.is_a?(String) && value.empty? ? :empty : :invalid_format
      end
      @diagnostics.detail(:auth_validation, e.reason, network: "telegram", auth_field: FIELDS[expected],
        auth_issue: issue, phase: :before)
      raise
    end

    def close
      @pending = nil
      @step = :td_closed
      @diagnostics.record(@step, :disconnected)
    end

    private

    def parameters(value)
      required = %w[api_hash database_directory files_directory database_encryption_key]
      unless value.is_a?(Hash) && value["api_id"].is_a?(Integer) && value["api_id"].positive? &&
          required.all? { |key| value[key].is_a?(String) && !value[key].empty? }
        raise Failure.new(:format)
      end
      value.slice("api_id", *required).merge("@type" => "setTdlibParameters",
        "device_model" => "Elten Global Communicator", "application_version" => VERSION,
        "system_language_code" => Language.code, "system_version" => Communicator.linux? ? "Linux" : (Communicator.mac? ? "macOS" : "Windows"), "use_test_dc" => false,
        "use_file_database" => false, "use_chat_info_database" => false,
        "use_message_database" => false, "use_secret_chats" => false)
    end
  end
end
