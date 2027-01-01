module Communicator
  module ThreadForwarding
    private

    def forward_selection(items)
      raise Failure.new(:unavailable) unless valid?
      targets = @hub.forward_destinations(@chat)
      if targets.empty?
        alert(@view.messenger?(@chat) ? Language.text("No other conversations use the same encryption.") :
          Language.text("No other conversations are available for forwarding."))
        return false
      end
      names = targets.map do |target|
        name = @view.chat_name(target)
        target.group ? Language.text("Group. %{name}") % { name: name } : name
      end
      index = choose_index(names, header: Language.text("Forward to"))
      return false if index.negative?
      name = names.fetch(index)
      if ambiguous_choice?(names, index)
        alert(Language.text("Several conversations have the same name. The recipient cannot be identified unambiguously."))
        return false
      end
      prompt = items.one? ? Language.text("Forward this message to %{name}?") : Language.text("Forward the selected messages to %{name}? Number of messages. %{count}")
      return false unless confirm(prompt % { name: name, count: items.size })
      unless valid? && items.all? { |item| Forwarding.unchanged?(item, @by_id[item.id]) }
        raise Failure.new(:unavailable)
      end
      result = @hub.forward_messages(@chat, items, targets.fetch(index))
      if result.reason
        alert(Language.text("Accepted %{sent} of %{total}. Check the conversation before trying again.") %
          { sent: result.accepted.size, total: items.size })
      else
        alert(Language.text("Forwarded."))
      end
      true
    rescue MessageLimits::TooLong => e
      alert(e.hint)
      false
    rescue Failure => e
      case e.reason
      when :unavailable then alert(Language.text("The message or conversation has changed. Refresh the list."))
      when :denied, :rejected, :unsupported then alert(Language.text("The selected messages could not be forwarded."))
      else alert(@view.error_text(e.reason))
      end
      true
    end
  end
end
