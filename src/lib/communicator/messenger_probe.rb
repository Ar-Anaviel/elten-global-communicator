module Communicator
  class HistoryFailure < Failure
    REASONS = %i[history_pin history_exhausted history_missing history_unavailable history_failed].freeze
    attr_reader :remaining

    def initialize(reason, remaining)
      @remaining = remaining if remaining.is_a?(Integer) && remaining >= 0
      super(@remaining == 0 ? :history_exhausted : reason)
    end
  end

  class MessengerPipe < BridgePipe
    HELPER = "egc-messenger".freeze
    BUILD = MessengerBuild
    ERRORS = BridgePipe::ERRORS.merge((%i[credentials invalid_code rate_limited account_suspended sms_unavailable binary browser_required encryption send_wait interrupted media_kind_unsupported caption_unsupported] + HistoryFailure::REASONS)
      .to_h { |key| [key.to_s, key] }).freeze

    private

    def failure_reply(response)
      reason = super
      if reason == :unavailable && response.key?("read_reason")
        return case response["read_reason"]
        when "newer_activity" then :ms_read_activity
        when "invalid_sender", "receipt_peer" then :ms_read_sender
        when "system_message" then :ms_read_system
        when "read_storage", "read_transport", "read_cancelled" then :ms_read_failed
        when "account_changed", "thread_unavailable", "message_missing", "wrong_thread",
            "invalid_time", "last_changed", "album_changed", "thread_changed" then :ms_read_changed
        else reason
        end
      end
      return reason unless HistoryFailure::REASONS.include?(reason)
      HistoryFailure.new(reason, response["attempts_remaining"])
    end

    def confirm_pending_send(job, response)
      raise Failure.new(:format, ipc_issue: :confirmation_phase) unless job.sending
      # send_ready always requires an answer. Choose it only once the write
      # lock is ours so cancellation while waiting cannot authorise a send.
      write_line(job) do
        operation = @stopping || job.abandoned? ? "cancel_send" : "continue_send"
        job.line = encode("op" => operation, "nonce" => response.fetch("nonce"))
      end
    end
  end

  class MessengerProbe
    attr_reader :call_thread, :voice_codec, :group_dial

    def initialize(pipe, diagnostics)
      @pipe, @log = pipe, diagnostics
    end

    def check(token)
      response = @log.track(:ms_bridge) do
        hello = @pipe.call({ "op" => "hello" }, token)
        unless hello["protocol"] == 1 && hello["library"] == "messagix" &&
            hello["version"] == MessengerBuild::VERSION && hello["live"] == true
          raise Failure.new(:binary)
        end
        hello
      end
      @log.track(:ms_keys) do
        raise Failure.new(:binary) unless response["e2ee"] == true
        @call_thread = response["call_thread"] == true
        @voice_codec = response["voice_call"] == "pcm48"
        @group_dial = @voice_codec && response["voice_group_dial"] == true
        true
      end
    end
  end

  module MessengerDiagnostics
    def check_messenger(pipe: nil)
      check_session
      raise Failure.new(:busy) if @operation || @pairing
      pipe ||= MessengerPipe.new(@host)
      probe = MessengerProbe.new(pipe, @diagnostics)
      @diagnostics.begin_attempt
      perform(Language.text("Checking the Messenger module")) { |token| probe.check(token) }
    ensure
      pipe.respond_to?(:shutdown) ? pipe.shutdown : pipe&.close
    end
  end
end
