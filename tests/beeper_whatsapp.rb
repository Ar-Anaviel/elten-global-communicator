class BeeperWhatsAppTest < Minitest::Test
  include Communicator

  def setup
    @token = EltenAPI::Tasks::CancellationToken.new
    @api = FixtureAPI.new
    @client = Beeper.new(@api)
    @account = @api.data["accounts"].first
    @account["network"] = "WhatsApp"
    @account["bridge"] = { "id" => "local-whatsapp", "type" => "whatsapp", "provider" => "local" }
  end

  def snapshot
    @client.snapshot(["whatsapp"], 40, @token)
  end

  def test_local_bridge_identifies_whatsapp_without_a_display_label
    @account.delete("network")
    @account["status"] = "backfilling"
    result = snapshot
    assert_empty result.errors
    chat = result.chats.fetch(0)
    assert_equal ["whatsapp", "id", "!r/1:host"], chat.key
    assert_equal "Józef", chat.last_sender
    assert_equal ["Żółć"], @client.history(chat, nil, @token).items.map(&:text)
    assert_equal "pending", @client.send_text(chat, "Test", @token)
    assert_equal ["chats/%21r%2F1%3Ahost/messages", { "text" => "Test" }], @api.requests.last
  end

  def test_only_selected_local_whatsapp_accounts_are_queried
    assert_empty @client.snapshot(["telegram"], 40, @token).chats
    bridge = @account["bridge"]
    ["cloud", "self-hosted", "platform-sdk", nil].each do |provider|
      @account["bridge"] = bridge.merge("provider" => provider)
      assert_empty snapshot.chats
    end
    ["whatsapp-other", "local-whatsapp", "meta", nil].each do |type|
      @account["bridge"] = bridge.merge("type" => type)
      assert_empty snapshot.chats
    end
    @account.delete("bridge")
    assert_equal [["whatsapp", :unavailable]], snapshot.errors
    assert_equal ["accounts"], @api.requests.map(&:first).uniq
  end

  def test_route_change_cancels_operations_before_fetching_chat_data
    chat = snapshot.chats.fetch(0)
    @api.requests.clear
    @account["bridge"]["provider"] = "cloud"
    assert_raises(Failure) { @client.history(chat, nil, @token) }
    assert_raises(Failure) { @client.send_text(chat, "Test", @token) }
    assert_equal [["accounts", nil], ["accounts", nil]], @api.requests
  end

  def test_hidden_messages_do_not_surface_in_previews_history_or_replies
    rows = @api.data["chats?accountIDs=id&limit=40"]["items"]
    rows << @api.chat.merge("merge" => {}) << @api.chat.merge("mergedIntoChatID" => "other")
    hidden = @api.message.merge("id" => "hidden", "isHidden" => true)
    rows.first["preview"] = hidden
    path = "chats/%21r%2F1%3Ahost/messages"
    @api.data[path]["items"] << hidden << @api.message.merge("id" => "deleted", "isDeleted" => true)
    @api.data["#{path}/hidden"] = hidden
    result = snapshot
    assert_equal 1, result.chats.size
    chat = result.chats.fetch(0)
    assert_nil chat.preview
    assert_nil chat.last_sender
    assert_nil chat.last_mine
    history = @client.history(chat, nil, @token).items
    assert_equal ["deleted", "m1"], history.map(&:id).sort
    marker = history.find { |item| item.id == "deleted" }
    assert marker.deleted
    assert_equal "Wiadomość usunięta.", marker.text
    assert_raises(Failure) { @client.send_text(chat, "Test", @token, reply_to: "hidden") }
    assert_empty @api.requests.filter_map(&:last)
  end
end
