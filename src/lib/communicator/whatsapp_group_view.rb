module Communicator
  class WhatsAppGroupView
    include FormChoices

    def initialize(hub, view)
      @hub, @view = hub, view
      @generation = hub.check_session
    end

    def create
      name = group_name
      return false unless name && current?
      person = participant
      return false unless person && current?
      return false unless confirm(Language.text("Create the WhatsApp group “%{group}” with %{name}?") %
        { group: name, name: label(person) }) && current?
      result = @hub.change_whatsapp_group(:create, recipient: person, text: name)
      alert(result["added"] ? Language.text("Group created.") :
        Language.text("Group created. WhatsApp did not confirm adding the participant. Check the member list."))
      refresh(result["chat"])
      true
    rescue Failure => e
      report(e)
      true
    ensure
      @hub.clear_recipients
    end

    def manage(chat)
      @chat = chat
      @group = @hub.whatsapp_group(chat)
      options = { members: Language.text("Group members. %{count}") % { count: @group.members.size } }
      options[:add] = Language.text("Add a participant") if @group.add
      options[:rename] = Language.text("Rename group") if @group.rename
      options[:leave] = Language.text("Leave group")
      while current?
        index = choose_index(options.values, header: chat.title)
        return if index < 0 || !current?
        result = case options.keys.fetch(index)
        when :members then members
        when :add then add
        when :rename then rename
        when :leave then change(:leave, Language.text("Leave the WhatsApp group “%{group}”?") % { group: chat.title })
        end
        return result if result
      end
    rescue Failure => e
      report(e)
    ensure
      @hub.clear_recipients
    end

    private

    def current?
      @generation == @hub.check_session && @hub.whatsapp_groups?(@chat)
    end

    def label(person)
      [person.title, person.detail].reject { |part| part.to_s.empty? }.join(", ")
    end

    def group_name
      name = @chat&.title.to_s
      while current?
        name = input_text(Language.text("Group name. Up to 25 characters"), text: name, escapable: true,
          max_length: 25, select_all: true, character_counter: true)&.strip
        return unless name
        return name if WhatsAppGroups.valid_name?(name)
        alert(Language.text("Choose a name without @ that is not just a number."))
      end
    end

    def participant
      number = input_text(Language.text("Phone number with country code, for example +48 or 0048. Press Enter to check this number on WhatsApp"),
        escapable: true, max_length: 26)
      return unless number && current?
      unless InternationalPhone.valid?(number)
        alert(Language.text("Enter the full phone number including the country code."))
        return
      end
      people = @hub.search_contacts("whatsapp", number)
      raise Failure.new(:unavailable) unless people.one?
      people.first
    rescue Failure => e
      raise unless e.reason == :unavailable
      alert(Language.text("The recipient could not be verified."))
      nil
    end

    def add
      person = participant
      return unless person
      change(:add, Language.text("Add %{name} to the WhatsApp group “%{group}”?") %
        { name: label(person), group: @chat.title }, recipient: person)
    end

    def rename
      name = group_name
      return if !name || name == @chat.title
      change(:rename, Language.text("Rename the WhatsApp group “%{group}” to “%{name}”?") %
        { group: @chat.title, name: name }, text: name)
    end

    def members
      names = @group.members.map(&:name)
      rows = @group.members.map do |member|
        name = member.mine ? Language.text("You") : member.name
        name = Language.text("Unknown participant") if name.empty?
        role = case member.role
        when "owner" then Language.text("Group creator")
        when "admin" then Language.text("Group administrator")
        end
        [name, role].compact.join(", ")
      end
      index = 0
      while current?
        index = choose_index(rows, header: @chat.title, start_index: index)
        return if index < 0 || !current?
        member = @group.members.fetch(index)
        actions = @group.actions(member)
        if actions.empty?
          alert(Language.text("No actions available for this participant."))
          next
        end
        if ambiguous_choice?(names, index)
          alert(Language.text("Several people have the same name. Select a recipient you can identify unambiguously."))
          next
        end
        labels = { mention: Language.text("Send a message mentioning this participant"),
          promote: Language.text("Make group administrator"), demote: Language.text("Dismiss as group administrator"),
          remove: Language.text("Remove from group") }
        selected = choose_index(actions.map { |key| labels.fetch(key) }, header: rows[index])
        next if selected < 0 || !current?
        result = member_action(actions.fetch(selected), member)
        return result if result
      end
    end

    def member_action(action, member)
      fields = { name: member.name, group: @chat.title }
      case action
      when :promote then prompt = Language.text("Make %{name} an administrator of “%{group}”?")
      when :demote then prompt = Language.text("Dismiss %{name} as an administrator of “%{group}”?")
      when :remove then prompt = Language.text("Remove %{name} from the WhatsApp group “%{group}”?")
      when :mention
        text = input_text(Language.text("Message to “%{group}” mentioning %{name}") % fields,
          flags: EditBox::Flags::MultiLine, escapable: true)
        return unless text
        if text.strip.empty?
          alert(Language.text("Enter a message."))
          return
        end
        prompt = Language.text("Send this message to “%{group}” and mention %{name}?")
      end
      change(action, prompt % fields, member: member, text: text)
    rescue Failure => e
      raise unless text && current?
      report(e)
      display_text(text, header: Language.text("Message"))
      :failed
    end

    def change(action, question, **fields)
      return unless current? && confirm(question) && current?
      @hub.change_whatsapp_group(action, group: @group, **fields)
      alert(case action
      when :mention then Language.text("Sent.")
      when :leave then Language.text("You left the group.")
      else Language.text("Group updated.")
      end)
      refresh
      action
    end

    def refresh(created = nil)
      return unless current?
      @hub.refresh(quiet: true)
      if created && current?
        chat = @hub.inbox.chats.values.find { |row| row.id == created && @hub.whatsapp_groups?(row) }
        @hub.inbox.selection = chat.key if chat
      end
    rescue Failure
      alert(Language.text("Could not refresh the conversation list."))
    end

    def report(error)
      return if error.reason == :interrupted || !current?
      message = case error.reason
      when :unavailable then Language.text("Could not verify the group or participant. Check the member list again.")
      when :denied then Language.text("Could not make this change. Check group permissions and the participant’s privacy settings.")
      when :uncertain then Language.text("WhatsApp did not confirm the action. Check the group before trying again.")
      when :message_too_long then error.hint
      else @view.error_text(error.reason)
      end
      alert(message)
      nil
    end
  end
end
