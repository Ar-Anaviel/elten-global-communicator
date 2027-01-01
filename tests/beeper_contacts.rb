class BeeperContactsTest < Minitest::Test
  include Communicator

  CONTACTS = "accounts/id/contacts/list?limit=30"
  CHAT = "chats/%21r%2F1%3Ahost"

  def setup
    @token = EltenAPI::Tasks::CancellationToken.new
    @api = FixtureAPI.new
    @data = @api.data
    @client = Beeper.new(@api)
    @account = @client.contact_accounts(["messenger"], @token).first
    @peer = { "id" => "other", "fullName" => "Małgorzata", "username" => "gosia" }
    @data[CONTACTS] = { "items" => [@peer] }
    @members = { "hasMore" => false, "items" => [@peer, { "id" => "me", "isSelf" => true }], "total" => 2 }
    @data[CHAT] = @api.chat.merge("type" => "single", "participants" => @members)
    @data["POST chats/start"] = @data[CHAT].dup
  end

  def contact
    @client.search_contacts("", @token, account: @account).fetch(0)
  end

  def start(person, account = @account)
    @client.start_chat(person, "Cześć", @token, account: account)
  end

  def posted_messages
    @api.requests.select { |path, body| body && path.end_with?("/messages") }
  end

  def test_search_encodes_selected_local_account_and_query
    @data["accounts"] << @data["accounts"].first.merge("accountID" => "wa/+?",
      "network" => "WhatsApp", "bridge" => { "provider" => "local", "type" => "whatsapp" })
    @data["accounts"] << @data["accounts"].last.merge("accountID" => "other",
      "bridge" => { "provider" => "cloud", "type" => "whatsapp" })
    accounts = @client.contact_accounts(["whatsapp"], @token)
    assert_equal 1, accounts.size
    assert_instance_of BeeperWhatsAppAccount, accounts.first
    @data["accounts/wa%2F%2B%3F/contacts?query=%2B48+%26+%C5%BC"] = { "items" => [@peer] }
    results = @client.search_contacts("+48 & ż", @token, account: accounts.first)
    assert_equal [Recipient.new("whatsapp", "other", "Małgorzata", "gosia")], results
    assert results.first.id.frozen?
    refute @api.requests.any? { |_, body| body }
  end

  def test_limits_contacts_and_skips_unavailable_or_ambiguous_entries
    blocked = %w[isSelf cannotMessage isPending isNetworkBot].map { |key| @peer.merge("id" => key, key => true) }
    blocked += [@peer.merge("id" => "a"), @peer.merge("id" => "b"),
      @peer.merge("id" => "c", "accountID" => "wrong"), { "id" => "missing-name" },
      @peer.merge("id" => "d"), @peer.merge("id" => "d", "cannotMessage" => true)]
    allowed = 35.times.map { |i| { "id" => "peer#{i}", "fullName" => "Name #{i}" } }
    @data[CONTACTS]["items"] = blocked + allowed
    results = @client.search_contacts("", @token, account: @account)
    assert_equal allowed.first(30).map { |row| row["id"] }, results.map(&:id)
  end

  def test_resolves_without_text_and_sends_only_once_after_verification
    person = contact
    assert_equal "!r/1:host", start(person)
    assert_equal [["chats/start", { "accountID" => "id", "user" => { "id" => "other" }, "allowInvite" => false }],
      ["accounts", nil], [CHAT, nil], ["#{CHAT}/messages", { "text" => "Cześć" }]], @api.requests.last(4)
    assert_raises(Failure) { start(person) }
    assert_equal 1, posted_messages.size
  end

  def test_never_selects_an_ambiguous_archived_or_changed_chat
    path = "chats?accountIDs=id&limit=200"
    current = @data[CHAT]
    [[current, current.merge("id" => "different")], [current.merge("isArchived" => true)],
      [current.merge("participants" => @members.merge("hasMore" => true))]].each do |rows|
      @data[path] = { "items" => rows }
      assert_raises(Failure) { @client.contact_chat_id(contact, @token, account: @account) }
    end
    @data[path] = { "items" => [current] }
    @data[CHAT] = current.merge("participants" => @members.merge("items" => [{ "id" => "changed" }], "total" => 1))
    assert_raises(Failure) { @client.contact_chat_id(contact, @token, account: @account) }
    refute @api.requests.any? { |_, body| body }
  end

  def test_chat_found_after_incomplete_lookup_cannot_send_to_hidden_thread
    selected = contact
    result = assert_raises(Failure) do
      @client.start_chat(selected, "Cześć", @token, account: @account) do |key|
        key == ["messenger", "id", "!r/1:host"]
      end
    end
    assert_equal :hidden_chat, result.reason
    assert_empty posted_messages
  end

  def test_rejects_replaced_selection_or_different_account
    @data["accounts"] << @data["accounts"].first.merge("accountID" => "second")
    other = @client.contact_accounts(["messenger"], @token).last
    person = contact
    assert_raises(Failure) { start(person, other) }
    person = contact
    contact
    assert_raises(Failure) { start(person) }
    person = contact
    @client.clear_contacts
    assert_raises(Failure) { start(person) }
    person = contact
    @data["accounts"].first["bridge"]["provider"] = "cloud"
    assert_raises(Failure) { start(person) }
    refute @api.requests.any? { |_, body| body }
  end

  def test_rejects_unsafe_resolved_or_refreshed_chat
    ["POST chats/start", CHAT].each do |key|
      original = @data[key]
      [{ "type" => "group" }, { "accountID" => "wrong" }, { "isArchived" => true },
       { "isReadOnly" => true }, { "merge" => {} }, { "capabilities" => { "maxTextLength" => 2 } },
       { "participants" => @members.merge("hasMore" => true) },
       { "participants" => @members.merge("total" => 3) },
       { "participants" => @members.merge("items" => [@peer, { "id" => "someone" }]) },
       { "participants" => @members.merge("items" => [{ "id" => "wrong" }], "total" => 1) },
       { "participants" => @members.merge("items" => [@peer.merge("cannotMessage" => true)], "total" => 1) }
      ].each do |change|
        @data[key] = original.merge(change)
        assert_raises(Failure) { start(contact) }
      end
      @data[key] = original
    end
    assert_empty posted_messages
  end

  def test_no_retry_or_first_message_when_resolution_fails
    @data["POST chats/start"] = Failure.new(:service)
    person = contact
    assert_raises(Failure) { start(person) }
    assert_raises(Failure) { start(person) }
    assert_equal 1, @api.requests.count { |path, _| path == "chats/start" }
    assert_empty posted_messages
  end

  def test_uncertain_delivery_does_not_send_twice
    @data["POST #{CHAT}/messages"] = Failure.new(:timeout)
    person = contact
    assert_equal :uncertain, assert_raises(Failure) { start(person) }.reason
    assert_raises(Failure) { start(person) }
    assert_equal 1, posted_messages.size
  end
end
