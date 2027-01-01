module Communicator
  # Only overwrite buffers owned by EGK. Ruby and native libraries can also
  # hold internal copies that application code cannot reliably erase.
  module Secrets
    ALL_BYTES = "\x00-\xff".b.freeze
    ZERO = "\x00".b.freeze

    def self.erase(value)
      return unless value.is_a?(String) && !value.frozen? && !value.empty?
      # Erase complete audio frames in one binary pass, including invalid UTF-8.
      encoding = value.encoding
      value.force_encoding(Encoding::BINARY).tr!(ALL_BYTES, ZERO)
      value.clear
      value.force_encoding(encoding)
    end

    def self.erase_media(frame)
      return unless frame.is_a?(Hash)
      erase(frame["audio"])
      erase(frame["data"])
      event = frame["event"]
      erase(event["data"]) if event.is_a?(Hash) && event["@type"] == "data"
    end
  end

  module InternationalPhone
    def self.digits(value)
      number = value.to_s.delete(" ()-")
      number.delete_prefix!("+") || number.delete_prefix!("00")
      return number if number.match?(/\A[1-9][0-9]{6,14}\z/)
      Secrets.erase(number)
      nil
    end

    def self.valid?(value)
      number = digits(value)
      !number.nil?
    ensure
      Secrets.erase(number)
    end
  end

  # Elten API 3.0.5 forwards both the inserted text and the full EditBox
  # contents to NVDA, even with Password set. Keep only a mask in EditBox,
  # including its selection, undo stack, braille payload and speech events.
  module MaskedInput
    def inspect = "#<MaskedInput>"

    def einsert(value, position = index, _undo = true)
      if value.empty?
        # A host clipboard read can return an empty string on failure.
        # Do not read it again, infer the cause or change the native feedback.
        (@rejections ||= {})[[:paste, :empty]] = true if @pasting
        return
      end
      return reject_input(:encoding) unless value.valid_encoding?
      return reject_input(:control) if value.match?(/[[:cntrl:]]/)
      first, last = [index, check].minmax
      return reject_input(:limit) if text_len - (last - first) + value.length > max_length
      if first != last
        edelete(first, last - 1)
        position = first
      end
      (@secret ||= +"").insert(position, value)
      super("*" * value.length, position, false)
    end

    def paste
      @pasting = true
      super
    ensure
      @pasting = false
    end

    # Keep only presence flags. Report once, in fixed order, after the field
    # closes. No per-keystroke events, counters, timestamps or clipboard reads.
    def reject_input(issue)
      (@rejections ||= {})[[@pasting ? :paste : :entry, issue]] = true
      play_sound("border")
    end

    def each_rejection
      return unless @rejections
      %i[paste entry].product(%i[encoding control limit empty]).each do |source, issue|
        yield source, issue if @rejections[[source, issue]]
      end
    end

    def edelete(first, last, _undo = true)
      return unless @secret && first.between?(0, @secret.length - 1) && last >= first
      Secrets.erase(@secret.slice!(first..last))
      super(first, last, false)
    end

    def espeech(value) = super(value.to_s.empty? ? "" : "*")
    def copy = play_sound("border")
    def cut = play_sound("border")
    def context(menu, *) = menu.option(Language.text("Paste"), nil, "v") { paste }

    def take_secret
      value, @secret = @secret, nil
      value || +""
    end
  end

  module AuthenticationTrace
    def self.reject_start(log, network, reason, issue = reason)
      log.detail(:auth_flow, reason, network: network, auth_field: :session, auth_issue: issue,
        phase: :before, location: caller_locations(1, 1).first)
      raise Failure.new(reason)
    end

    private

    def auth_event(network, field, point, result, issue: nil, source: :form, **flags)
      return unless @hub.respond_to?(:diagnostics)
      @hub.diagnostics.detail(point, result, network: network, auth_field: field, auth_issue: issue,
        auth_source: source, location: caller_locations(1, 1).first, **flags)
    end

    def auth_flow(network, field = :session, &block)
      return yield unless @hub.respond_to?(:diagnostics)
      log = @hub.diagnostics
      context = nil
      site = caller_locations(1, 1).first
      log.detail(:auth_flow, :start, network: network, auth_field: field, location: site) { |parent| context = parent }
      log.with_context(context, &block)
    rescue StandardError => e
      log&.detail(:auth_flow, log.trace_error(e), network: network, auth_field: field, context: context, location: site, error: e)
      raise
    end

    def auth_current?(network, field, version)
      return true if version == @hub.check_session
      auth_event(network, field, :auth_dialog, :session_changed, issue: :session_changed)
      false
    end

    def auth_confirm(network, field, prompt, version)
      confirmed = confirm(prompt)
      auth_event(network, field, :auth_dialog, confirmed ? :confirmed : :declined)
      confirmed && auth_current?(network, field, version)
    rescue StandardError => e
      auth_dialog_error(network, field, e)
      raise
    end

    def auth_input(network, field, version)
      value = yield
      unless value
        auth_event(network, field, :auth_dialog, :cancelled)
        return
      end
      unless auth_current?(network, field, version)
        Secrets.erase(value)
        return
      end
      auth_event(network, field, :auth_dialog, :confirmed)
      value
    rescue StandardError => e
      Secrets.erase(value)
      auth_dialog_error(network, field, e)
      raise
    end

    def auth_dialog_error(network, field, error)
      return unless @hub.respond_to?(:diagnostics)
      auth_event(network, field, :auth_dialog, @hub.diagnostics.trace_error(error), error: error)
    end
  end

  module SecretInput
    include AuthenticationTrace
    private

    def auth_secret(network, field, version, label, max_length:)
      auth_input(network, field, version) do
        secret_input(label, max_length: max_length) do |source, issue|
          auth_event(network, field, :auth_input, :rejected, issue: issue, source: source)
        end
      end
    end

    def secret_input(label, max_length:)
      field = EditBox.new(label, text: "", type: EditBox::Flags::Password,
        detect_text_links: false, max_length: max_length)
      field.extend(MaskedInput)
      accept = Button.new(Language.text("OK"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([field, accept, cancel], quiet: true)
      form.accept_button = accept
      form.cancel_button = cancel
      accepted = false
      submit = proc do
        accepted = true
        form.resume
      end
      field.on(:select, &submit)
      accept.on(:press, &submit)
      cancel.on(:press) { form.resume }
      form.wait
      field.take_secret if accepted
    ensure
      if field&.is_a?(MaskedInput)
        Secrets.erase(field.take_secret)
        field.each_rejection { |source, issue| yield source, issue } if block_given?
      end
    end
  end
end
