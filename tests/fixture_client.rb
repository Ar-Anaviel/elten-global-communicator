module Communicator
  class FixtureClient
    attr_reader :account

    def self.connect(hub)
      hub.check_session
      enabled = hub.configured
      enabled = NETWORKS.keys if enabled.empty?
      hub.instance_variable_set(:@configured, enabled.freeze)
      hub.inbox.enable(enabled)
      clients = enabled.to_h { |network| [network.to_sym, new(network)] }
      sources = Connections.new(**clients)
      snapshot = Snapshot.new(clients.values.flat_map { |client| client.snapshot(enabled, 100, nil).chats }, [], false)
      hub.send(:attach, sources, snapshot, enabled)
    end

    def recovery = nil
    def needs_pin = false
    def typing?(*) = false
    def drain_calls = []
    def close = nil
    def prefetch_voice(*) = nil
    def poll_supported?(*) = false

    INCOMING = MessageActionsState.new(false, false, true, nil)
    OUTGOING = MessageActionsState.new(true, false, true, nil)

    def initialize(service)
      @account = Account.new(service, "fixture-#{service}", "Fixture")
      @threads = {}
      @last_id = Hash.new(0)
      now = Time.now
      [
        ["telegram", "Ola", "Czy jutro o siedemnastej Ci pasuje?", 3, 1],
        ["whatsapp", "Rodzinny czat", "Widzimy się na dworcu?", 8, 2],
        ["messenger", "Ola", "Przesyłam plan wycieczki.", 24, 0],
        ["telegram", "Klub książki", "Następne spotkanie w środę.", 35, 0]
      ].each_with_index do |(network, title, text, minutes, unread), index|
        next unless network == service
        stamp = now - minutes * 60
        messages = if network == "whatsapp"
          reactions = [Reaction.new("👍", "Jan", false, 1)]
          [Message.new("1", "Marta", text, stamp - 60, false, false, nil, true, nil, INCOMING.with(reactions: reactions), nil),
           Message.new("2", "Jan", "Tak, przy wejściu od strony parku.", stamp, false, false, "1", true, nil, INCOMING, nil)]
        else
          [Message.new("1", title, text, stamp, false, false, nil, unread.positive?, nil, INCOMING, nil)]
        end
        chat = Chat.new(account, index.to_s, title, stamp, unread, messages.last.id, false, false, nil, network == "whatsapp", nil, nil,
          messages.last.sender, false, nil)
        @threads[chat.key] = [chat, messages.map { |m| with_permissions(m) }]
      end
    end

    def snapshot(networks, _limit, _token, active: nil)
      chats = @threads.values.map(&:first).select { |chat| networks.include?(chat.account.network) }
      Snapshot.new(chats, [], false)
    end

    def history(chat, _cursor, _token)
      Page.new(@threads.fetch(chat.key).last.dup, nil)
    end

    def message_info(chat, id, _token)
      item = @threads.fetch(chat.key).last.find { |message| message.id == id }
      raise Failure.new(:unavailable) unless item
      MessageInfo.new(item, :sent, [], [])
    end

    def send_text(chat, text, token, reply_to: nil)
      MessageLimits.validate!(chat.account.network, text)
      message_info(chat, reply_to, token) if reply_to
      thread = @threads.fetch(chat.key)
      item = Message.new(next_message_id(thread), "", text, Time.now, true, false, reply_to, false, nil, OUTGOING, nil)
      append_sent(thread, item)
    end

    def send_document(chat, document, _token, caption: nil)
      thread = @threads.fetch(chat.key)
      kind = document.media_kind == :image ? "photo" : document.media_kind.to_s
      media = MediaInfo.build(kind, document.name, document.size, nil)
      item = Message.new(next_message_id(thread), "", caption.to_s, Time.now, true, media, nil, false, nil, INCOMING, nil)
      append_sent(thread, item)
    end

    def append_sent(thread, item)
      thread.last.map! { |message| message.unread ? message.with(unread: false) : message }
      thread.last << with_permissions(item)
      thread[0] = thread.first.with(time: item.time, preview: nil, last_sender: nil, last_mine: true,
        unread: thread.first.reminder ? 1 : 0, outgoing_id: item.id)
      item.id
    end
    private :append_sent

    def edit_message(chat, message, text, _token)
      MessageLimits.validate!(chat.account.network, text)
      update_message(chat, message) do |item|
        raise Failure.new(:readonly) unless item.mine && item.actions.editable
        item.with(text: text, actions: item.actions.with(edited: true))
      end
    end

    def delete_message_scopes(chat, message, token)
      MessageDeletion.check!(message, message_info(chat, message.id, token).message)
      [:me]
    end

    def delete_message(chat, message, scope, token)
      raise Failure.new(:denied) unless delete_message_scopes(chat, message, token).include?(scope)
      thread = @threads.fetch(chat.key)
      messages = thread.last
      @last_id[chat.key] = [@last_id[chat.key], messages.last.id.to_i].max
      messages.delete_if { |entry| entry.id == message.id }
      last = messages.last
      thread[0] = thread.first.with(time: last&.time || chat.time, preview: last&.mine ? nil : last&.id,
        last_sender: last&.sender, last_mine: last&.mine, outgoing_id: last&.mine ? last.id : nil,
        unread: thread.first.reminder ? 1 : messages.count(&:unread))
      true
    end

    private def next_message_id(thread)
      key = thread.first.key
      @last_id[key] = [@last_id[key], thread.last.last&.id.to_i].max + 1
      @last_id[key].to_s
    end

    def react(chat, message, emoji, _token)
      update_message(chat, message) do |item|
        item.with(actions: item.actions.with(reaction: emoji.empty? ? nil : emoji))
      end
    end

    def update_message(chat, message)
      messages = @threads.fetch(chat.key).last
      index = messages.index { |item| item.id == message.id }
      raise Failure.new(:unavailable) unless index && messages[index] == message
      messages[index] = yield messages[index]
    end

    def read(chat, id, _token)
      thread = @threads.fetch(chat.key)
      raise Failure.new(:unavailable) unless id && thread.last.last&.id == id
      thread.last.map! { |message| message.unread ? message.with(unread: false) : message }
      thread[0] = thread.first.with(unread: 0, reminder: false)
      { "unread" => 0 }
    end

    def read_message(chat, message, _token)
      thread = @threads.fetch(chat.key)
      index = thread.last.index { |entry| entry.id == message.id }
      raise Failure.new(:unavailable) unless index
      (0..index).each do |position|
        entry = thread.last[position]
        thread.last[position] = entry.with(unread: false) if entry.unread && !entry.mine
      end
      thread[0] = thread.first.with(unread: thread.last.count(&:unread))
      thread.first.unread
    end

    def unread(chat, _token)
      thread = @threads.fetch(chat.key)
      thread[0] = thread.first.with(unread: [thread.first.unread, 1].max, reminder: true)
    end
    def with_permissions(item)
      permission = MessageDeletion::Permission.new(item.id, [:me])
      item.with(deletion: permission, forward_revision: item.id, forwardable: true)
    end

    def forward_message(_chat, message, target, token)
      send_text(target, message.text, token)
    end
  end
end
