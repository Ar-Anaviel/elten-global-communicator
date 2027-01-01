module Communicator
  module TelegramUploads
    RIGHTS = {
      "inputMessageVoiceNote" => [:send_voice, "can_send_voice_notes", :td_voice_denied],
      "inputMessageAudio" => [:send_voice, "can_send_audios", :td_audio_denied],
      "inputMessageDocument" => [:document, "can_send_documents", :td_document_denied],
      "inputMessagePhoto" => [:document, "can_send_photos", :td_photo_denied],
      "inputMessageVideo" => [:document, "can_send_videos", :td_video_denied],
      "inputMessagePoll" => [:send_poll, "can_send_polls", :td_poll_denied]
    }.freeze
    FILE_TYPES = { document: "Document", image: "Photo", video: "Video" }.freeze

    def send_document(chat, document, token, reply_to: nil, caption: nil)
      raise Failure.new(:format) unless document.is_a?(Document) && document.valid?
      transfer = Transfer.new(document.name, document.bytes, document.media_kind)
      content = document_content(document, transfer)
      send_content(chat, content, token, reply_to, transfer) do
        attach_caption(content, caption)
        prepare_document(content, document, token)
      end
    end

    def send_voice(chat, note, token, reply_to: nil)
      unless note.is_a?(VoiceNote) && note.valid? && (note.kind == :audio || note.bytes.getbyte(37) == 1)
        raise Failure.new(:recording_format)
      end
      # TDLib maps .ogg to audio/ogg. The content type sets the voice flag.
      # Never supply the source path, title, artist or album art from an import.
      transfer = Transfer.new("#{note.kind}.ogg", note.bytes, note.kind)
      content = if note.kind == :audio
        { "@type" => "inputMessageAudio", "audio" => { "@type" => "inputAudio",
          "audio" => transfer.file, "duration" => note.seconds, "title" => "", "performer" => "" } }
      else
        { "@type" => "inputMessageVoiceNote", "voice_note" => { "@type" => "inputVoiceNote",
          "voice_note" => transfer.file, "duration" => note.seconds, "waveform" => "" } }
      end
      send_content(chat, content, token, reply_to, transfer)
    end

    def send_poll(chat, question, options, token, anonymous: true, multiple: false, reply_to: nil)
      unless [true, false].include?(anonymous) && Poll.valid?("telegram", question, options, multiple)
        raise Failure.new(:format)
      end
      content = { "@type" => "inputMessagePoll", "question" => formatted_text(question),
        "options" => options.map { |option| { "@type" => "inputPollOption", "text" => formatted_text(option) } },
        "is_anonymous" => anonymous, "allows_multiple_answers" => multiple, "allows_revoting" => true,
        "type" => { "@type" => "inputPollTypeRegular", "allow_adding_options" => false } }
      send_content(chat, content, token, reply_to, Transfer.new)
    end

    private

    def document_content(document, transfer)
      type = FILE_TYPES.fetch(document.media_kind) { raise Failure.new(:format) }
      field = type.downcase
      { "@type" => "inputMessage#{type}", field => { "@type" => "input#{type}", field => transfer.file } }
    end

    def prepare_document(content, document, token)
      if document.media_kind == :document
        content.fetch("document")["disable_content_type_detection"] = true
      else
        field = FILE_TYPES.fetch(document.media_kind).downcase
        content.fetch(field).merge!(TelegramUploadMetadata.read(document, token))
      end
    end

    def formatted_text(text)
      { "@type" => "formattedText", "text" => text, "entities" => [] }
    end

    def attach_caption(content, text)
      return if text.nil? || text == ""
      MessageLimits.validate_caption!("telegram", text, client: self)
      content["caption"] = formatted_text(text.dup.freeze)
    end

    # Recipient and reply checks can deliver an updateOption or an account
    # change after the editor's limit was checked. Never send truncated text.
    def recheck_caption(content)
      return unless content["caption"]
      MessageLimits.validate_caption!("telegram", content["caption"]["text"], client: self)
    end

    # Compare only final acknowledgements. A partial event without a
    # formattedText field does not say that the server dropped the caption.
    def caption_warning(input, messages)
      expected = input.dig("caption", "text")
      return unless expected
      type = input["@type"].sub(/\AinputMessage/, "message")
      echoes = messages.map do |message|
        content = message["content"]
        next unless content.is_a?(Hash) && content["@type"] == type
        caption = content["caption"]
        next unless caption.is_a?(Hash) && caption["@type"] == "formattedText"
        text = caption["text"]
        normalised_caption(text) if text.is_a?(String) && text.valid_encoding?
      end
      return if echoes.first.nil?
      visible = echoes.compact.reject(&:empty?)
      return :caption_omitted if visible.empty?
      :caption_unconfirmed unless visible == [normalised_caption(expected)]
    end

    def normalised_caption(text)
      text.delete("\r").tr("\t", " ").strip
    end

    def poll_visibility(content)
      poll = content["poll"]
      return :unknown unless poll.is_a?(Hash) && poll["question"].is_a?(Hash) && poll["options"].is_a?(Array)
      parts = [poll["question"], content["description"]]
      poll["options"].each { |option| parts << option["text"] if option.is_a?(Hash) }
      parts.any? { |part| part.is_a?(Hash) && telegram_spoiler?(part) } ? :hidden : :visible
    end

    def poll_text(content)
      case poll_visibility(content)
      when :unknown then return Language.text("Poll.")
      when :hidden then return Language.text("Message with hidden content.")
      end
      poll = content["poll"]
      lines = [poll["is_closed"] ? Language.text("Poll closed.") : Language.text("Poll."), poll["question"]["text"]]
      lines << content["description"]["text"] if content["description"].is_a?(Hash)
      options, order = poll.values_at("options", "option_order")
      if order.is_a?(Array) && order.size == options.size && order.all?(Integer) && order.sort == options.each_index.to_a
        options = order.map { |index| options[index] }
      end
      options.each_with_index do |option, index|
        next unless option.is_a?(Hash) && option["text"].is_a?(Hash)
        line = Language.text("%{number}. %{option}") % { number: index + 1, option: option["text"]["text"] }
        line += " " + Language.text("Your choice.") if option["is_chosen"] == true
        count = option["voter_count"]
        if poll["can_see_results"] == true && count.is_a?(Integer) && count >= 0
          line += " " + Language.text("Number of votes. %{count}.") % { count: count }
        end
        lines << line
      end
      lines.compact.join("\n")
    end

    def verify_content(row, peer, permission, denied, token)
      raise Failure.new(denied) unless row.dig("permissions", permission) == true
      if group?(row)
        if row.dig("type", "@type") == "chatTypeBasicGroup"
          id = row.dig("type", "basic_group_id")
          raise Failure.new(:unavailable) unless positive_id?(id)
          peer = request("getBasicGroup", "basicGroup", token, "basic_group_id" => id)
          raise Failure.new(:unavailable) unless peer["id"] == id && peer["is_active"] == true
        end
        case peer.dig("status", "@type")
        when "chatMemberStatusRestricted"
          unless peer.dig("status", "is_member") && peer.dig("status", "permissions", permission) == true
            raise Failure.new(denied)
          end
        when "chatMemberStatusCreator"
          raise Failure.new(denied) unless peer.dig("status", "is_member") == true
        when "chatMemberStatusAdministrator", "chatMemberStatusMember" then return
        else raise Failure.new(denied)
        end
      elsif row["id"].to_s != @account.id
        raise Failure.new(:unavailable) unless row["id"] == peer["id"]
        raise Failure.new(denied) if permission == "can_send_polls"
        if permission == "can_send_voice_notes" || permission == "can_send_audios"
          info = request("getUserFullInfo", "userFullInfo", token, "user_id" => peer["id"])
          if info["block_list"] || info["outgoing_paid_message_star_count"].to_i.positive? ||
              (permission == "can_send_voice_notes" && info["has_restricted_voice_and_video_note_messages"] != false)
            raise Failure.new(denied)
          end
        end
      end
    end

    def send_options(chat, permission, denied, token)
      row = verify(chat, token, writing: true) do |current, peer|
        verify_content(current, peer, permission, denied, token) if permission
      end
      [row, { "@type" => "messageSendOptions", "disable_notification" => row["default_disable_notification"] == true }]
    end

    def send_content(chat, content, token, reply_to, transfer = nil)
      stage, permission, denied = RIGHTS.fetch(content["@type"], [:reply])
      @log.track(stage, network: :telegram) do
        yield if block_given?
        transfer&.phase(:verify_ms)
        row, options = send_options(chat, permission, denied, token)
        data = { "chat_id" => row["id"], "input_message_content" => content, "options" => options }
        if reply_to
          target = fetch_message(row, reply_to, token)
          rights = properties(row, target, token)
          raise Failure.new(:unavailable) unless rights["can_be_replied"] == true
          data["reply_to"] = { "@type" => "inputMessageReplyToMessage", "message_id" => target["id"] }
        end
        recheck_caption(content)
        invalidate(row)
        sent = if transfer
          @api.with_upload(transfer) do
            transfer.phase(:send_ms)
            pending = submit_content(data, token)
            transfer.complete(@api, pending, token)
          end
        else
          submit_content(data, token)
        end
        remember_own_message(sent)
        caption_warning(content, [sent]) || sent["id"].to_s
      rescue StandardError => e
        result = @log.trace_error(e)
        if denied && result == :denied
          result = denied
          @log.detail(:send_result, denied, network: :telegram, reason: :denied, handled: true, error: e)
          raise Failure.new(denied)
        end
        raise
      ensure
        transfer&.report(@log, result || :ok)
        cleanup_media(transfer.file_id, stage) if transfer&.file_id
      end
    end

    def submit_content(data, token)
      sent = request("sendMessage", "message", token, data)
      unless sent["chat_id"] == data["chat_id"] && sent["is_outgoing"] == true && positive_id?(sent["id"])
        raise Failure.new(:uncertain)
      end
      raise Failure.new(:service) if sent.dig("sending_state", "@type") == "messageSendingStateFailed"
      sent
    end

    class Transfer
      PART = 45 * 1024
      attr_reader :file, :file_id, :sent, :failure, :input_id

      def initialize(name = nil, bytes = nil, kind = :document)
        return unless bytes
        @kind = kind
        @times = {}
        @started = @since = now_ms
        @phase = :prepare_ms
        @bytes = bytes
        @file = { "@type" => "inputFileGenerated", "conversion" => "egk-#{SecureRandom.hex(16)}",
          "original_path" => name, "expected_size" => bytes.bytesize }
      end

      def inspect = "#<TelegramUploads::Transfer>"

      def phase(next_phase)
        return unless @phase
        tick = now_ms
        @times[@phase] = tick - @since
        @since, @phase = tick, next_phase
      end

      def report(log, result, **fields)
        return unless file
        phase(nil)
        log.detail(:media_trace, result, network: :telegram, origin: :upload, kind: @kind,
          elapsed_ms: @since - @started, **fields, **@times)
      end

      def accept(event)
        case event["@type"]
        when "updateFile"
          # TDLib can upload while we generate the file. Only measure an
          # observed pair of remote events, never infer it from local writes.
          data = event["file"]
          return unless @phase && @file_id && data.is_a?(Hash) && data["id"] == @file_id
          remote = data["remote"]
          return unless remote.is_a?(Hash)
          if @upload_start && remote["is_uploading_completed"] == true
            @times[:upload_ms] ||= now_ms - @upload_start
          elsif remote["is_uploading_active"] == true
            @upload_start ||= now_ms
          end
        when "updateFileGenerationStart"
          return unless file && event["conversion"] == file["conversion"]
          id = event["generation_id"]
          if !id.to_s.match?(/\A-?[1-9]\d{0,18}\z/)
            @failure = :format
          elsif !@generation
            @generation = id
            @failure = :format unless event["original_path"] == file["original_path"]
          else
            # A second generator for the same conversion must receive no
            # data, but it still needs a cancellation on exit.
            (@duplicates ||= []) << id if @generation != id
            @failure = :format
          end
        when "updateFileGenerationStop"
          @duplicates&.delete(event["generation_id"])
          if @generation && event["generation_id"] == @generation
            @failure = :service unless @finishing
            @stopped = true
          end
        when "updateMessageSendFailed", "updateMessageSendSucceeded"
          message = event["message"]
          return unless @pending && event["old_message_id"] == @pending && message.is_a?(Hash) && message["chat_id"] == @chat
          return if @sent || @failure
          # A send notification may arrive before the finishFileGeneration
          # reply. Stop the clock at the matching notification itself.
          phase(nil) if @phase == :ack_ms
          if event["@type"] == "updateMessageSendFailed"
            @failure = event.dig("error", "code") == 403 ? :denied : :service
          elsif @finishing && message["is_outgoing"] == true && !message["sending_state"] &&
              message["id"].is_a?(Integer) && message["id"].between?(1, Telegram::MAX_ID)
            @sent = message
          else
            @failure = :uncertain
          end
        when "updateDeleteMessages"
          @failure = :uncertain if @pending && !@sent && event["chat_id"] == @chat && Array(event["message_ids"]).include?(@pending)
        end
      end

      def complete(api, pending, token)
        return pending if !file && !pending["sending_state"]
        bind_pending(pending)
        duration = @bytes.is_a?(AttachmentTransfer) ? AttachmentTransfer::PIPE_TIMEOUT : (file ? 40 : 15)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + duration
        if file
          api.wait_for_upload(token, deadline) { check_state && active_generation }
          generate_file(api, token)
        else
          @finishing = true
        end
        api.wait_for_upload(token, deadline) { check_state && @sent }
        @sent
      rescue Failure => e
        if @finishing && e.reason == :timeout
          Diagnostics.current&.log&.detail(:send_result, :uncertain, network: :telegram, reason: :timeout,
            phase: :finish, handled: true, retry: false, error: e)
          raise Failure.new(:uncertain)
        end
        raise
      end

      def active_generation
        @generation unless @finished || @stopped
      end

      def active_generations = [active_generation, *@duplicates].compact.uniq
      def owns_conversion?(conversion) = file && file["conversion"] == conversion

      def bind_pending(pending, queued: false)
        @chat, @pending = pending.values_at("chat_id", "id")
        raise Failure.new(:uncertain) unless pending.dig("sending_state", "@type") == "messageSendingStatePending"
        return unless file
        @input_id = generated_id(pending["content"])
        raise Failure.new(:uncertain) unless @input_id.is_a?(Integer) && @input_id.between?(1, 2_147_483_647)
        phase(queued ? :wait_ms : :generate_ms)
      end

      private def now_ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

      private def generated_id(content)
        return unless content.is_a?(Hash)
        case [@kind, content["@type"]]
        when [:voice, "messageVoiceNote"] then content.dig("voice_note", "voice", "id")
        when [:audio, "messageAudio"] then content.dig("audio", "audio", "id")
        when [:document, "messageDocument"] then content.dig("document", "document", "id")
        when [:video, "messageVideo"] then content.dig("video", "video", "id")
        when [:image, "messagePhoto"]
          # 'i' is TDLib's original input. Thumbnails and server-generated
          # resolutions are separate files and must never be deleted here.
          sizes = content.dig("photo", "sizes")
          return unless sizes.is_a?(Array)
          inputs = sizes.select { |size| size.is_a?(Hash) && size["type"] == "i" }
          inputs.first.dig("photo", "id") if inputs.one?
        end
      end

      def generate_file(api, token)
        raise Failure.new(:uncertain) unless @input_id && active_generation
        @file_id = @input_id
        if @bytes.is_a?(AttachmentTransfer)
          @bytes.read do |input|
            (0...@bytes.bytesize).step(PART) do |offset|
              yield if block_given?
              check_state
              token.raise_if_cancelled!
              length = [@bytes.bytesize - offset, PART].min
              part = input.read(length)
              raise Failure.new(:media_storage) unless part && part.bytesize == length
              write_part(api, offset, token, part)
            end
          end
          raise Failure.new(:media_storage) unless @bytes.valid?
        else
          (0...@bytes.bytesize).step(PART) do |offset|
            check_state
            write_part(api, offset, token, @bytes.byteslice(offset, PART))
          end
        end
        yield if block_given?
        check_state
        @finishing = true
        phase(:ack_ms)
        result = api.request({ "@type" => "finishFileGeneration", "generation_id" => @generation }, token)
        raise Failure.new(:uncertain) unless result["@type"] == "ok"
        @finished = true
      end

      private

      def check_state
        raise Failure.new(@failure) if @failure
        true
      end

      def write_part(api, offset, token, part)
        data = [part].pack("m0")
        result = api.request({ "@type" => "writeGeneratedFilePart", "generation_id" => @generation,
          "offset" => offset, "data" => data }, token)
        raise Failure.new(:format) unless result["@type"] == "ok"
      ensure
        Secrets.erase(data)
        Secrets.erase(part)
      end
    end
  end
end
