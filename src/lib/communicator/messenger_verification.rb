module Communicator
  class View
    MESSENGER_WEBMAIL = {
      "Gmail" => "https://mail.google.com/",
      "Outlook" => "https://outlook.live.com/mail/",
      "iCloud Mail" => "https://www.icloud.com/mail/",
      "Interia" => "https://poczta.interia.pl/",
      "Onet" => "https://poczta.onet.pl/",
      "Proton Mail" => "https://mail.proton.me/",
      "WP" => "https://poczta.wp.pl/",
      "Yahoo Mail" => "https://mail.yahoo.com/"
    }.freeze

    def messenger_verification(step)
      unless step.is_a?(Hash)
        auth_event("messenger", :method, :auth_validation, :format, issue: :invalid_response)
        raise Failure.new(:format)
      end
      generation = @hub.check_session
      field = { "device" => :device, "web" => :browser, "choice" => :choice,
        "email" => :email_code, "otp" => :code }.fetch(step["kind"], :method)
      case step["kind"]
      when "device", "web"
        messenger_confirmation(step, generation)
      when "choice"
        choices = step["choices"]
        raise Failure.new(:format) unless choices.is_a?(Array) && (2..12).cover?(choices.size)
        choices = choices.map { |number| messenger_number(number) }
        raise Failure.new(:format) unless choices.uniq == choices
        prompt = Language.text("Select the number shown on your other device.")
        index = choose_index(choices, header: prompt, back_label: Language.text("Cancel"))
        auth_event("messenger", field, :auth_dialog, index >= 0 ? :confirmed : :cancelled)
        choices.fetch(index) if index >= 0 && auth_current?("messenger", field, generation)
      when "email", "otp"
        channel = step["kind"] == "email" ? "email" : step["channel"]
        if step["retry"] == true
          auth_event("messenger", field, :auth_submit, :invalid_code, issue: :retry, retry: true)
          alert(Language.text("Incorrect code. Enter it again."))
        elsif channel == "email" && !messenger_mail(generation)
          auth_event("messenger", :email, :auth_dialog, :cancelled)
          return
        end
        messenger_code(channel, generation)
      else
        raise Failure.new(:unsupported)
      end
    rescue Failure => e
      if field && [:unsupported, :format].include?(e.reason)
        auth_event("messenger", field, :auth_validation, e.reason,
          issue: e.reason == :unsupported ? :unsupported_method : :invalid_response)
      end
      raise
    end

    private

    def messenger_number(value)
      raise Failure.new(:format) unless (value.is_a?(String) || value.is_a?(Integer)) && value.to_s.match?(/\A[0-9]{1,6}\z/)
      value.to_s.dup
    end

    def messenger_confirmation(step, generation)
      web = step["kind"] == "web"
      url = step["url"]
      if url.nil?
        url = "https://www.facebook.com/" if web
      elsif !url.is_a?(String) || !url.match?(%r{\Ahttps://(?:(?:www\.|m\.)?facebook\.com|auth\.meta\.com)/(?:checkpoint(?:/[0-9]{1,24})?|two_step_verification(?:/authentication)?|login/approvals)/?\z})
        auth_event("messenger", :browser, :auth_browser, :unsafe, issue: :unsafe_url)
        raise Failure.new(:format)
      end
      number = messenger_number(step["number"]) unless web || step["number"].nil?
      instruction = if web
        Language.text("Confirm your identity on Facebook and return to EGK.")
      elsif number
        Language.text("On your other device, select the number")
      else
        Language.text("Approve the sign-in on your other device.")
      end
      info = EditBox.new(instruction, text: number || "", type: EditBox::Flags::ReadOnly, detect_text_links: false)
      action = if web
        step["saved"] ? Language.text("Resume connection") : Language.text("Try signing in again")
      else
        Language.text("Check for confirmation")
      end
      check = Button.new(action)
      browser = Button.new(Language.text("Open %{url} in your browser") % { url: url }) if url
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([info, check, browser, cancel].compact, quiet: true)
      form.accept_button = check
      form.cancel_button = cancel
      result = nil
      check.on(:press) do
        result = :check if generation == @hub.check_session
        form.resume
      end
      cancel.on(:press) { form.resume }
      browser&.on(:press) do
        messenger_open(url, generation)
        form.resume unless generation == @hub.check_session
      end
      form.wait
      auth_event("messenger", web ? :browser : :device, :auth_dialog, result ? :confirmed : :cancelled)
      result
    ensure
      info&.set_text("")
    end

    def messenger_mail(generation)
      prompt = Language.text("Messenger. Check your email.")
      options = [Language.text("Enter the code from the email"), Language.text("Open your default email application. It may open a blank message."),
        Language.text("Open webmail in your browser")]
      while generation == @hub.check_session
        index = choose_index(options, header: prompt, back_label: Language.text("Cancel"))
        return false if index < 0 || generation != @hub.check_session
        return true if index == 0
        if index == 1
          messenger_open("mailto:", generation)
        else
          header = Language.text("Choose a webmail service.")
          provider = choose_index(MESSENGER_WEBMAIL.map { |name, url| "#{name}, #{url}" }, header: header)
          messenger_open(MESSENGER_WEBMAIL.values.fetch(provider), generation) if provider >= 0
        end
      end
      false
    end

    def messenger_open(url, generation)
      field = url == "mailto:" ? :email : :browser
      return unless auth_current?("messenger", field, generation)
      opened = platform_open_url(url)
      auth_event("messenger", field, :auth_browser, opened ? :ok : :open_failed)
      return if opened
      alert(url == "mailto:" ? Language.text("Could not open your email application. You can choose a webmail service.") : error_text(:browser))
    end

    def messenger_code(channel, generation)
      prompt = case channel
      when "email" then Language.text("Messenger. Code from email")
      when "sms" then Language.text("Messenger. Code from SMS")
      when "whatsapp" then Language.text("Messenger. Code from WhatsApp")
      when "totp" then Language.text("Messenger. Code from an authenticator app")
      else Language.text("Messenger. Verification code")
      end
      field = channel == "email" ? :email_code : :code
      loop do
        return unless auth_current?("messenger", field, generation)
        code = auth_secret("messenger", field, generation, prompt, max_length: 10)
        return unless code
        valid = code.match?(/\A[0-9]{4,10}\z/)
        auth_event("messenger", field, :auth_validation, valid ? :ready : :invalid_code,
          issue: (code.empty? ? :empty : :invalid_format unless valid))
        return code.dup if valid
        alert(Language.text("Enter the digits of the code without spaces."))
      ensure
        Secrets.erase(code)
      end
    end
  end
end
