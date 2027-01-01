module Communicator
  ChatList = Data.define(:name)

  class ChatLists
    def initialize
      @members = {}
    end

    def include?(list, key)
      !!@members[list]&.key?(key)
    end

    def named
      @members.keys.grep(ChatList).sort_by { |list| list.name.downcase }
    end

    def resolve(name)
      label = Communicator.label(name, 60)
      return if label.empty?
      return :favourites if label.casecmp?(Language.text("Favourites"))
      named.find { |list| list.name.casecmp?(label) } || ChatList.new(label.freeze)
    end

    def change(list, keys, add)
      if add
        members = (@members[list] ||= {})
        keys.each { |key| members[key] = true }
      else
        return unless @members.key?(list)
        keys.each { |key| @members[list].delete(key) }
        @members.delete(list) if @members[list].empty?
      end
    end

    def forget(&block)
      @members.delete_if do |_, members|
        members.delete_if { |key, _| block.call(key) }
        members.empty?
      end
    end
  end

  module ListManagement
    private

    def choose_chat_list(chats, generation)
      lists = @inbox.lists
      targets = chats.map(&:key)
      choices = [:favourites] + lists.named
      labels = choices.map do |list|
        title = list.is_a?(ChatList) ? list.name : filter_name(list)
        if targets.all? { |key| lists.include?(list, key) }
          Language.text("Remove from the list “%{title}”") % { title: title }
        else
          Language.text("Add to the list “%{title}”") % { title: title }
        end
      end
      labels << Language.text("Create a list and add conversations")
      index = choose_index(labels, header: Language.text("My lists for this session. Conversations selected. %{count}") %
        { count: targets.size })
      return if index < 0
      list = choices[index]
      if list
        add = !targets.all? { |key| lists.include?(list, key) }
      else
        name = input_text(Language.text("Name of the new conversation list"), text: "", escapable: true, max_length: 60)
        return unless name
        list = lists.resolve(name)
        return alert(Language.text("Enter a list name.")) unless list
        add = true
      end
      unless generation == @hub.check_session && lists.equal?(@inbox.lists) && chats.all? { |chat|
          current = @inbox.chats[chat.key]
          current && current.account == chat.account && current.title == chat.title
        }
        raise Failure.new(:unavailable)
      end
      @inbox.change_list(list, targets, add)
      notice = add ? Language.text("Added to the list “%{title}”.") : Language.text("Removed from the list “%{title}”.")
      alert(notice % { title: list.is_a?(ChatList) ? list.name : filter_name(list) })
    end
  end
end
