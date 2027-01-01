module Communicator
  module NewConversation
    def new_chat_networks
      @inbox.enabled.select do |key|
        connected_network?(key) && (direct?(key) || connection_failure(key) != :unavailable)
      end
    end

    def new_chat_accounts(network)
      check_session
      clear_recipients
      raise Failure.new(:unavailable) unless new_chat_networks.include?(network)
      return [] if direct?(network)
      client = @source.beeper
      accounts = perform(Language.text("Checking Beeper Desktop accounts")) do |token|
        client.contact_accounts([network], token)
      end
      unless accounts.is_a?(Array) && accounts.all? { |a| a.is_a?(Account) && a.network == network }
        raise Failure.new(:format)
      end
      raise Failure.new(:unavailable) if accounts.empty?
      accounts
    end

    def conversation_groups(network, account: nil, include_older: false)
      return [] unless new_chat_networks.include?(network)
      if direct?(network)
        return [] if account
      else
        return [] unless account.is_a?(Account) && account.network == network
      end
      chats = @inbox.chats.values
      if include_older && @inbox.more?
        client = @source.for_network(network)
        options = account ? { only_account: account } : {}
        chats = @diagnostics.track(:chats) do
          page = perform(Language.text("Searching for groups")) do |token|
            client.snapshot([network], Inbox::MAX_LIMIT, token, **options)
          end
          raise Failure.new(page.errors.first.last) if page.errors.any?
          page.chats
        end
      end
      chats.select do |chat|
        chat.group && chat.writable? && chat.account.network == network &&
          (!account || chat.account == account) && !@inbox.hidden?(chat.key)
      end.uniq(&:key).sort_by { |chat| [-chat.time.to_i, chat.title.downcase] }
    end

    def clear_recipients
      @recipient_client.clear_contacts if @recipient_client.respond_to?(:clear_contacts)
      @recipients = @recipient_client = @recipient_version = @recipient_account = nil
    end

    def search_contacts(network, query, account: nil)
      version = check_session
      clear_recipients
      raise Failure.new(:unavailable) unless new_chat_networks.include?(network)
      raise Failure.new(:format) unless query.is_a?(String) && query.size <= 120
      client = @source.for_network(network)
      if client.equal?(@source.beeper)
        raise Failure.new(:unavailable) unless account.is_a?(Account) && account.network == network
      elsif account
        raise Failure.new(:unavailable)
      end
      log = @diagnostics
      results = perform(Language.text("Searching for a recipient"), timeout: 25) do |token|
        log.track(:contacts) do
          account ? client.search_contacts(query.strip, token, account: account) : client.search_contacts(query.strip, token)
        end
      end
      unless results.is_a?(Array) && results.size <= 30 && results.all? { |r| r.is_a?(Recipient) && r.network == network && !r.title.to_s.empty? }
        raise Failure.new(:format)
      end
      @recipient_client = client
      @recipient_account = account
      @recipient_version = version
      @recipients = results.freeze
    end

    def existing_conversation(recipient)
      client = recipient_client(recipient)
      account = @recipient_account
      id = if account || client.is_a?(Telegram)
        perform(Language.text("Checking the conversation")) do |token|
          account ? client.contact_chat_id(recipient, token, account: account) : client.contact_chat_id(recipient, token)
        end
      else
        recipient.chat_id
      end
      return unless id
      account ||= client.account
      raise Failure.new(:history_unavailable) unless id.is_a?(String) && account&.network == recipient.network
      key = [recipient.network, account.id, id]
      raise Failure.new(:hidden_chat) if @inbox.hidden?(key)
      if !@inbox.chats.key?(key) || @inbox.chats[key].title.empty?
        @inbox.expand(all: true) if @inbox.more?
        refresh(quiet: true, active: key)
        recipient_client(recipient)
      end
      chat = @inbox.chats[key]
      raise Failure.new(:history_unavailable) unless chat && chat.account == account
      raise Failure.new(:history_unavailable) if chat.group || chat.title.empty?
      raise Failure.new(:readonly) if chat.readonly
      clear_recipients
      chat
    end

    def recipient_client(recipient)
      unless check_session == @recipient_version && @recipients&.any? { |r| r.equal?(recipient) } &&
          new_chat_networks.include?(recipient.network)
        raise Failure.new(:unavailable)
      end
      client = @source.for_network(recipient.network)
      raise Failure.new(:unavailable) unless client && client.equal?(@recipient_client)
      client
    end
    private :recipient_client

    def validate_first_message!(recipient, text)
      client = recipient_client(recipient)
      raise Failure.new(:unavailable) if recipient.chat_id
      MessageLimits.validate!(recipient.network, text, client: client)
      client
    end

    def start_chat(recipient, text)
      log = @diagnostics
      client = validate_first_message!(recipient, text)
      account = @recipient_account
      @recipients = nil
      begin
        id = perform(nil, true, timeout: client.is_a?(Messenger) ? 55 : 30) do |token|
          log.track(:first_message) do
            if account
              client.start_chat(recipient, text, token, account: account) { |key| @inbox.hidden?(key) }
            else
              client.start_chat(recipient, text, token)
            end
          end
        end
      ensure
        clear_recipients
      end
      log.detail(:send_result, :ok, network: recipient.network, action: :new_chat, accepted: true)
      @next_poll = 0
      previous = @inbox.chats
      begin
        refresh(quiet: true)
      rescue Failure => e
        log.detail(:send_display, :sync_failed, network: recipient.network, accepted: true, error: e)
        return nil
      end
      chat = @inbox.chats.values.find do |item|
        !item.group && item.account.network == recipient.network && item.id == id && (!account || item.account == account)
      end
      if chat && (old = previous[chat.key]) && old.same_thread?(chat) && old.time == chat.time && old.preview == chat.preview
        @inbox.sent(chat)
      end
      log.detail(:send_display, chat ? :ok : :pending, network: recipient.network, visible: !!chat, accepted: true)
      chat
    end
  end
end
