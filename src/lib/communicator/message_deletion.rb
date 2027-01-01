module Communicator
  module MessageDeletion
    SCOPES = [:me, :everyone].freeze
    Permission = Data.define(:revision, :scopes)

    def self.sent?(item)
      item && !%w[PENDING FAIL_RETRIABLE FAIL_PERMANENT].include?(item.status)
    end

    # Read receipts and reactions may change during the confirmation dialogue.
    # An edit, a different author or a replacement attachment invalidates it.
    def self.check!(original, current)
      unless sent?(original) && sent?(current) && Forwarding.unchanged?(original, current) &&
          original.sender == current.sender && original.actions&.edited == current.actions&.edited &&
          original.deletion&.revision == current.deletion&.revision
        raise Failure.new(:unavailable)
      end
    end

    def self.permitted!(item, scope)
      raise Failure.new(:format) unless SCOPES.include?(scope)
      raise Failure.new(:denied) unless item.deletion&.scopes&.include?(scope)
    end

    def can_delete_message?(chat, item)
      return false unless MessageDeletion.sent?(item)
      source = thread_source(chat.key)
      return false unless source.respond_to?(:delete_message_scopes) && source.respond_to?(:delete_message)
      # TDLib reports the permissions per message, on demand.
      return !!item.forward_revision if direct_network(chat) == "telegram"
      !!item.deletion&.scopes&.any?
    end

    def delete_message_scopes(chat, item)
      raise Failure.new(:unsupported) unless can_delete_message?(chat, item)
      deletion_choices(chat, [item]).keys
    end

    def delete_message(chat, item, scope)
      raise Failure.new(:unsupported) unless can_delete_message?(chat, item)
      raise Failure.new(:format) unless SCOPES.include?(scope)
      accepted = with_chat(chat, Language.text("Deleting message"), true, timeout: 55, writing: false) do |source, token|
        source.delete_message(chat, item, scope, token)
      end
      unless accepted == true || (accepted.is_a?(Message) && accepted.deleted && accepted.id == item.id && scope == :everyone)
        raise Failure.new(:uncertain)
      end
      @diagnostics.detail(:delete_result, :ok, network: chat.account.network, delete_scope: scope, accepted: true)
      forget_deleted_message(chat, item)
      after_change
      accepted
    rescue Failure => e
      @diagnostics.detail(:delete_result, e.reason, network: chat.account.network, delete_scope: scope, error: e)
      @next_poll = 0 if e.reason == :uncertain
      raise
    end

    # Each choice owns the exact set shown in the confirmation. Changes in
    # rights never expand that set or cause a change to another scope.
    def deletion_choices(chat, items)
      validate_selection!(items)
      eligible = items.select { |item| can_delete_message?(chat, item) }
      return {} if eligible.empty?
      choices = SCOPES.to_h { |scope| [scope, []] }
      with_chat(chat, Language.text("Checking deletion options"), timeout: 55 + eligible.size * 5) do |source, token|
        eligible.each do |item|
          token&.raise_if_cancelled!
          allowed = source.delete_message_scopes(chat, item, token)
          raise Failure.new(:format) unless allowed.is_a?(Array) && (allowed - SCOPES).empty?
          (SCOPES & allowed).each { |scope| choices[scope] << item }
        end
      end
      choices.each do |scope, targets|
        @diagnostics.detail(:delete_check, targets.empty? ? :empty : :ready,
          network: chat.account.network, delete_scope: scope, count: targets.size, total: items.size)
      end
      choices.reject { |_, targets| targets.empty? }
    end

    BatchResult = Data.define(:changes, :reason)

    def delete_messages(chat, items, scope)
      generation = check_session
      validate_selection!(items)
      raise Failure.new(:format) unless SCOPES.include?(scope)
      raise Failure.new(:unsupported) unless items.all? { |item| can_delete_message?(chat, item) }
      changes = {}
      source = thread_source(chat.key)
      if source.respond_to?(:delete_messages)
        # TDLib verifies every ID and accepts one request for the entire set.
        ok = with_chat(chat, Language.text("Deleting messages"), true, timeout: 55 + items.size * 5, writing: false) do |client, token|
          client.delete_messages(chat, items, scope, token)
        end
        raise Failure.new(:uncertain) unless ok == true
        items.each do |item|
          changes[item.id] = nil
          forget_deleted_message(chat, item)
        end
        after_change
      else
        # These protocols take one ID per request. Recheck the whole set
        # before the first write, then the adapter checks each write again.
        if items.size > 1 && deletion_choices(chat, items)[scope] != items
          raise Failure.new(:denied)
        end
        items.each do |item|
          raise Failure.new(:unavailable) unless generation == check_session && thread_source(chat.key).equal?(source)
          response = delete_message(chat, item, scope)
          changes[item.id] = response.is_a?(Message) ? response : nil
        end
      end
      @diagnostics.detail(:delete_result, :ok, network: chat.account.network, delete_scope: scope,
        total: items.size, completed: changes.size)
      BatchResult.new(changes, nil)
    rescue Failure => e
      @diagnostics.detail(:delete_result, e.reason, network: chat.account.network, delete_scope: scope,
        total: items.size, completed: changes&.size || 0, error: e)
      @next_poll = 0 if e.reason == :uncertain
      raise if !changes || changes.empty?
      BatchResult.new(changes, e.reason)
    end

    private def validate_selection!(items)
      raise Failure.new(:unavailable) if items.empty? || items.map(&:id).uniq.size != items.size
    end

    def forget_deleted_message(chat, item)
      forget_deleted_ids(chat, [item.id])
      @watch = @live_page = nil if @active == chat.key && chat.same_thread?(@inbox.chats[chat.key])
    end

    def forget_deleted_ids(chat, ids)
      return if ids.empty?
      return unless chat.same_thread?(@inbox.chats[chat.key])
      ids.each do |id|
        @read_queue.delete([chat.key, id])
        @read_queue.delete([chat.key, id, :played])
        @inbox.bookmark(chat.key, id, false) if @inbox.bookmarked?(chat.key, id)
      end
      @media_cache&.forget_message_ids(chat, ids) if direct_network(chat)
    end
  end
end
