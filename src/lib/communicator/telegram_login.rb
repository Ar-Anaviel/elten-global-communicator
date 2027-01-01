module Communicator
  def self.telegram_sim_prompt
    Language.text("Session suspended. Verify your SIM card in Telegram on your primary device.")
  end

  def self.telegram_access_notice
    text = Language.text("EGK uses the Telegram API via TDLib. The session is temporary. Telegram receives typing indicators and read receipts.")
    return text if TelegramCredentials::API_ID
    text + " " + Language.text("This build requires the API ID and API hash of your own application from https://my.telegram.org/apps.")
  end

  module TelegramConnection
    def telegram?
      connected? && !@source.telegram.nil?
    end

    def leave_telegram
      check_session
      return unless telegram?
      raise Failure.new(:busy) if @operation || @pairing
      current = @source.telegram
      cache = @media_cache
      perform(Language.text("Signing out of Telegram")) { |token| current.logout(token) }
      clear_session_media(cache, "telegram")
    ensure
      detach("telegram") if current && telegram? && current.equal?(@source.telegram)
    end

    def check_telegram
      check_session
      raise Failure.new(:busy) if @operation || @pairing
      api = TelegramAPI.new(TelegramPipe.new(@host), @diagnostics)
      perform(Language.text("Telegram module test")) { |token| api.check_installation(token) }
    ensure
      Connections.close_client(api, @diagnostics)
    end

    def connect_telegram(api = nil)
      version = check_session
      AuthenticationTrace.reject_start(@diagnostics, "telegram", :busy) if telegram? || @operation || @pairing
      AuthenticationTrace.reject_start(@diagnostics, "telegram", :unavailable) unless direct?("telegram")
      log = @diagnostics
      log.begin_attempt
      unless @session
        log.record(:session, :elten_login)
        AuthenticationTrace.reject_start(log, "telegram", :elten_login, :no_session)
      end
      api ||= TelegramAPI.new(TelegramPipe.new(@host), log)
      client = @pairing = Telegram.new(api, log)
      step = perform(Language.text("Starting Telegram")) { |token| api.start(token) }
      until step == :td_ready
        input = yield step
        return false unless input
        begin
          raise Failure.new(:interrupted) unless version == check_session && @pairing.equal?(client)
          step = perform(Language.text("Connecting to Telegram. Press Escape to cancel."), timeout: 55) do |token|
            api.authorize_step(step, input, token)
          end
        ensure
          values = input.is_a?(Hash) ? input.values : [input]
          values.each { |value| Secrets.erase(value) }
        end
      end
      limit = @inbox.limit
      page = perform(Language.text("Retrieving Telegram conversations"), timeout: 50) do |token|
        client.snapshot(["telegram"], limit, token)
      end
      attach_direct("telegram", client, page)
      log.record(:session, page.errors.assoc("telegram")&.last || :ready)
      true
    rescue Failure => e
      raise Failure.new(:interrupted) if e.reason == :unavailable && version != @generation
      record_failure(["telegram"], e.reason) if log && version == @generation
      raise
    ensure
      log&.preserve_login
      if client && @pairing.equal?(client)
        @pairing = nil
        Connections.close_client(client, log) unless telegram? && @source.telegram.equal?(client)
      end
    end
  end

  class TelegramVoiceSetup
    def initialize(host)
      @hub = host.hub
      @library = TelegramVoiceLibrary.new(host)
    end

    def run
      return unless TelegramVoiceLibrary.optional?(Communicator.binary_target)
      version = @hub.check_session
      step = :voice_check
      if @library.available?
        valid = task(Language.text("Checking the call library")) { |_, token| @library.verified_directory(token) }
        return alert(Language.text("The Telegram call library is already installed.")) if valid
        raise SourceMaterials::IntegrityError
      end
      prompt = Language.text("Download the NTgCalls library from the developer on GitHub? The download is approximately %{mb} MB. GitHub will see your IP address. The library is only required for live calls. Text and voice messages work without it.") % { mb: @library.megabytes }
      step = :voice_install
      return library_result(step, :declined) unless confirm(prompt)
      return library_result(step, :session_changed) unless version == @hub.check_session
      return library_result(step, :unavailable) unless @hub.direct?("telegram")
      path = task(Language.text("Downloading and verifying the call library")) { |_, token| @library.install(token) }
      return library_result(step, :unavailable) unless path
      return library_result(step, :session_changed) unless version == @hub.check_session
      alert(@hub.telegram? ? Language.text("Library installed. Calls will be available after you reconnect to Telegram.") :
        Language.text("Library installed. You can now connect to Telegram."))
    rescue EltenAPI::Tasks::Cancelled => e
      library_result(step, :interrupted, e)
    rescue SourceMaterials::IntegrityError => e
      library_result(step, :unsafe, e, reason: :integrity)
      alert(Language.text("Could not verify the compatibility of the call library. EGK will not load it."))
    rescue EltenAPI::Tasks::TimedOut, Net::OpenTimeout, Net::ReadTimeout => e
      library_result(step, :timeout, e)
      alert(Language.text("The call library download timed out. Try again."))
    rescue IOError, SystemCallError, LoadError, OpenSSL::SSL::SSLError => e
      library_result(step, :unavailable, e)
      alert(Language.text("Could not download or save the call library. Check your connection and free disk space."))
    end

    private

    def library_result(step, result, error = nil, reason: nil)
      Diagnostics.current&.log&.detail(:td_library, result, network: :telegram, td_step: step,
        reason: reason, handled: (true if error), error: error, location: caller_locations(1, 1).first)
    end

    def task(title, &block)
      DiagnosticTask.run(:telegram_library, title: title, timeout: 300, cancellation_token: EltenAPI::Tasks::CancellationToken.new, &block)
    end
  end

  class TelegramLogin
    include SecretInput
    def initialize(hub)
      @hub = hub
    end

    def run
      auth_flow("telegram") { login }
    end

    private

    def login
      version = @hub.check_session
      if @hub.telegram? || !@hub.direct?("telegram")
        return auth_event("telegram", :session, :auth_flow, :skipped, connected: @hub.telegram?)
      end
      prompt = [Language.text("Connect to Telegram using EGK, an unofficial client?"),
        Communicator.telegram_access_notice, Communicator.use_at_own_risk].join(" ")
      prompt += " " + Language.text("This will replace your Telegram conversations and drafts from Beeper.") if @hub.beeper?
      return unless auth_confirm("telegram", :consent, prompt, version)
      connected = @hub.connect_telegram { |step| ask(step, version) }
      return auth_event("telegram", :session, :auth_flow, :interrupted) unless connected
      failure = @hub.connection_failure("telegram")
      auth_event("telegram", :session, :auth_flow, failure || :ready)
      alert(Language.text("Connected to Telegram.")) unless failure
    end

    def ask(step, version)
      return unless auth_current?("telegram", :session, version)
      case step
      when :td_parameters
        if TelegramCredentials::API_ID
          auth_event("telegram", :credentials, :auth_dialog, :ready, source: :auto)
          return { "api_id" => TelegramCredentials::API_ID, "api_hash" => TelegramCredentials.api_hash }
        end
        id = auth_input("telegram", :api_id, version) do
          input_text(Language.text("Telegram. Application API ID from https://my.telegram.org"), escapable: true, max_length: 10)
        end
        return unless id
        unless id.match?(/\A[1-9]\d{0,9}\z/) && id.to_i < (1 << 31)
          auth_event("telegram", :api_id, :auth_validation, :format, issue: id.empty? ? :empty : :invalid_format)
          raise Failure.new(:format)
        end
        hash = auth_secret("telegram", :api_hash, version, Language.text("Telegram. Application API hash"), max_length: 32)
        return unless hash
        unless hash.match?(/\A[0-9a-f]{32}\z/i)
          issue = hash.empty? ? :empty : :invalid_format
          Secrets.erase(hash)
          auth_event("telegram", :api_hash, :auth_validation, :format, issue: issue)
          raise Failure.new(:format)
        end
        { "api_id" => id.to_i, "api_hash" => hash }
      when :td_phone
        number = auth_input("telegram", :phone, version) do
          input_text(Language.text("Telegram phone number with country code, for example +48 or 0048 followed by nine digits"), escapable: true, max_length: 26)
        end
        return unless number
        phone = InternationalPhone.digits(number)
        unless phone
          auth_event("telegram", :phone, :auth_validation, :format, issue: number.empty? ? :empty : :invalid_format)
          raise Failure.new(:format)
        end
        "+" + phone
      when :td_email
        auth_input("telegram", :email, version) { input_text(Language.text("Telegram. Email address"), escapable: true, max_length: 254) }
      when :td_email_code
        auth_secret("telegram", :email_code, version, Language.text("Telegram. Code received by email"), max_length: 64)
      when :td_code
        auth_secret("telegram", :code, version, Language.text("Sign-in code. Check your Telegram messages as well"), max_length: 64)
      when :td_password
        auth_secret("telegram", :password, version, Language.text("Telegram two-step verification password"), max_length: 512)
      else
        auth_event("telegram", :method, :auth_validation, :unsupported, issue: :unsupported_method)
        raise Failure.new(:unsupported)
      end
    ensure
      Secrets.erase(number)
      Secrets.erase(phone)
      Secrets.erase(id)
    end
  end
end
