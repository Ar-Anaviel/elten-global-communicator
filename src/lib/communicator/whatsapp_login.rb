module Communicator
  class WhatsAppLogin
    include AuthenticationTrace

    def initialize(hub)
      @hub = hub
    end

    def run
      auth_flow("whatsapp") { login }
    end

    private

    def login
      version = @hub.check_session
      return auth_event("whatsapp", :session, :auth_flow, :skipped, connected: true) if @hub.whatsapp?
      @hub.manual_whatsapp_login
      if @hub.saved_whatsapp?
        return unless auth_confirm("whatsapp", :resume, Language.text("Resume the saved WhatsApp session? EGK will store an encrypted copy of the conversation list and recent messages on this computer."), version)
        @hub.pair_whatsapp(nil, restore: true)
        auth_event("whatsapp", :resume, :auth_flow, :ready, restored: true)
        return alert(Language.text("WhatsApp session resumed."))
      end
      prompt = [Language.text("Pair WhatsApp using the unofficial whatsmeow library?"), Communicator.meta_warning,
        Communicator.use_at_own_risk, Language.text("Your phone number will be sent to WhatsApp. EGK will store session keys and identifiers, phone number mappings, the conversation list and recent messages on this computer.")].join(" ")
      prompt += " " + Communicator.session_protection
      prompt += " " + Language.text("EGK will try to resume your session automatically on startup and if the connection is lost. You can disable this in WhatsApp settings.") if @hub.wa_auto
      return unless auth_confirm("whatsapp", :consent, prompt, version)
      number = auth_input("whatsapp", :phone, version) do
        input_text(Language.text("WhatsApp phone number with country code, for example +48 followed by nine digits"), escapable: true, max_length: 26)
      end
      return unless number
      unless number.delete(" ()-").match?(/\A\+?[1-9][0-9]{6,14}\z/)
        auth_event("whatsapp", :phone, :auth_validation, :format, issue: number.empty? ? :empty : :invalid_format)
        return alert(Language.text("Enter the full phone number including the country code."))
      end
      auth_event("whatsapp", :phone, :auth_submit, :start)
      paired = @hub.pair_whatsapp(number, remember: true) { |code| show_code(code, version) }
      # A successful attachment can advance the generation itself.
      return if !paired && version != @hub.check_session
      if paired
        auth_event("whatsapp", :session, :auth_flow, :ready)
        if @hub.saved_whatsapp?
          alert(Language.text("Connected to WhatsApp. Your session has been saved on this computer. Loading conversations may take a moment."))
        else
          @hub.diagnostics.record(:wa_save, :storage)
          alert(Language.text("Connected to WhatsApp, but EGK cannot find the saved session. You may need to pair the device again after closing Elten."))
        end
      elsif @hub.saved_whatsapp?
        auth_event("whatsapp", :session, :auth_flow, :interrupted, cached: true)
        alert(Language.text("The connection was interrupted, but WhatsApp had already confirmed pairing. Choose “Resume the saved WhatsApp connection”."))
      else
        auth_event("whatsapp", :session, :auth_flow, :cancelled)
        alert(Language.text("Pairing cancelled. If you entered the code, check the linked devices on your phone."))
      end
    ensure
      Secrets.erase(number)
    end

    def show_code(code, version)
      header = Language.text("Pairing code. Enter it only in WhatsApp on your phone. Select Linked devices, Link a device, then Link with phone number.")
      display = code.chars.join(" ")
      field = EditBox.new(header, text: display, type: EditBox::Flags::ReadOnly,
        detect_text_links: false)
      done = Button.new(Language.text("Code entered on the phone. Check connection"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([field, done, cancel], quiet: true)
      form.cancel_button = cancel
      accepted = false
      done.on(:press) do
        accepted = true
        form.resume
      end
      cancel.on(:press) { form.resume }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 120
      result = :cancelled
      bindings = EltenAPI::Controls::FormBindings.new
      bindings.timer(form, 1, repeat: true) do
        if @hub.check_session != version
          result = :session_changed
        elsif Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          result = :timeout
        else
          next
        end
        form.resume
      end
      form.wait
      auth_event("whatsapp", :pair_code, :auth_dialog, accepted ? :confirmed : result, timeout_ms: 120_000)
      accepted
    ensure
      bindings&.close
      Secrets.erase(display)
      field&.set_text("")
    end
  end
end
