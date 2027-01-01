module Communicator
  module WhatsAppGroups
    GROUP_ADDRESS = /\A[0-9]+(?:-[0-9]+)?@g\.us\z/
    HANDLE = /\A[0-9a-f]{32}\z/

    Member = Data.define(:id, :name, :role, :mine) do
      def inspect = "#<WhatsAppGroups::Member>"
    end

    Group = Data.define(:chat, :ticket, :members, :admin, :add, :rename, :mention) do
      def inspect = "#<WhatsAppGroups::Group>"

      def actions(member)
        return [] if member.mine || member.name.empty? || !members.any? { |row| row.equal?(member) }
        options = mention ? [:mention] : []
        if admin && member.role != "owner"
          options << (member.role == "admin" ? :demote : :promote)
          options << :remove
        end
        options
      end
    end

    def self.valid_name?(name)
      name.is_a?(String) && name.size.between?(1, 25) && name == Communicator.label(name) &&
        !name.match?(/[@\u061c\u200e\u200f]/) && !name.match?(/\A[0-9+ ().\/-]+\z/)
    end

    def group_management?(chat = nil)
      @group_management && @account && (!chat || (chat.group && chat.account == @account &&
        GROUP_ADDRESS.match?(chat.id) && !chat.title.empty?))
    end

    def group_members(chat, token)
      raise Failure.new(:unavailable) unless group_management?(chat)
      result = @pipe.call({ "op" => "group_members", "account" => @account.id, "chat" => chat.id }, token, timeout: 17)
      rows = result["members"]
      unless result["ok"] == true && result["account"] == @account.id && result["chat"] == chat.id &&
          contact(result["name"]) == chat.title && result["ticket"].is_a?(String) && HANDLE.match?(result["ticket"]) &&
          rows.is_a?(Array) && rows.size.between?(1, 4096) &&
          %w[admin can_add can_rename can_mention].all? { |key| [true, false].include?(result[key]) }
        raise Failure.new(:unavailable)
      end
      members = rows.map do |row|
        unless row.is_a?(Hash) && row["id"].is_a?(String) && HANDLE.match?(row["id"]) &&
            row["name"].is_a?(String) && %w[member admin owner].include?(row["role"]) && [true, false].include?(row["self"])
          raise Failure.new(:unavailable)
        end
        name = Communicator.label(row["name"], 350)
        raise Failure.new(:unavailable) if name != row["name"] || name.include?("@")
        Member.new(row["id"].freeze, name.freeze, row["role"].freeze, row["self"])
      end
      unless members.uniq(&:id).size == members.size && members.one?(&:mine) &&
          (!result["admin"] || members.find(&:mine).role != "member")
        raise Failure.new(:unavailable)
      end
      Group.new(chat, result["ticket"].freeze, members.freeze, result["admin"], result["can_add"],
        result["can_rename"], result["can_mention"] && chat.writable?)
    end

    def change_group(action, token, group: nil, member: nil, recipient: nil, text: nil)
      raise Failure.new(:unavailable) unless group_management?(group&.chat)
      fields = { "op" => "group_change", "account" => @account.id, "action" => action.to_s }
      if group
        allowed = case action
        when :rename then group.rename && text != group.chat.title
        when :add then group.add
        when :leave then true
        else member && group.actions(member).include?(action)
        end
        raise Failure.new(:denied) unless allowed
        fields.merge!("chat" => group.chat.id, "ticket" => group.ticket)
      elsif action != :create
        raise Failure.new(:unavailable)
      end
      if [:create, :rename].include?(action)
        raise Failure.new(:format) unless WhatsAppGroups.valid_name?(text)
      elsif action == :mention
        MessageLimits.validate!("whatsapp", text)
      end
      fields["text"] = text if text
      fields["recipient"] = recipient.id if recipient
      fields["id"] = member.id if member
      result = @pipe.call(fields, token, timeout: 18)
      unless result["ok"] == true && result["account"] == @account.id && result["action"] == action.to_s &&
          (group ? result["chat"] == group.chat.id && result["ticket"] == group.ticket :
            result["chat"].is_a?(String) && GROUP_ADDRESS.match?(result["chat"]) && [true, false].include?(result["added"]))
        raise Failure.new(:uncertain)
      end
      identifier(result["id"], :uncertain) if action == :mention
      result
    end
  end

  module GroupManagement
    def whatsapp_groups?(chat = nil)
      client = @source&.direct_client("whatsapp")
      client.is_a?(WhatsApp) && client.group_management?(chat) && (!chat || !@inbox.hidden?(chat.key))
    end

    def whatsapp_group(chat)
      raise Failure.new(:unavailable) unless whatsapp_groups?(chat)
      with_chat(chat, Language.text("Retrieving group members")) { |client, token| client.group_members(chat, token) }
    end

    def change_whatsapp_group(action, group: nil, member: nil, recipient: nil, text: nil)
      check_session
      chat = group&.chat
      raise Failure.new(:unavailable) unless whatsapp_groups?(chat)
      client = @source.whatsapp
      if [:create, :add].include?(action)
        raise Failure.new(:unavailable) unless recipient && recipient_client(recipient).equal?(client)
        raise Failure.new(:hidden_chat) if recipient.chat_id && @inbox.hidden?(["whatsapp", client.account.id, recipient.chat_id])
        clear_recipients
      end
      title = Language.text("Updating the WhatsApp group")
      result = if action == :create
        perform(title, true, timeout: 25) { |token| client.change_group(action, token, recipient: recipient, text: text) }
      else
        raise Failure.new(:unavailable) unless chat
        with_chat(chat, title, true, timeout: 25, writing: action == :mention) do |source, token|
          raise Failure.new(:unavailable) unless client.equal?(source)
          source.change_group(action, token, group: group, member: member, recipient: recipient, text: text)
        end
      end
      action == :mention ? after_send(chat) : after_change
      result
    end
  end
end
