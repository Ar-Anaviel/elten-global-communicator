module Communicator
  module TelegramContacts
    def search_contacts(query, token)
      @recipients = []
      raise Failure.new(:format) unless query.is_a?(String)
      @log.track(:selection, network: :telegram) do
        token.raise_if_cancelled!
        @api.drain(token)
        current_account
        list = request("searchContacts", "users", token, "query" => query.strip, "limit" => 30)
        ids = list["user_ids"]
        raise Failure.new(:format) unless ids.is_a?(Array)
        found = ids.first(30).uniq.filter_map do |id|
          token.raise_if_cancelled!
          contact_recipient(user_for(id, token), id)
        end
        current_account
        @recipients = found.freeze
      end
    end

    def clear_contacts
      @recipients = nil
    end

    def contact_chat_id(recipient, token)
      row, = resolve_contact(recipient, token, writing: false)
      # TDLib can return a private chat object before the first message exists.
      if row["last_message"] || row["draft_message"] || Array(row["positions"]).any? ||
          row["unread_count"].to_i.positive? || @rows.key?(row["id"])
        row["id"].to_s
      end
    end

    def start_chat(recipient, text, token)
      MessageLimits.validate!("telegram", text, client: self)
      row, peer = resolve_contact(recipient, token, writing: true)
      chat = preview(current_account, row, peer, {}, @api.chat_revision(row["id"]), token)
      send_text(chat, text, token)
      chat.id
    end

    private

    def resolve_contact(recipient, token, writing:)
      raise Failure.new(:unavailable) unless @recipients&.any? { |entry| entry.equal?(recipient) }
      @log.track(:chat, network: :telegram) do
        token.raise_if_cancelled!
        @api.drain(token)
        current_account
        id = number(recipient.id)
        verify_contact(recipient, id, token)
        if writing
          permission = request("canSendMessageToUser", nil, token, "user_id" => id, "only_local" => false)
          raise Failure.new(:readonly) unless permission["@type"] == "canSendMessageToUserResultOk"
        end
        current_account
        row = request("createPrivateChat", "chat", token, "user_id" => id, "force" => false)
        unless positive_id?(row["id"]) && row.dig("type", "@type") == "chatTypePrivate" &&
            row.dig("type", "user_id") == id && row["has_protected_content"] == false && row["message_auto_delete_time"] == 0
          raise Failure.new(:unavailable)
        end
        peer = verify_contact(recipient, id, token)
        current_account
        raise Failure.new(:unavailable) unless title_for(row, peer) == recipient.title
        raise Failure.new(:readonly) if readonly?(row, peer)
        [row, peer]
      end
    end

    def verify_contact(recipient, id, token)
      user = request("getUser", "user", token, "user_id" => id)
      raise Failure.new(:unavailable) unless contact_recipient(user, id) == recipient
      user
    end

    def contact_recipient(user, id)
      return unless user && positive_id?(id) && user["id"] == id && id.to_s != @account.id
      return unless user["is_contact"] == true && user["have_access"] == true && user.dig("type", "@type") == "userTypeRegular"
      return if user["restriction_info"] || user["paid_message_star_count"] != 0
      title = username(user)
      return if title.empty?
      nick = label(user.dig("usernames", "active_usernames")&.first)
      detail = nick.empty? || title == "@#{nick}" ? "" : "@#{nick}"
      Recipient.new("telegram".freeze, id.to_s.freeze, title.freeze, detail.freeze)
    end
  end
end
