class ConversationCommandsTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    Communicator::FixtureClient.connect(@hub)
    @box = @hub.inbox
    @chat = @box.visible[1]
    @screen = InboxView.new(@view, @host)
  end

  def test_search_filter_and_pin_survive_reordering_without_contaminating_next_session
    @view.chat_action(ChatCommand.new(:pin, @chat, @hub.generation))
    assert_equal @chat.key, @box.visible.first.key
    assert_includes @screen.entries.fetch(@chat.key), "Przypięta"
    @box.filter = :private
    refute_includes @box.visible, @chat
    @box.filter = :groups
    assert_equal [@chat], @box.visible
    @box.filter = :pinned
    @hub.refresh
    assert_equal [@chat], @box.visible
    @box.filter = :muted
    assert_empty @box.visible
    assert_includes @view.mute_options(@chat), :remote_mute
    @box.set_muted(@chat.key, true)
    assert_equal [@chat.with(muted: true)], @box.visible
    @box.set_muted(@chat.key, false)
    assert_empty @box.visible
    @box.filter = nil
    queries = ["   JAN whatsapp  ", nil, "nieistniejące"]
    @view.define_singleton_method(:input_text) { |*, **| queries.shift }
    @view.dispatch(:search)
    assert_equal [@chat], @box.visible
    @view.dispatch(:search)
    assert_equal [@chat], @box.visible
    @view.dispatch(:search)
    assert_equal [:search], @screen.entries.keys
    @view.dispatch(:clear_search)
    assert_equal 4, @box.visible.size
    @box.search = "Jan"
    Session.token = "next"
    @hub.check_session
    assert_empty @box.search
    refute @box.pinned?(@chat.key)
    assert_empty @host.state
  end

  def test_pins_are_per_account_and_never_resurrect_hidden_rows
    other = @chat.with(account: @chat.account.with(id: "second"))
    @box.replace(Snapshot.new([@chat, other], [], false))
    @box.pin(other.key, true)
    @box.filter = :pinned
    assert_equal [other], @box.visible
    @box.hide(other.key, true)
    assert_empty @box.visible
    @box.pin(other.key, false)
    @box.hide(other.key, false)
    assert_empty @box.visible
  end

  def test_edit_or_react_without_losing_a_separate_draft_or_reply
    @hub.send_text(@chat, "Moja wiadomość")
    screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    Form.steps = [proc do |form|
      list, editor = form.fields
      assert list.options_menu.shortcuts.key?("f")
      list.index = 2
      refute_includes list.options_menu.options.keys, "Edytuj wiadomość"
      refute list.options_menu.shortcuts.key?("e")
      list.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("Niewysłana")
      list.index = 0
      Form.steps << proc do |modal|
        field = modal.fields.first
        assert_equal "Moja wiadomość", field.text
        assert_equal field.text_len, field.index
        field.set_text("Anulowana")
        field.index = field.check = field.text_len
        field.enter
        assert_equal "Anulowana\n", field.text
        modal.cancel_button.press
      end
      list.options_menu.shortcuts.fetch("e").call
      assert_match(/Moja wiadomość/, list.options.first)
      assert_equal "Moja wiadomość", @hub.history(@chat).items.last.text
      Form.steps << proc do |modal|
        field = modal.fields.first
        field.set_text("Wstęp")
        field.index = field.check = field.text_len
        field.enter
        field.einsert("Po poprawce")
        field.enter(0x11)
      end
      list.options_menu.choose(/^Edytuj/)
      assert_match(/Po poprawce\r\n\r\nEdytowano.*\d\d:\d\d\z/, list.options.first)
      screen.choice = 0
      list.options_menu.choose(/^Dodaj reakcję/)
      assert_includes list.options.first, "Kciuk w górę"
      screen.choice = 1
      list.options_menu.choose(/^Zmień reakcję/)
      assert_includes list.options.first, "Serce"
      list.options_menu.choose(/^Usuń moją reakcję/)
      refute_includes list.options.first, "Twoja reakcja"
      assert_includes list.options.last, "Odpowiadasz"
      assert_equal "Niewysłana", editor.text
      assert_equal 0, list.index
      form.cancel_button.press
    end]
    screen.run
    assert_equal "Niewysłana", @hub.drafts[@chat.key]
    assert_equal "Wstęp\nPo poprawce", @hub.history(@chat).items.last.text
  end

  def test_chat_details_use_readable_metadata_without_text_or_account_identifiers
    MenuSimulation.pages = []
    @hub.save_draft(@chat.key, "not part of details")
    @box.pin(@chat.key, true)
    @view.chat_action(ChatCommand.new(:chat_details, @chat, @hub.generation))
    title, summary = MenuSimulation.pages.last
    assert_equal "Informacje o rozmowie", title
    assert_match(/Grupa.*Nieprzeczytane wiadomości. 2.*Przypięta.*szkic.*Jan.*\d\d:\d\d\z/m, summary)
    refute_match(/fixture-whatsapp|not part of details/, summary)
  end

  def test_invalid_actions_do_not_change_state
    incoming = @hub.history(@chat).items.first
    assert_raises(Failure) { @hub.edit_message(@chat, incoming, "X") }
    assert_raises(Failure) { @hub.react(@chat, incoming, "unknown") }
    assert_raises(Failure) { @hub.react(@chat, incoming, "") }
    assert_equal incoming, @hub.history(@chat).items.first
    @hub.send_text(@chat, "before")
    old = @hub.history(@chat).items.last
    @hub.edit_message(@chat, old, "after")
    assert_raises(Failure) { @hub.edit_message(@chat, old, "Outdated") }
    assert_equal "after", @hub.history(@chat).items.last.text
  end
end
