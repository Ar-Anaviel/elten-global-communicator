module Communicator
  class LiveHistory
    attr_reader :chat

    def initialize(chat, items, cursor)
      @chat, @items, @cursor = chat, items.dup, cursor
    end

    def fetch(connections, snapshot, token)
      current = snapshot.chats.find { |item| @chat.same_thread?(item) }
      return unless current
      return if current.revision && current.revision == @chat.revision &&
        current.preview == @chat.preview && current.time == @chat.time && current.states == @chat.states &&
        current.unread == @chat.unread
      client = connections.for_network(current.account.network)
      return unless client
      page = client.history(current, nil, token)
      items = page.items
      removed = page.removed_ids
      cursor = page.cursor
      known = @items.to_h { |entry| [entry.id, entry] }
      visited = {}
      while cursor && !known.empty? && items.none? { |entry| known.key?(entry.id) } && visited.size < 10
        break if visited[cursor]
        visited[cursor] = true
        token.raise_if_cancelled!
        older = client.history(current, cursor, token)
        removed = removed.merge(older.removed_ids) unless older.removed_ids.empty?
        items = Page.merge_rows(older.items, items)
        cursor = older.cursor
      end
      if cursor && (overlap = items.find { |entry| known.key?(entry.id) })
        prefix = @items.take_while { |entry| entry.id != overlap.id }
        if client.is_a?(Messenger)
          groups = items.map(&:attachment).grep(MediaGroup)
          prefix.reject! { |old| groups.any? { |group| group.overlaps?(old.attachment) } }
          page = page.with(read_through: :all) if current.unread.zero?
        end
        if client.is_a?(Messenger) && current.states
          # Messenger reports revoked rows only. Missing IDs remain valid.
          prefix.map! do |message|
            marker = current.states[message.id]
            if marker && marker.mine == message.mine && marker.time == message.time
              marker
            elsif page.covers_read?(message)
              message.with(unread: false)
            else
              message
            end
          end
        elsif current.states
          prefix = prefix.filter_map do |message|
            state = current.states[message.id]
            next unless state && state.first == message.mine
            next Message.removed(message.id, state[1], message.time, message.mine, state[5]) if state[4] == :deleted
            next message if message.deleted
            message.with(sender: state[1], status: state[2], unread: state[3].nil? ? message.unread : state[3])
          end
        elsif page.read_through
          prefix.map! { |message| page.covers_read?(message) ? message.with(unread: false) : message }
        end
        unless prefix.empty?
          items = Page.merge_rows(prefix, items)
          cursor = @cursor
          if client.is_a?(WhatsApp) && current.states && current.states.size > items.size
            cursor = items.first.id
          end
        end
      end
      Page.new(Page.retain_deletions(items, known), cursor, nil, removed)
    end
  end
end
