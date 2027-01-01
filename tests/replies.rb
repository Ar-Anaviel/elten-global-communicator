class RepliesTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sample"
    @host = Host.new(newest_first: false)
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    MenuSimulation.pages = []
    Communicator::FixtureClient.connect(@hub)
    @chat = @hub.inbox.visible.find { |c| c.account.network == "whatsapp" }
  end

  def thread(&block)
    Form.steps = [block]
    notices = @notices = []
    view = ThreadView.new(@hub, @view, @chat)
    view.define_singleton_method(:alert) { |text| notices << text }
    view.run
    assert_empty Form.steps
  end

  def test_composer_traces_draft_transitions_and_send_without_logging_content
    @hub.save_draft(@chat.key, "unique-draft")
    thread do |form|
      editor = form.fields.fetch(1)
      form.index = editor
      editor.trigger(:focus)
      45.times { |index| editor.set_text("unique-private-#{index}") }
      editor.set_text("")
      editor.enter(0x11)
      editor.set_text("unique-final-body")
      editor.enter(0x11)
      form.cancel_button.press
    end
    log = @hub.diagnostics
    report = log.report
    assert_equal 3, report.lines.grep(/result=changed point=draft_state/).size
    assert_match(/point=draft_state .*restored=true/, report)
    assert_match(/result=skipped action=message_send .*trigger=shortcut/, report)
    refute_match(/unique-|#{Regexp.escape(@chat.title)}/, report)
    row = report.lines.find { |line| line.include?("result=confirmed point=send_result") }
    trace = log.operation(row[/ op=(\S+)/, 1]).join("\n")
    %w[draft_state composer_focus message_submit send_check send_result send_display].each do |point|
      assert_includes trace, "point=#{point}"
    end
    assert_includes trace, "reason=sent"
  end

  def test_day_change_refreshes_labels_without_changing_focus_or_draft
    view = ThreadView.new(@hub, @view, @chat)
    Form.steps = [proc do |form|
      list, editor = form.fields
      list.index = 0
      list.trigger(:move)
      selected = list.keys.fetch(0)
      editor.set_text("Szkic")
      expected = list.options.dup
      view.instance_variable_set(:@labels_day, Date.today.prev_day)
      list.update_options(["old"] * list.keys.size, keys: list.keys)
      form.timer.call
      assert_equal expected, list.options
      assert_equal selected, list.keys.fetch(list.index)
      assert_equal "Szkic", editor.text
      list.trigger(:select)
      assert_match(/\d\d:\d\d\z/, form.fields.first.text)
      form.cancel_button.press
      assert_equal selected, list.keys.fetch(list.index)
      form.cancel_button.press
    end]
    view.run
    assert_empty Form.steps
  end

  def connect
    @hub.disconnect
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "beeper" })
    @api = FixtureAPI.new
    @hub.connect(Beeper.new(@api))
    @chat = @hub.inbox.visible.first
    @path = "chats/%21r%2F1%3Ahost"
    @api.data[@path + "/messages/m1"] = @api.message
  end

  def test_enter_and_ctrl_enter_with_single_editor
    @hub.save_draft(@chat.key, "Poprzedni tekst")
    thread do |form|
      list, editor = form.fields
      assert_equal "Poprzedni tekst", editor.text
      assert_equal EditBox::Flags::MultiLine, editor.type
      list.index = 0
      list.trigger(:select)
      assert_equal "Marta", form.fields.first.header
      assert_match(/dworcu.*\d\d:\d\d\z/m, form.fields.first.text)
      form.cancel_button.press
      assert_same list, form.fields.first
      list.options_menu.choose(/^Odpowiedz$/)
      assert_equal 1, form.index
      refute_match(/Marta|dworcu/, editor.header)
      assert_same editor, form.fields[1]
      assert_equal "Poprzedni tekst", editor.text
      assert_equal ["Wiadomość głosowa", "Wyślij", "Załącz", "Usuń cytowaną wypowiedź", "Wróć do rozmów"],
        form.fields[2..].map(&:header)
      assert_match(/Marta.*Odpowiadasz na tę wiadomość/, list.options.first)
      editor.set_text("Pierwszy")
      editor.enter(0x10)
      editor.enter(0x12)
      editor.enter(first: false)
      assert_equal "Pierwszy\n", editor.text
      assert_equal 2, list.options.size
      editor.set_text(editor.text + "Drugi")
      assert_equal "Pierwszy\nDrugi", editor.text
      editor.enter(0x11)
      editor.enter(0x11, first: false)
      editor.enter(0x11)
      assert_empty editor.text
      refute_match(/Marta/, editor.header)
      assert_equal 3, list.options.size
      refute_includes form.fields.map(&:header), "Usuń cytowaną wypowiedź"
      assert_match(/\ATy .*Marta.*Pierwszy Drugi\r\n\r\n\d\d:\d\d\z/, list.options.last)
      list.options_menu.choose(/^Pokaż wiadomość źródłową/)
      assert_equal "Marta", MenuSimulation.pages.last.first
      list.options_menu.shortcuts.fetch("i").call
      assert_includes MenuSimulation.pages.last.last, "Nadawca wiadomości to Ja."
      assert_includes MenuSimulation.pages.last.last, "W odpowiedzi na wiadomość. Marta"
      list.trigger(:select)
      assert_includes form.fields.first.text.delete("\r"), "Pierwszy\nDrugi"
      form.cancel_button.press
      form.cancel_button.press
    end
    assert_empty @hub.drafts
    assert_equal "1", @hub.history(@chat).items.last.reply_to
  end

  def test_enter_uses_the_configured_main_modifier_and_ignores_other_chords
    thread do |form|
      list, editor = form.fields
      count = list.options.size
      editor.set_text("Szkic")
      editor.enter(main_modifier: 0x5b)
      editor.enter(0x5b, main_modifier: 0x5b, first: false)
      editor.enter(0x11, main_modifier: 0x5b)
      editor.enter(0x5b)
      editor.enter(0x11, 0x10)
      editor.enter(0x11, 0x12)
      assert_equal "Szkic\n", editor.text
      assert_equal count, list.options.size
      editor.enter(0x5b, main_modifier: 0x5b)
      assert_equal count + 1, list.options.size
      form.cancel_button.press
    end
  end

  def test_text_details_share_the_composer_on_each_network_and_escape_restores_the_selected_row
    @hub.inbox.visible.uniq { |chat| chat.account.network }.each do |chat|
      @chat = chat
      thread do |form|
        list, editor, voice, attach = form.fields
        list.index = 0
        list.trigger(:move)
        key = list.keys.first
        editor.set_text("Szkic")
        editor.index = editor.check = 2
        submit = form.fields.fetch(3)
        list.trigger(:select)
        detail = form.fields.fetch(form.index)
        assert_equal EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly, detail.type
        assert_equal ["Wiadomość głosowa", "Wyślij", "Załącz"], [voice, submit, attach].map(&:header)
        assert_equal [detail, editor, voice, submit, attach, form.cancel_button], form.fields
        assert_equal "Wróć do listy wiadomości", form.cancel_button.label
        form.index = form.fields.fetch(form.index + 1)
        assert_equal "Wiadomość", editor.header
        assert_equal ["Szkic", 2, 2], [editor.text, editor.index, editor.check]
        form.cancel_button.press
        assert_same list, form.fields.fetch(form.index)
        assert_equal key, list.keys.fetch(list.index)
        assert_equal "Wróć do rozmów", form.cancel_button.label
        form.cancel_button.press
      end
      assert_equal "Szkic", @hub.drafts[chat.key]
    end
    assert_empty MenuSimulation.pages
  end

  def test_sending_from_details_keeps_the_existing_quote_and_restores_history
    thread do |form|
      list, editor = form.fields
      editor.set_text("Pierwszy")
      list.options_menu.choose(/^Odpowiedz$/)
      quote = list.keys.last
      form.index = list
      list.index = 0
      list.trigger(:move)
      list.trigger(:select)
      assert_equal "Odpowiedź", editor.header
      assert_equal "Usuń cytowaną wypowiedź", form.fields[-2].label
      form.index = editor
      editor.enter
      editor.einsert("Drugi")
      editor.enter(0x11)
      sent = @hub.history(@chat).items.last
      assert_equal "Pierwszy\nDrugi", sent.text
      assert_equal quote, sent.reply_to
      assert_same list, form.fields.first
      assert_same editor, form.fields.fetch(form.index)
      assert_empty editor.text
      form.cancel_button.press
    end
  end

  def test_beeper_text_detail_uses_the_same_editor
    connect
    thread do |form|
      list, editor = form.fields
      list.trigger(:select)
      assert_equal EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly, form.fields.first.type
      assert_same editor, form.fields[1]
      form.cancel_button.press
      assert_same list, form.fields.first
      form.cancel_button.press
    end
  end

  def test_readonly_details_do_not_add_a_composer
    @chat = @chat.with(readonly: true)
    @hub.inbox.replace(Snapshot.new([@chat], [], false))
    thread do |form|
      list = form.fields.first
      list.trigger(:select)
      assert_equal [form.fields.first, form.cancel_button], form.fields
      assert_equal EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly, form.fields.first.type
      form.cancel_button.press
      assert_same list, form.fields.first
      form.cancel_button.press
    end
  end

  def test_reopening_keeps_only_text_and_never_reattaches_a_quote
    thread do |form|
      form.fields.first.options_menu.choose(/^Odpowiedz$/)
      assert_empty form.fields[1].text
      form.fields[1].set_text("Moje słowa")
      form.cancel_button.press
    end
    assert_equal "Moje słowa", @hub.drafts[@chat.key]
    thread do |form|
      list, editor = form.fields
      assert_equal "Moje słowa", editor.text
      refute_match(/Odpowiedź|Jan|Marta/, editor.header)
      refute_match(/Odpowiadasz/, list.options.join)
      refute_includes form.fields.map(&:header), "Usuń cytowaną wypowiedź"
      editor.enter(0x11)
      form.cancel_button.press
    end
    assert_nil @hub.history(@chat).items.last.reply_to
    assert_empty @hub.drafts
  end

  def test_cancel_reply_does_not_clear_text_or_keep_link
    thread do |form|
      list, editor = form.fields
      editor.set_text("zwykła")
      list.options_menu.choose(/^Odpowiedz$/)
      list.index = 0
      list.options_menu.choose(/^Odpowiedz$/)
      assert_same editor, form.fields[1]
      assert_equal 1, form.fields.grep(EditBox).size
      assert_equal 1, form.fields.map(&:header).count("Usuń cytowaną wypowiedź")
      assert_match(/Odpowiadasz/, list.options.first)
      refute_match(/Odpowiadasz/, list.options.last)
      form.index = form.fields.find { |field| field.header == "Usuń cytowaną wypowiedź" }
      form.enter
      assert_equal 1, form.index
      refute_match(/Odpowiadasz/, list.options.join)
      refute_includes form.fields.map(&:header), "Usuń cytowaną wypowiedź"
      assert_equal "zwykła", editor.text
      editor.enter(0x11)
      form.cancel_button.press
    end
    assert_nil @hub.history(@chat).items.last.reply_to
  end

  def test_live_reply_checks_target_before_post_and_does_not_retry
    connect
    @api.data[@path + "/messages/m1"]["isDeleted"] = true
    thread do |form|
      list, editor = form.fields
      list.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("Nie wyślij")
      editor.enter(0x11)
      assert_equal "Nie wyślij", editor.text
      assert_equal 1, @notices.length
      assert_match(/cytowaną wiadomość/, @notices.first)
      assert_includes form.fields.map(&:header), "Usuń cytowaną wypowiedź"
      form.cancel_button.press
    end
    assert_empty @api.requests.filter_map(&:last)
    assert_equal "Nie wyślij", @hub.drafts[@chat.key]
    @api.data[@path + "/messages/m1"] = @api.message.merge("chatID" => "elsewhere")
    assert_raises(Failure) { @hub.send_text(@chat, "test", reply_to: "m1") }
    assert_empty @api.requests.filter_map(&:last)
    @api.data[@path + "/messages/m1"] = @api.message
    thread do |form|
      editor = form.fields[1]
      assert_equal "Nie wyślij", editor.text
      refute_match(/Odpowiedź|Józef|Żółć/, editor.header)
      editor.set_text("")
      form.fields.first.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("a\r\nb")
      editor.enter(0x11)
      assert_empty editor.text
      form.cancel_button.press
    end
    assert_equal [{ "text" => "a\nb", "replyToMessageID" => "m1" }], @api.requests.filter_map(&:last)
    assert_empty @hub.drafts
  end

  def test_seen_by_each_reader_is_independent_of_delivery
    connect
    @api.data[@path]["participants"] = { "items" => [
      { "id" => "p1", "fullName" => "Anna" }, { "id" => "p2", "username" => "Ewa" },
      { "id" => "me", "isSelf" => true, "fullName" => "Self" }
    ] }
    data = @api.message.merge("isSender" => true, "linkedMessageID" => "outside",
      "sendStatus" => { "status" => "SUCCESS", "deliveredToUsers" => ["p1", "p2"], "internalError" => "SECRET" },
      "seen" => { "p1" => "2026-01-03T19:21:00Z", "p2" => false, "me" => true, "stranger" => true, "bad" => "??" })
    @api.data[@path + "/messages/m1"] = data
    @api.data[@path + "/messages"]["items"] = [data]
    info = @hub.message_info(@chat, "m1")
    assert_equal "outside", @hub.history(@chat).items.first.reply_to
    assert_equal [Receipt.new("Anna", nil), Receipt.new("Ewa", nil)], info.delivered
    assert_equal ["Anna", nil], info.readers.map(&:name)
    assert_equal Time.utc(2026, 1, 3, 19, 21), info.readers.first.time
    thread do |form|
      form.fields.first.options_menu.choose(/^Informacje/)
      text = MenuSimulation.pages.last.last
      assert_match(/doręczenia.*Anna.*Ewa.*odczytu.*Anna/m, text)
      refute_match(/Self|SECRET|stranger|p1|p2/, text)
      form.cancel_button.press
    end
    [nil, false, "garbage", {}].each do |seen|
      data["seen"] = seen
      assert_empty @hub.message_info(@chat, "m1").readers
    end
    data["seen"] = true
    assert_equal [Receipt.new(nil, nil)], @hub.message_info(@chat, "m1").readers
    data["seen"] = "2026-01-03T19:21:00Z"
    assert_equal Time.utc(2026, 1, 3, 19, 21), @hub.message_info(@chat, "m1").readers.first.time
    refute_match(/Anna|Ewa|SECRET|stranger/, @hub.diagnostics.report)
  end

  def test_remote_mute_requires_confirmation_and_explicit_provider_result
    connect
    key = @chat.key
    command = ChatCommand.new(:remote_mute, @chat, @hub.generation)
    @view.confirmation = false
    @view.chat_action(command)
    assert_empty @api.requests.filter_map(&:last)
    @view.confirmation = true
    @api.data["PATCH " + @path] = @api.chat
    assert_raises(Failure) { @view.chat_action(command) }
    refute @hub.inbox.chats[key].muted
    @api.data["PATCH " + @path] = @api.chat.merge("isMuted" => true)
    @view.chat_action(command)
    assert @hub.inbox.chats[key].muted
    refute @hub.inbox.hidden?(key)
    assert_equal({ "isMuted" => true }, @api.requests.last.last)
    assert_raises(Failure) { @view.chat_action(command) }
    @api.data[@path] = @api.chat.merge("isMuted" => true)
    @api.data["PATCH " + @path] = @api.chat.merge("isMuted" => false)
    @view.chat_action(ChatCommand.new(:remote_mute, @hub.inbox.chats[key], @hub.generation))
    refute @hub.inbox.chats[key].muted
    assert_equal({ "isMuted" => false }, @api.requests.last.last)
  end
end
