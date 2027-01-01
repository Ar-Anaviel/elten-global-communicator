class TelegramTest
  def test_pin_affects_main_list_only
    folder = { "list" => { "@type" => "chatListFolder", "chat_folder_id" => 5 }, "is_pinned" => true, "order" => "31" }
    main = { "list" => { "@type" => "chatListMain" }, "is_pinned" => false, "order" => "700000000000000" }
    @private["positions"] = [folder, main]
    original = chat
    assert_equal false, original.network_pin
    assert @client.set_network_pin(original, true, @token).network_pin
    assert chat.network_pin
    assert_equal({ "@type" => "toggleChatIsPinned", "chat_list" => main["list"], "chat_id" => 2,
      "is_pinned" => true }, @api.requests.find { |r| r["@type"] == "toggleChatIsPinned" })
    assert_raises(Failure) { @client.set_network_pin(original, true, @token) }
    assert_equal 1, @api.methods_called.count("toggleChatIsPinned")
    refute @client.set_network_pin(chat, false, @token).network_pin
    assert_equal false, chat.network_pin
    assert folder["is_pinned"]
    refute main["is_pinned"]
  end

  def test_pin_ignores_hidden_sponsored_ambiguous_and_unknown_positions
    main = { "list" => { "@type" => "chatListMain" }, "is_pinned" => false, "order" => "1" }
    [nil, [], [main.merge("order" => 0)], [main, main], [main.merge("source" => {})],
     [main.merge("is_pinned" => "false")], [main.merge("list" => { "@type" => "chatListArchive" })]].each do |positions|
      @private["positions"] = positions
      @api.change(2)
      assert_nil chat.network_pin
      assert_raises(Failure) { @client.set_network_pin(chat, true, @token) }
    end
    refute_includes @api.methods_called, "toggleChatIsPinned"
  end
end

class WhatsAppTest
  def test_remote_pin_requires_confirmation_and_preserves_local_pin
    @pipe.summary = { "pinned" => false }
    chat = connect
    @hub.inbox.pin(chat.key, true)
    view = View.new(@host)
    screen = InboxView.new(view, @host)
    assert_equal false, chat.network_pin
    menu = TestMenu.new
    screen.context_menu(menu, chat.key) { |command| view.dispatch(command) }
    menu.choose(/Przypnij rozmowę w WhatsAppie/)
    refute @pipe.requests.any? { |row| row["op"] == "pin" }
    view.confirmation = true
    menu.choose(/Przypnij rozmowę w WhatsAppie/)
    assert_equal({ "op" => "pin", "chat" => chat.id, "value" => true }, @pipe.requests.last)
    assert_includes screen.entries[chat.key], "Przypięta w WhatsAppie"
    assert_includes screen.entries[chat.key], "Przypięta w Eltenie"
    menu.choose(/Przypnij rozmowę w WhatsAppie/)
    assert_equal 1, @pipe.requests.count { |row| row["op"] == "pin" }
    @hub.refresh
    @hub.inbox.filter = :network_pins
    assert_equal [chat.key], @hub.inbox.visible.map(&:key)
    fresh = TestMenu.new
    screen.context_menu(fresh, chat.key) { |command| view.dispatch(command) }
    fresh.choose(/Odepnij rozmowę w WhatsAppie/)
    assert_empty @hub.inbox.visible
    assert @hub.inbox.pinned?(chat.key)
    refute_match(/trial-account|test-thread/, @hub.diagnostics.report)
  end

  def test_unavailable_or_unknown_pin_is_never_changed
    @pipe.summary = { "pinned" => "false" }
    chat = connect
    assert_nil chat.network_pin
    assert_nil View.new(@host).network_pin_action(chat)
    assert_raises(Failure) { @hub.set_network_pin(chat, true) }
    refute @pipe.requests.any? { |row| row["op"] == "pin" }
  end

  def test_local_pin_before_remote_and_regular
    chat = connect
    remote = chat.with(id: "other", network_pin: true, time: Time.at(1))
    local = chat.with(id: "local", network_pin: false, time: Time.at(2))
    @hub.inbox.replace(Snapshot.new([chat, remote, local], [], false))
    @hub.inbox.pin(local.key, true)
    assert_equal [local, remote, chat], @hub.inbox.visible
    @hub.inbox.filter = :pinned
    assert_equal [local], @hub.inbox.visible
    @hub.inbox.filter = :network_pins
    assert_equal [remote], @hub.inbox.visible
  end
end
