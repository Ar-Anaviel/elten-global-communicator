class InboxToolsTest
  def test_favourites_do_not_pin_or_override_search
    chat = @all.last
    menu = TestMenu.new
    screen = InboxView.new(@view, @host)
    screen.context_menu(menu, chat.key) { |choice| @view.dispatch(choice) }
    menu.choose(/^Dodaj do ulubionych/)
    assert_equal @all, @inbox.visible
    assert_includes screen.entries[chat.key], "Ulubiona"
    refute @inbox.pinned?(chat.key)
    @inbox.filter = :favourites
    assert_equal [chat], @inbox.visible
    @inbox.search = "No match"
    assert_empty @inbox.visible
    @inbox.search = ""
    @hub.refresh
    assert_equal [chat], @inbox.visible
    second = TestMenu.new
    screen.context_menu(second, chat.key) { |choice| @view.dispatch(choice) }
    second.choose(/^Usuń z ulubionych/)
    assert_empty @inbox.visible
    @inbox.filter = nil
    assert_equal @all, @inbox.visible
  end

  def test_named_list_for_many_networks_and_remove_last
    @view.define_singleton_method(:input_text) { |*, **| "  Wakacje " }
    Form.steps = [
      proc do |form|
        form.fields.first.selected[0] = form.fields.first.selected[1] = true
        form.fields.find { |field| field.header == "Moje listy rozmów na czas sesji" }.press
      end,
      proc do |form|
        list = form.fields.first
        list.index = list.options.index("Utwórz listę i dodaj rozmowy")
        list.trigger(:select)
      end,
      proc do |form|
        list = form.fields.first
        list.index = list.options.index("Moja lista. Wakacje")
        list.trigger(:select)
      end
    ]
    @view.dispatch(:organise)
    @view.dispatch(:filter)
    assert_empty Form.steps
    list = @inbox.filter
    assert_equal "Wakacje", list.name
    assert_equal list, @inbox.lists.resolve("WAKACJE")
    assert_equal @all.first(2), @inbox.visible
    @view.chat_details(@all.first)
    assert_includes MenuSimulation.pages.last.last, "Moja lista. Wakacje"
    @all.first(2).each do |chat|
      Form.steps << proc do |form|
        choices = form.fields.first
        choices.index = choices.options.index("Usuń z listy „Wakacje”")
        choices.trigger(:select)
      end
      @view.chat_action(ChatCommand.new(:lists, chat, @hub.generation))
    end
    assert_empty @inbox.lists.named
    assert_nil @inbox.filter
    assert_equal @all, @inbox.visible
    refute_includes @host.state.inspect, "Wakacje"
  end

  def test_removed_account_and_forgotten_chat_drop_only_affected_memberships
    first, second = @all
    list = @inbox.lists.resolve("Sprawy")
    @inbox.change_list(list, [first.key, second.key], true)
    @inbox.filter = list
    @inbox.forget_networks([first.account.network])
    assert_equal [second], @inbox.visible
    @inbox.forget_chats { |key| key == second.key }
    assert_empty @inbox.lists.named
    assert_nil @inbox.filter
  end

  def test_no_change_when_selection_cancelled_or_session_changes
    start = @all.first
    Form.steps << proc { |form| form.cancel_button.press }
    @view.chat_action(ChatCommand.new(:lists, start, @hub.generation))
    assert_empty @inbox.lists.named
    assert_nil @inbox.lists.resolve("  \n")
    @view.define_singleton_method(:input_text) { |*, **| @hub.disconnect; "Prywatna" }
    Form.steps << proc do |form|
      list = form.fields.first
      list.index = list.options.size - 1
      list.trigger(:select)
    end
    @view.dispatch(ChatCommand.new(:lists, start, @hub.generation))
    assert_empty @inbox.lists.named
    refute_includes @host.state.inspect, "Prywatna"
  end
end

class WhatsAppTest
end
