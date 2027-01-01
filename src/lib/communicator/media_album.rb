# frozen_string_literal: true

module Communicator
  # A single operation owns the snapshots until all album parts have
  # finished. An item in the control frame is never an inline file or path.
  module MediaAlbum
    LIMITS = { "whatsapp" => 100, "telegram" => 10 }.freeze
    module_function

    def validate(chat, files)
      raise Failure.new(:readonly) unless chat.writable?
      raise Failure.new(:format) unless files.is_a?(Array) && files.size >= 2 && files.first.is_a?(Document)
      limit = LIMITS[chat.account.network]
      raise Failure.new(:album_limit) if limit && files.size > limit
      kind = files.first.media_kind
      unless %i[image video].include?(kind) && files.all? { |file| file.is_a?(Document) && file.media_kind == kind && file.valid? }
        raise Failure.new(:format)
      end
      # Account, names and transfer IDs must fit the bridge control frame.
      # Check before allocating any copies, including for large videos.
      if chat.account.network == "messenger"
        request = { "op" => "album", "account" => chat.account.id, "chat" => chat.id,
          "items" => item_fields(files) { "0" * 32 } }
        raise Failure.new(:album_limit) if JSON.generate(request).bytesize + 1 > BridgePipe::REQUEST_LIMIT
      end
      kind
    end

    def with_files(files, token)
      owned = []
      prepared = files.each_with_index.map do |file, index|
        token.raise_if_cancelled!
        if file.bytes.is_a?(AttachmentTransfer)
          file
        else
          snapshot = file.disk_snapshot(token, album_index: index + 1)
          owned << snapshot
          file.with(bytes: snapshot)
        end
      end
      token.raise_if_cancelled!
      yield prepared
    ensure
      owned.reverse_each { |snapshot| MediaTrace.cleanup(snapshot, files.first.media_kind) }
    end

    def validate_transfers(files)
      seen = {}
      files.each do |file|
        transfer = file.bytes
        raise Failure.new(:format) unless transfer.is_a?(AttachmentTransfer) && !seen[transfer.id]
        seen[transfer.id] = true
      end
    end

    def items(files)
      validate_transfers(files)
      item_fields(files) { |file| file.bytes.id }
    end

    def item_fields(files)
      files.map { |file| file.upload_fields.merge("transfer" => yield(file)) }
    end
    private_class_method :item_fields
  end
end
