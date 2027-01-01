class TelegramContactsTest < Minitest::Test
  include Communicator

  class API < TelegramTest::API
    attr_accessor :permission, :created, :after_create

    def request(query, token)
      token.raise_if_cancelled!
      case query["@type"]
      when "searchContacts"
        requests << query
        { "@type" => "users", "user_ids" => users.keys }
      when "canSendMessageToUser"
        requests << query
        { "@type" => permission || "canSendMessageToUserResultOk" }
      when "createPrivateChat"
        requests << query
        after_create&.call
        created || chats.fetch(query.fetch("user_id"))
      else super
      end
    end
  end

  def setup
    @api = API.new
    @token = EltenAPI::Tasks::CancellationToken.new
    @log = Diagnostics.new
    @client = Telegram.new(@api, @log)
    @user = @api.users[2] = { "@type" => "user", "id" => 2, "first_name" => "Łukasz", "last_name" => "Żuk",
      "usernames" => { "active_usernames" => ["lucas"] }, "is_contact" => true, "have_access" => true,
      "paid_message_star_count" => 0, "type" => { "@type" => "userTypeRegular" } }
    @chat = @api.chats[2] = { "@type" => "chat", "id" => 2, "title" => "Łukasz Żuk",
      "type" => { "@type" => "chatTypePrivate", "user_id" => 2 }, "has_protected_content" => false,
      "message_auto_delete_time" => 0, "unread_count" => 0, "permissions" => { "can_send_basic_messages" => true },
      "notification_settings" => { "@type" => "chatNotificationSettings", "mute_for" => 0 } }
  end

  def search
    @client.search_contacts(" Łukasz ", @token)
  end

  def test_search_only_in_known_contacts_without_creating_chats
    excluded = [{ "type" => { "@type" => "userTypeBot" } }, { "is_contact" => false },
      { "restriction_info" => {} }, { "paid_message_star_count" => 1 }, { "have_access" => false },
      { "first_name" => "123456789", "last_name" => "", "usernames" => nil }]
    excluded.each_with_index { |fields, i| @api.users[i + 3] = @user.merge(fields).merge("id" => i + 3) }
    @api.users[1] = @user.merge("id" => 1)
    assert_equal [Recipient.new("telegram", "2", "Łukasz Żuk", "@lucas")], search
    assert_equal [{ "@type" => "searchContacts", "query" => "Łukasz", "limit" => 30 }], @api.requests
    refute_includes @log.report, "Łukasz"
  end

  def test_empty_query_is_bounded_even_if_provider_returns_extra_items
    (3..40).each { |id| @api.users[id] = @user.merge("id" => id) }
    assert_equal 30, @client.search_contacts("", @token).size
    assert_equal "", @api.requests.first["query"]
  end

  def test_explicit_send_rechecks_contact_and_uses_plain_unpaid_message
    assert_equal "2", @client.start_chat(search.first, "Dzień dobry", @token)
    assert_equal %w[searchContacts getUser canSendMessageToUser createPrivateChat getUser getChat sendMessage], @api.methods_called
    refute @api.requests[2]["only_local"]
    refute @api.requests[3]["force"]
    data = @api.requests.last
    assert_equal 2, data["chat_id"]
    assert_equal "Dzień dobry", data.dig("input_message_content", "text", "text")
    refute data["options"].key?("paid_message_star_count")
    refute_includes @log.report, "Dzień dobry"
  end

  def test_selection_checks_private_chat_without_sending_or_creating_a_forced_chat
    recipient = search.first
    assert_nil @client.contact_chat_id(recipient, @token)
    @chat["positions"] = [{ "list" => { "@type" => "chatListArchive" } }]
    assert_equal "2", @client.contact_chat_id(recipient, @token)
    @api.created = @chat.merge("type" => { "@type" => "chatTypePrivate", "user_id" => 3 })
    assert_raises(Failure) { @client.contact_chat_id(recipient, @token) }
    @client.clear_contacts
    assert_raises(Failure) { @client.contact_chat_id(recipient, @token) }
    refute @api.requests.any? { |request| request["force"] }
    refute @api.methods_called.intersect?(%w[sendMessage canSendMessageToUser])
  end

  def test_telegram_direct_contact_opens_the_saved_thread_with_editor_focus
    Session.token = "session"
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, routes: { "telegram" => "direct" })
    def @api.start(token) = :td_ready
    @api.messages[2] = []
    assert hub.connect_telegram(@api)
    chat = hub.inbox.visible.first
    hub.save_draft(chat.key, "Szkic")
    dialog = NewConversationTest::Dialog.new(hub, View.new(host))
    dialog.query = "Łukasz"
    dialog.choices = [0]
    Form.steps = [proc do |form|
      assert_instance_of ListBox, form.fields.first
      assert_equal "Szkic", form.fields.fetch(form.index).text
      form.cancel_button.press
    end]
    dialog.run
    assert_empty Form.steps
    assert_equal chat.key, hub.inbox.selection
    assert_equal "Szkic", hub.drafts[chat.key]
    assert_includes @api.methods_called, "getChatHistory"
    refute_includes @api.methods_called, "sendMessage"
  end

  def test_stale_selection_and_changed_account_are_refused
    previous = search.first
    selected = search.first
    assert_raises(Failure) { @client.start_chat(previous, "Hello", @token) }
    assert_raises(Failure) { @client.start_chat(selected.with(id: "3"), "Hello", @token) }
    assert_raises(Failure) { @client.start_chat(selected, "   ", @token) }
    @api.account_id = "8"
    assert_equal :expired, assert_raises(Failure) { @client.start_chat(selected, "Hello", @token) }.reason
    assert_equal %w[searchContacts searchContacts], @api.methods_called
  end

  def test_changes_in_contact_or_payment_require_a_new_selection
    selected = search.first
    @user["first_name"] = "New"
    assert_raises(Failure) { @client.start_chat(selected, "Hello", @token) }
    @user["first_name"] = "Łukasz"
    @api.permission = "canSendMessageToUserResultUserHasPaidMessages"
    assert_equal :readonly, assert_raises(Failure) { @client.start_chat(selected, "Hello", @token) }.reason
    refute_includes @api.methods_called, "createPrivateChat"
    refute_includes @api.methods_called, "sendMessage"
  end

  def test_recipient_and_chat_protections_are_checked_again_after_creation
    selected = search.first
    [{ "title" => "Other" }, { "type" => { "@type" => "chatTypePrivate", "user_id" => 9 } },
      { "type" => { "@type" => "chatTypeSecret", "user_id" => 2 } }, { "message_auto_delete_time" => 60 },
      { "has_protected_content" => true }, { "block_list" => {} }].each do |change|
      @api.created = @chat.merge(change)
      assert_raises(Failure) { @client.start_chat(selected, "Hello", @token) }
    end
    @api.created = nil
    @api.after_create = proc { @user["is_contact"] = false }
    assert_raises(Failure) { @client.start_chat(selected, "Hello", @token) }
    refute_includes @api.methods_called, "sendMessage"
  end

  def test_cancelled_selection_does_not_send
    selected = search.first
    @token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.start_chat(selected, "Hello", @token) }
    assert_equal ["searchContacts"], @api.methods_called
  end
end
