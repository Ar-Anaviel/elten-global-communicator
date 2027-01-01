# frozen_string_literal: true

module Communicator
  module TelegramUploads
    def send_album(chat, documents, token, caption: nil)
      raise Failure.new(:unavailable) unless @account && @account == chat.account
      kind = MediaAlbum.validate(chat, documents)
      MediaAlbum.validate_transfers(documents)
      type = FILE_TYPES.fetch(kind)
      stage, permission, denied = RIGHTS.fetch("inputMessage#{type}")
      @log.track(stage, network: :telegram) do
        parts = documents.map { |doc| Transfer.new(doc.name, doc.bytes, kind) }
        album = Album.new(parts, type)
        contents = documents.zip(parts).map.with_index do |(doc, part), index|
          content = document_content(doc, part)
          # A shared Telegram caption belongs to one item in selection order.
          attach_caption(content, caption) if index.zero?
          prepare_document(content, doc, token)
          content
        end
        parts.each { |part| part.phase(:verify_ms) }
        row, options = send_options(chat, permission, denied, token)
        recheck_caption(contents.first)
        invalidate(row)
        response = nil
        @api.with_upload(album) do
          parts.each { |part| part.phase(:send_ms) }
          response = request("sendMessageAlbum", "messages", token, "chat_id" => row["id"],
            "options" => options, "input_message_contents" => contents)
          album.complete(@api, row["id"], response["messages"], token)
        end
        confirmed = album.confirmed
        caption_warning(contents.first, confirmed) || confirmed.map { |message| message["id"].to_s }
      rescue StandardError => e
        result = @log.trace_error(e)
        if album && album.confirmed.size.between?(1, parts.size - 1)
          result = :album_partial
          raise AlbumFailure.new(album.confirmed.size, parts.size)
        elsif result == :denied && (!response || album.rejected?)
          result = denied
          raise Failure.new(denied)
        elsif response && !album.rejected? && result != :uncertain
          result = :uncertain
          raise Failure.new(:uncertain)
        end
        raise
      ensure
        if album
          confirmed = album.confirmed
          confirmed.each { |message| remember_own_message(message) }
          @log.detail(:album_send, result || :ok, network: :telegram, kind: kind, total: parts.size,
            completed: confirmed.size, remaining: parts.size - confirmed.size, retry: false,
            unconfirmed: %i[uncertain album_partial].include?(result), error: e)
          parts.each_with_index do |part, index|
            status = part.failure || (confirmed.include?(part.sent) ? :ok : result)
            part.report(@log, status, album_index: index + 1, total: parts.size)
          end
          parts.filter_map(&:file_id).uniq.each { |id| cleanup_media(id, stage) }
        end
      end
    end

    # One TDLib request starts several independent file generators. The order
    # of generation and send events is unrelated to the user's selection.
    class Album
      def initialize(parts, type)
        @parts, @type = parts, "message#{type}"
        @conversions = parts.to_h { |part| [part.file.fetch("conversion"), part] }
        raise Failure.new(:format) unless @conversions.size == parts.size
        @generations = {}
      end

      def inspect = "#<TelegramUploads::Album>"
      def owns_conversion?(conversion) = @conversions.key?(conversion)
      def active_generations = @parts.flat_map(&:active_generations).uniq
      def rejected? = @parts.all? { |part| %i[denied service].include?(part.failure) }

      def accept(event)
        case event["@type"]
        when "updateFileGenerationStart"
          part = @conversions[event["conversion"]]
          return unless part
          owner = @generations[event["generation_id"]] ||= part
          @conflict = true unless owner == part
          part.accept(event)
        when "updateFileGenerationStop"
          @generations[event["generation_id"]]&.accept(event)
        when "updateMessageSendFailed", "updateMessageSendSucceeded", "updateFile", "updateDeleteMessages"
          @parts.each { |part| part.accept(event) }
        end
      end

      def complete(api, chat, pending, token)
        unless pending.is_a?(Array) && pending.size == @parts.size && pending.all? { |item|
            item.is_a?(Hash) && item["@type"] == "message" && item["chat_id"] == chat && item["is_outgoing"] == true &&
              item["id"].is_a?(Integer) && item["id"].between?(1, Telegram::MAX_ID)
          } && same_album?(pending)
          raise Failure.new(:uncertain)
        end
        @parts.zip(pending).each { |part, item| part.bind_pending(item, queued: true) }
        raise Failure.new(:uncertain) unless @parts.map(&:input_id).uniq.size == @parts.size
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + AttachmentTransfer::PIPE_TIMEOUT
        waiting = @parts.dup
        until waiting.empty?
          ready = nil
          api.wait_for_upload(token, deadline) do
            check_generators
            ready = waiting.find(&:active_generation)
          end
          ready.phase(:generate_ms)
          ready.generate_file(api, token) { check_generators }
          waiting.delete(ready)
        end
        # TDLib may wait for every item before acknowledging even the first.
        api.wait_for_upload(token, deadline) { @parts.all? { |part| part.sent || part.failure } }
        raise Failure.new(@parts.first.failure) if rejected?
        raise Failure.new(:uncertain) unless confirmed.size == @parts.size
      end

      def confirmed
        messages = @parts.filter_map(&:sent)
        same_album?(messages) ? messages : []
      end

      private

      def check_generators
        raise Failure.new(:uncertain) if @conflict
        failed = @parts.find(&:failure)
        raise Failure.new(failed.failure) if failed
      end

      def same_album?(messages)
        # Pending album IDs are local. The server assigns a new ID on send.
        return false if messages.empty?
        album = messages.first["media_album_id"].to_s
        album.match?(/\A-?[1-9]\d{0,18}\z/) && messages.map { |item| item["id"] }.uniq.size == messages.size &&
          messages.all? { |item| item["@type"] == "message" && item["media_album_id"].to_s == album &&
            item["content"].is_a?(Hash) && item["content"]["@type"] == @type }
      end
    end
  end
end
