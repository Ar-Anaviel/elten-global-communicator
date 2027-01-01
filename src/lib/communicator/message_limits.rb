module Communicator
  module MessageLimits
    # Plain text sent by personal accounts, not the Business or Bot APIs.
    DEFAULTS = { "whatsapp" => 65_536, "messenger" => 20_000, "telegram" => 4096 }.freeze
    CAPTION_DEFAULTS = { "whatsapp" => 1024, "messenger" => DEFAULTS.fetch("messenger"), "telegram" => 1024 }.freeze
    TELEGRAM_BYTES = 35_000 # TDLib truncates longer input before checking message_text_length_max.

    class TooLong < Failure
      def initialize(limit, unit)
        @limit, @unit = limit, unit
        super(:message_too_long)
      end

      def hint
        case @unit
        when :bytes
          Language.text("The message is too long. The limit is %{limit} bytes in UTF-8.") % { limit: @limit }
        when :utf16
          Language.text("The message is too long. The limit is %{limit} characters. Some characters, such as emoji, count as two.") % { limit: @limit }
        else
          Language.text("The message is too long. The limit is %{limit} characters.") % { limit: @limit }
        end
      end
    end

    def self.validate!(network, text, client: nil, capabilities: {}, attachment: false)
      limit = DEFAULTS.fetch(network) { raise Failure.new(:unsupported) }
      if network == "telegram" && client.respond_to?(:message_text_limit)
        limit = client.message_text_limit || limit
      end
      raise Failure.new(:format) unless capabilities.is_a?(Hash)
      cap = capabilities.fetch("maxTextLength", limit)
      raise Failure.new(:format) unless cap.is_a?(Integer) && cap.positive?
      check_text(network, text, [limit, cap].min, attachment)
    end

    def self.validate_caption!(network, text, client: nil)
      return true if text.nil? || text == ""
      raise Failure.new(:format) if text.is_a?(String) && text.valid_encoding? && text.match?(/\A[[:space:]]*\z/)
      limit = CAPTION_DEFAULTS.fetch(network) { raise Failure.new(:unsupported) }
      if network == "telegram" && client.respond_to?(:message_caption_limit)
        limit = client.message_caption_limit || limit
      end
      raise Failure.new(:format) unless limit.is_a?(Integer) && limit.positive?
      check_text(network, text, limit, false)
    end

    def self.check_text(network, text, limit, allow_empty)
      unless text.is_a?(String) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) &&
          !text.include?("\0") && (allow_empty || !text.strip.empty?)
        raise Failure.new(:format)
      end
      if network == "telegram"
        raise TooLong.new(limit, :characters) if text.length > limit
        raise TooLong.new(TELEGRAM_BYTES, :bytes) if text.bytesize > TELEGRAM_BYTES
      else
        # Match the bridge checks and count supplementary characters as two UTF-16 units.
        units = text.length
        units += text.each_codepoint.count { |code| code > 0xffff } unless text.ascii_only? || units > limit
        raise TooLong.new(limit, :utf16) if units > limit
      end
      true
    end
    private_class_method :check_text
  end
end
