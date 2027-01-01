module Communicator
  module Forwarding
    Result = Data.define(:accepted, :reason)

    def self.unchanged?(before, current)
      current && before.deleted == current.deleted && before.id == current.id && before.time == current.time && before.mine == current.mine &&
        before.text == current.text && before.reply_to == current.reply_to && before.attachment == current.attachment &&
        before.voice_seconds == current.voice_seconds && before.forward_revision == current.forward_revision &&
        before.media_revision == current.media_revision
    end

    def forwardable?(chat, item)
      return false if !item || item.deleted || item.forwardable == false || %w[PENDING FAIL_RETRIABLE FAIL_PERMANENT].include?(item.status)
      source = thread_source(chat.key)
      source.respond_to?(:forward_messages) || (source.respond_to?(:forward_message) && item.forwardable == true)
    end

    def forward_destinations(chat)
      source = thread_source(chat.key)
      return [] unless source
      @inbox.chats.values.select do |target|
        next false if target.key == chat.key || !target.writable? || @inbox.hidden?(target.key)
        next false unless target.account == chat.account
        if source.respond_to?(:end_to_end)
          mode = source.end_to_end(chat)
          next false if mode.nil? || mode != source.end_to_end(target)
        end
        true
      end.sort_by { |target| -@inbox.preview_for(target).time.to_i }
    end

    def forward_messages(chat, items, target)
      generation = check_session
      log = @diagnostics
      network = chat.account.network
      log.detail(:forward_check, :start, network: network, total: items.size, group: target&.group)
      source = thread_source(chat.key)
      raise Failure.new(:unavailable) unless source && target && items.any? && items.map(&:id).uniq.size == items.size
      raise Failure.new(:denied) unless items.all? { |item| forwardable?(chat, item) }
      check_forward_target(chat, target, generation)
      log.detail(:forward_check, :ready, network: network, total: items.size, grouped: source.respond_to?(:forward_messages))
      if source.respond_to?(:forward_messages)
        accepted = with_chat(chat, nil, true, timeout: 55, writing: false) do |client, token|
          client.forward_messages(chat, items, target, token)
        end
        after_send(target) if accepted.any?
        log.detail(:forward_result, accepted.size == items.size ? :ok : :partial, network: network,
          completed: accepted.size, total: items.size)
        return Result.new(accepted, accepted.size == items.size ? nil : :partial)
      end

      # Check the whole selection before dispatch. Bridges also check each original
      # during the send, as edits and removals can arrive between requests.
      items.each do |item|
        MessageLimits.validate!(target.account.network, item.text, client: source, attachment: item.attachment || item.voice_seconds)
      end
      with_chat(chat, nil, timeout: 55) do |client, token|
        items.each do |item|
          token&.raise_if_cancelled!
          fresh = client.message_info(chat, item.id, token).message
          raise Failure.new(:unavailable) unless Forwarding.unchanged?(item, fresh)
          raise Failure.new(:denied) unless fresh.forwardable == true
        end
      end
      accepted = []
      begin
        items.each do |item|
          check_forward_target(chat, target, generation)
          title = Language.text("Forwarding the attachment. Press Escape to stop waiting.") if item.attachment
          with_chat(chat, title, true, timeout: item.attachment ? AttachmentTransfer::TASK_TIMEOUT : 65, writing: false) do |client, token|
            client.forward_message(chat, item, target, token)
          end
          accepted << item.id
          log.detail(:forward_result, :ok, network: network, completed: accepted.size, total: items.size)
        end
        Result.new(accepted, nil)
      rescue Failure => e
        raise if accepted.empty?
        log.detail(:forward_result, e.reason, network: network, completed: accepted.size, total: items.size, error: e)
        Result.new(accepted, e.reason)
      ensure
        after_send(target) if accepted.any? && generation == check_session
      end
    rescue Failure => e
      log&.detail(:forward_result, e.reason, network: network, completed: 0, total: items.size, error: e)
      raise
    end

    private

    def check_forward_target(chat, target, generation)
      raise Failure.new(:unavailable) unless generation == check_session
      current = @inbox.chats[target.key]
      unless current && current.account == target.account && current.title == target.title && current.group == target.group &&
          forward_destinations(chat).include?(current)
        raise Failure.new(:unavailable)
      end
    end
  end
end
