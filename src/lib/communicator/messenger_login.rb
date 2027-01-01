module Communicator
  class MessengerLogin
    include FormChoices
    include SecretInput

    def initialize(hub, view)
      @hub, @view = hub, view
    end

    def run
      auth_flow("messenger") { login }
    end

    def restore_history
      auth_flow("messenger", :history) { enter_pin }
    end

    private

    def login
      version = @hub.check_session
      if @hub.messenger? || !@hub.direct?("messenger")
        return auth_event("messenger", :session, :auth_flow, :skipped, connected: @hub.messenger?)
      end
      saved = @hub.saved_messenger?
      prompt = if saved
        Language.text("Resume the saved Messenger connection?")
      else
        warning = [Language.text("Connect to Messenger via the unofficial Messagix module?"), Communicator.meta_warning,
          Communicator.use_at_own_risk, Language.text("Your email address or username and your password will be sent to Meta. EGK will store your session keys and conversation history on this computer.")].join(" ")
        warning + " " + Communicator.session_protection
      end
      prompt += " " + Language.text("EGK will automatically resume your session on startup and if the connection is lost. You can disable this in Messenger settings.") if !saved && @hub.ms_auto
      return unless auth_confirm("messenger", saved ? :resume : :consent, prompt, version)
      return unless saved || auth_confirm("messenger", :warning,
        Language.text("Facebook may treat a sign-in from EGK as an attempt to break into your account, disconnect you and ask you to confirm by email. Only confirm a sign-in you initiated yourself. Once you have confirmed it, you may need to sign in again in EGK. Continue?"), version)
      return auth_event("messenger", :session, :auth_flow, :interrupted) unless sign_in(version, saved)
      version = @hub.check_session
      return auth_event("messenger", :session, :auth_flow, :not_ready) unless @hub.messenger?
      auth_event("messenger", :session, :auth_flow, :ready, restored: saved)
      alert(Language.text("Connected to Messenger."))
      if @hub.messenger_needs_pin? && auth_confirm("messenger", :history,
          Language.text("Restore older messages using your Messenger backup PIN? You can also do this later in Messenger settings."), version)
        restore_history
      end
    end

    def enter_pin
      version = @hub.check_session
      return auth_event("messenger", :pin, :auth_flow, :skipped) unless @hub.messenger? && @hub.messenger_needs_pin?
      pin = auth_secret("messenger", :pin, version, Language.text("Six-digit PIN for your Messenger history backup"), max_length: 6)
      return unless pin
      return auth_event("messenger", :pin, :auth_flow, :stale) unless @hub.messenger? && @hub.messenger_needs_pin?
      unless pin.match?(/\A[0-9]{6}\z/)
        auth_event("messenger", :pin, :auth_validation, :format, issue: pin.empty? ? :empty : :invalid_format)
        return alert(Language.text("The backup PIN must contain six digits."))
      end
      auth_event("messenger", :pin, :auth_submit, :start)
      result = @hub.restore_messenger_history(pin)
      auth_event("messenger", :history, :auth_flow, result == false ? :unconfirmed : :queued)
      alert(Language.text("A request to restore your Messenger history has been sent.")) unless result == false
    rescue HistoryFailure => e
      auth_event("messenger", :pin, :auth_submit, e.reason, error: e)
      return unless version == @hub.check_session && @hub.messenger?
      message = @view.connection_error("messenger", e.reason)
      if e.remaining == 1
        message += " " + Language.text("One attempt remaining.")
      elsif e.remaining && e.remaining > 1
        message += " " + Language.text("Attempts remaining. %{count}.") % { count: e.remaining }
      end
      alert(message)
    ensure
      Secrets.erase(pin)
    end

    def sign_in(version, saved)
      login = +""
      loop do
        return unless auth_current?("messenger", :session, version) && @hub.direct?("messenger") && !@hub.messenger?
        raise Failure.new(:interrupted) unless saved == @hub.saved_messenger?
        repeat = false
        connected = @hub.connect_messenger do |step|
          next unless auth_current?("messenger", :session, version)
          raise Failure.new(:format) unless step.is_a?(Hash)
          case step["step"]
          when "credentials"
            raise Failure.new(:expired) if saved
            credentials(version, login)
          when "method"
            verification_method(step["methods"], version)
          when "code"
            code = { "kind" => "otp", "channel" => step["channel"] }
            code["retry"] = true if step["retry"] == true
            @view.messenger_verification(code)
          when "device"
            @view.messenger_verification("kind" => "device", "number" => step["number"])
          when "choice"
            @view.messenger_verification("kind" => "choice", "choices" => step["choices"])
          when "browser"
            result = @view.messenger_verification("kind" => "web", "url" => step["url"], "saved" => saved)
            repeat = result == :check
            result
          else
            raise Failure.new(:unsupported)
          end
        end
        return connected unless repeat
      rescue MessengerConnection::RetryLogin => e
        auth_event("messenger", :credentials, :auth_submit, e.reason, issue: :retry, retry: true, error: e)
        return unless auth_current?("messenger", :credentials, version)
        raise if saved || @hub.saved_messenger?
        alert(@view.connection_error("messenger", e.reason))
      end
    ensure
      Secrets.erase(login)
    end

    def credentials(version, login)
      loop do
        return unless auth_current?("messenger", :login, version)
        user = auth_input("messenger", :login, version) do
          input_text(Language.text("Facebook. Email address or username"), text: login.dup,
            select_all: !login.empty?, escapable: true, max_length: 254)
        end
        return unless user
        login.replace(user.strip)
        if login.empty? || login.bytesize > 320 || user.match?(/[[:cntrl:]:]/)
          issue = login.empty? ? :empty : login.bytesize > 320 ? :limit : :invalid_format
          auth_event("messenger", :login, :auth_validation, :format, issue: issue)
          alert(Language.text("Enter your Facebook email address or username."))
          next
        end
        unless login.match?(/[@a-zA-Z]/)
          auth_event("messenger", :login, :auth_validation, :unsupported, issue: :unsupported_login)
          alert(Language.text("Messagix does not support signing in with a phone number. Enter your email address or username."))
          next
        end
        password = auth_secret("messenger", :password, version, Language.text("Facebook password"), max_length: 512)
        return unless password
        if password.empty? || password.match?(/[[:cntrl:]]/)
          auth_event("messenger", :password, :auth_validation, :format, issue: password.empty? ? :empty : :control)
          alert(Language.text("Enter your Facebook password."))
          next
        end
        auth_event("messenger", :credentials, :auth_validation, :ready)
        return { "username" => login.dup, "password" => (+"").concat(password) }
      ensure
        Secrets.erase(user)
        Secrets.erase(password)
      end
    end

    def verification_method(methods, version)
      unless methods.is_a?(Array)
        auth_event("messenger", :method, :auth_validation, :format, issue: :invalid_response)
        raise Failure.new(:format)
      end
      labels = {
        "device" => Language.text("Confirmation on another device"),
        "email" => Language.text("Code from email"),
        "sms" => Language.text("Code from SMS"),
        "whatsapp" => Language.text("Code from WhatsApp"),
        "totp" => Language.text("Code from an authenticator app")
      }
      available = methods & labels.keys
      if available.empty?
        auth_event("messenger", :method, :auth_validation, :unsupported, issue: :unsupported_method)
        raise Failure.new(:unsupported)
      end
      index = choose_index(labels.values_at(*available), header: Language.text("Messenger. Choose a verification method"), back_label: Language.text("Cancel"))
      auth_event("messenger", :method, :auth_dialog, index >= 0 ? :confirmed : :cancelled)
      available.fetch(index).dup if index >= 0 && auth_current?("messenger", :method, version)
    end
  end
end
