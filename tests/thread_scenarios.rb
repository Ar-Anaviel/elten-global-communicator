class ThreadScenarioTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sample"
    host = Host.new(newest_first: false)
    @hub = host.hub = Hub.new(host)
    Communicator::FixtureClient.connect(@hub)
    @chat = @hub.inbox.visible.find { |chat| chat.account.network == "whatsapp" }
    @view = View.new(host)
    MenuSimulation.pages = []
  end

  def with_thread
    @screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    Form.steps = [proc do |form|
      yield form, *form.fields.first(2)
      form.cancel_button.press
    end]
    @screen.run
  end

  def show_page(form, items)
    @hub.instance_variable_set(:@live_page, Page.new(items, nil))
    form.timer.call
  end

  def test_manual_refresh_preserves_reading_position_quote_and_draft
    with_thread do |form, list, editor|
      editor.set_text("Szkic")
      list.options_menu.choose(/^Odpowiedz$/)
      form.index = list
      list.index = 0
      list.options_menu.shortcuts.fetch("r").call
      assert_equal "1", list.keys[list.index]
      assert_match(/Odpowiadasz/, list.options.last)
      assert_equal "Szkic", editor.text
    end
    with_thread do |_, list, editor|
      assert_equal "Szkic", editor.text
      refute_match(/Odpowiadasz/, list.options.join)
    end
  end

  def test_obsolete_menu_cannot_replace_the_current_quote
    with_thread do |form, list, editor|
      editor.set_text("Mój tekst")
      list.index = 0
      list.options_menu.choose(/^Odpowiedz$/)
      list.index = 1
      stale = list.options_menu
      show_page(form, @hub.history(@chat).items.first(1))
      stale.choose(/^Odpowiedz$/)
      assert_match(/Odpowiadasz/, list.options.first)
      assert_equal "Mój tekst", editor.text
    end
  end

  def test_refresh_keeps_the_open_text_and_never_switches_a_draft_to_a_new_control
    with_thread do |form, list, editor|
      list.trigger(:select)
      detail = form.fields.first
      2.times { form.timer.call }
      form.index = editor
      editor.set_text("Szkic")
      items = @hub.history(@chat).items
      fresh = items.last.with(id: "fresh", time: Time.now, text: "Nowy tekst", unread: false)
      show_page(form, items + [fresh])
      assert_same detail, form.fields.first
      assert_same editor, form.fields.fetch(form.index)
      EltenWindow.active = false
      show_page(form, [fresh])
      assert_same detail, form.fields.first
      EltenWindow.active = true
      form.timer.call
      assert_same list, form.fields.first
      assert_same editor, form.fields.fetch(form.index)
      assert_equal "Szkic", editor.text
    end
  ensure
    EltenWindow.active = true
  end

  def test_reaction_after_read_receipt_uses_current_item
    with_thread do |form, list, _|
      menu = list.options_menu
      list.trigger(:select)
      form.timer.call
      form.cancel_button.press
      @screen.choice = 0
      menu.choose(/^Dodaj reakcję/)
      current = @hub.history(@chat).items.last
      refute current.unread
      assert_equal "👍", current.actions.reaction
    end
  end

  def test_editing_an_older_message_does_not_replace_a_newer_edit_or_draft
    @hub.send_text(@chat, "Pierwsza wersja")
    with_thread do |form, list, editor|
      editor.set_text("Szkic")
      items = @hub.history(@chat).items
      Form.steps << proc do |modal|
        items[-1] = items.last.with(text: "Zmieniono na drugim urządzeniu")
        @hub.instance_variable_set(:@live_page, Communicator::Page.new(items, nil))
        form.timer.call
        modal.fields.first.set_text("Druga wersja")
        modal.fields[1].press
      end
      list.options_menu.choose(/^Edytuj wiadomość$/)
      assert_match(/Zmieniono na drugim urządzeniu/, list.options.last)
      assert_equal "Pierwsza wersja", @hub.history(@chat).items.last.text
      assert_equal "Szkic", editor.text
    end
  end

  def test_edit_shortcut_saves_multiline_text_and_keeps_original_draft
    @hub.send_text(@chat, "Wersja robocza")
    with_thread do |_, list, editor|
      editor.set_text("Inny szkic")
      menu = list.options_menu
      assert_same menu.options.fetch("Edytuj wiadomość"), menu.shortcuts.fetch("e")
      assert_same menu.options.fetch("Dodaj reakcję"), menu.shortcuts.fetch("k")
      assert_same menu.options.fetch("Kto zareagował"), menu.shortcuts.fetch("K")
      Form.steps << proc do |modal|
        field, save, cancel = modal.fields
        assert_same cancel, modal.cancel_button
        assert_equal "Zapisz", save.header
        field.set_text("  ")
        field.enter(0x11)
        assert_equal "Wiadomość nie może być pusta.", @screen.notice
        field.set_text("Nowy tekst")
        field.index = field.check = field.text_len
        field.enter(0x10)
        assert_equal "Nowy tekst\n", field.text
        field.einsert("Drugi wiersz")
        field.enter
        assert_equal "Nowy tekst\nDrugi wiersz\n", field.text
        assert_equal "Wersja robocza", @hub.history(@chat).items.last.text
        field.einsert("Trzeci wiersz")
        save.press
      end
      menu.shortcuts.fetch("e").call
      assert_equal "Nowy tekst\nDrugi wiersz\nTrzeci wiersz", @hub.history(@chat).items.last.text
      assert_equal "Inny szkic", editor.text
      assert_equal "Zapisano.", @screen.notice
      assert_equal 2, list.index
    end
  end

  def test_only_view_reactions_on_a_message_that_cannot_be_changed
    with_thread do |form, list, _|
      item = @hub.history(@chat).items.first
      show_page(form, [item.with(actions: item.actions.with(reactable: false))])
      menu = list.options_menu
      refute menu.shortcuts.key?("e")
      refute menu.shortcuts.key?("k")
      assert menu.shortcuts.key?("K")
      refute menu.shortcuts.key?("l")
    end
  end
end
