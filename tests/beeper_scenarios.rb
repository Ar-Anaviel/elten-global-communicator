class BeeperScenarioTest < Minitest::Test
  include Communicator

  PATH = "chats/%21r%2F1%3Ahost"

  def setup
    @token = EltenAPI::Tasks::CancellationToken.new
    @api = FixtureAPI.new
    @client = Beeper.new(@api)
    @row = @api.message.merge("isUnread" => true)
    @api.data[PATH + "/messages"]["items"] = [@row]
    @api.data[PATH + "/messages/m1"] = @row
    @chat = snapshot.chats.fetch(0)
  end

  def snapshot = @client.snapshot(["messenger"], 40, @token)

  def test_incomplete_beeper_account_lists_do_not_confirm_a_loss_or_forget_the_last_good_identity
    rows = @api.data["accounts"]
    second = rows.first.merge("accountID" => "second")
    rows << second
    @api.data["chats?accountIDs=second&limit=40"] = { "items" => [@api.chat.merge("accountID" => "second")] }
    owners = snapshot.chats.map(&:account)
    assert_equal 2, owners.size
    restricted = @client.snapshot(["messenger"], 40, @token, only_account: owners.first)
    assert_empty restricted.missing_accounts
    [nil, {}, second.except("status"), second.except("bridge")].each do |malformed|
      rows[1] = malformed
      result = snapshot
      assert_empty result.missing_accounts
      assert_equal [["messenger", :service]], result.errors
      assert_equal [owners.first], result.chats.map(&:account)
    end
    rows.pop
    assert_equal [owners.last], snapshot.missing_accounts
    assert_equal [owners.last], snapshot.missing_accounts
    rows << second
    assert_empty snapshot.missing_accounts
    @client.retain_networks(["whatsapp"])
    rows.pop
    assert_empty snapshot.missing_accounts
  end

  def test_conflicting_account_identity_blocks_only_that_account
    accounts = @api.data["accounts"]
    remote = accounts.first.merge("bridge" => { "type" => "messenger", "provider" => "cloud" })
    accounts << remote.merge("accountID" => "other") << accounts.first.dup
    assert_equal [@chat], snapshot.chats
    accounts << remote
    @api.requests.clear
    assert_empty snapshot.chats
    assert_raises(Failure) { @client.send_text(@chat, "Test", @token) }
    assert_equal ["accounts"], @api.requests.map(&:first).uniq
  end

  def test_queued_visit_does_not_confirm_changed_content
    message = @client.history(@chat, nil, @token).items.fetch(0)
    @api.data[PATH + "/messages/m1"] = @row.merge("text" => "Edited")
    assert_raises(Failure) { @client.read_message(@chat, message, @token) }
    assert_empty @api.requests.filter_map(&:last)
    @api.data[PATH + "/messages/m1"] = @row
    assert_equal 0, @client.read_message(@chat, message, @token)
  end

  def test_manual_read_without_preview_rechecks_fallback_message
    @api.data[PATH]["lastActivity"] = @row["timestamp"]
    @api.data[PATH].delete("preview")
    chat = @chat.with(preview: nil)
    @api.data[PATH + "/messages/m1"] = @row.merge("isDeleted" => true)
    assert_raises(Failure) { @client.read(chat, "m1", @token) }
    assert_empty @api.requests.filter_map(&:last)
    @api.data[PATH + "/messages/m1"] = @row
    @client.read(chat, "m1", @token)
    assert_equal [{ "messageID" => "m1" }], @api.requests.filter_map(&:last)
  end

  def test_deleted_copy_suppresses_stale_content_only_in_the_same_chat
    deleted = @row.merge("isDeleted" => true)
    rows = @api.data[PATH + "/messages"]["items"]
    rows << deleted.merge("accountID" => "other") << deleted.merge("chatID" => "other")
    assert_equal ["m1"], @client.history(@chat, nil, @token).items.map(&:id)
    rows << deleted
    2.times do
      rows.reverse!
      history = @client.history(@chat, nil, @token).items
      assert_equal ["m1"], history.map(&:id)
      assert history.first.deleted
      assert_equal "Wiadomość usunięta.", history.first.text
      refute history.first.unread
      refute history.first.attachment
    end
    rows << deleted.merge("isHidden" => true)
    assert_empty @client.history(@chat, nil, @token).items
  end

  def test_deleted_preview_and_history_do_not_expose_old_media_or_links
    row = @row.merge("isDeleted" => true, "text" => "Private", "linkedMessageID" => "secret",
      "attachments" => [{ "type" => "video", "id" => "asset" }])
    @api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"] = row
    assert_equal "Wiadomość usunięta.", snapshot.chats.first.preview_text
    @api.data[PATH + "/messages"]["items"] = [row]
    item = @client.history(@chat, nil, @token).items.first
    assert item.deleted
    refute item.attachment
    assert_nil item.reply_to
    refute item.forwardable
    assert_nil item.actions
    assert_nil item.deletion
    row["isHidden"] = true
    assert_nil snapshot.chats.first.preview_text
  end

  def test_send_does_not_confirm_another_account_or_repeat_the_write
    @api.data["POST " + PATH + "/messages"]["accountID"] = "other"
    error = assert_raises(Failure) { @client.send_text(@chat, "Test", @token) }
    assert_equal :uncertain, error.reason
    assert_equal 1, @api.requests.count(&:last)
  end

  def test_negative_read_confirmation_does_not_clear_unread_count
    @api.data["POST " + PATH + "/read"] = { "success" => false }
    message = @client.history(@chat, nil, @token).items.fetch(0)
    assert_raises(Failure) { @client.read_message(@chat, message, @token) }
    assert_raises(Failure) { @client.read(@chat, "m1", @token) }
    assert_equal 1, snapshot.chats.first.unread
  end

  def test_ctrl_w_on_a_beeper_message_uses_the_selected_message_id
    previous, Session.token = Session.token, "test-session"
    @api.data["POST " + PATH + "/read"] = @api.chat.merge("unreadCount" => 0)
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    hub.connect(@client)
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      list.options_menu.shortcuts.fetch("w").call
      form.cancel_button.press
    end]
    ThreadView.new(hub, View.new(host), hub.inbox.chats.fetch(@chat.key)).run
    hub.tick
    assert_equal [[PATH + "/read", { "messageID" => "m1" }]], @api.requests.select(&:last)
    assert_equal 0, hub.inbox.chats.fetch(@chat.key).unread
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = previous
  end

  def test_beeper_tab_finishes_a_started_read_only_on_the_selected_account
    previous, Session.token = Session.token, "test-session"
    @api.data["accounts"] << @api.data["accounts"].first.merge("accountID" => "second")
    @api.data["chats?accountIDs=second&limit=40"] = { "items" => [@api.chat.merge("accountID" => "second")] }
    @api.data["POST " + PATH + "/read"] = @api.chat.merge("unreadCount" => 0)
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    hub.connect(@client)
    other = hub.inbox.visible.find { |row| row.account.id == "second" }
    assert_equal @chat.id, other.id
    clock = 0.0
    screen = ThreadView.new(hub, View.new(host), hub.inbox.chats.fetch(@chat.key))
    screen.define_singleton_method(:now) { clock }
    hub.define_singleton_method(:monotonic) { clock }
    Form.steps = [proc do |form|
      list, editor = form.fields
      tick = proc { |n| n.times { clock += 0.25; form.timer.call } }
      assert_same editor, form.fields[form.index]
      editor.trigger(:focus)
      tick.call(16)
      assert_empty @api.requests.select(&:last)
      editor.trigger(:blur)
      form.index = list
      list.trigger(:focus)
      tick.call(8)
      list.trigger(:focus)
      list.trigger(:move)
      list.trigger(:blur)
      form.index = editor
      editor.trigger(:focus)
      tick.call(4)
      assert_empty @api.requests.select(&:last)
      tick.call(3)
      assert_equal 0, hub.inbox.chats.fetch(@chat.key).unread
      assert_equal 1, hub.inbox.chats.fetch(other.key).unread
      form.cancel_button.press
    end]
    screen.run(reply: true)
    assert_equal [[PATH + "/read", { "messageID" => "m1" }]], @api.requests.select(&:last)
    assert_match(/point=read_timer .*reason=threshold elapsed_ms=3250/, hub.diagnostics.report)
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = previous
  end

  def test_partial_read_sends_only_the_verified_message_and_uses_the_returned_count
    latest = @row.merge("id" => "m3", "timestamp" => "2026-01-02T18:22:00.000Z")
    current = @api.chat.merge("preview" => latest, "unreadCount" => 3)
    @api.data[PATH] = current
    @api.data["chats?accountIDs=id&limit=40"]["items"] = [current]
    @api.data[PATH + "/messages"]["items"] = [latest, @row]
    chat = snapshot.chats.first
    message = @client.history(chat, nil, @token).items.first
    @api.data["POST " + PATH + "/read"] = current.merge("unreadCount" => 1)
    assert_equal 1, @client.read_message(chat, message, @token)
    assert_equal [[PATH + "/read", { "messageID" => "m1" }]], @api.requests.select(&:last)
    current["unreadCount"] = 1
    assert_equal 1, snapshot.chats.first.unread
  end

  def test_new_message_arriving_during_either_read_is_not_cleared
    message = @client.history(@chat, nil, @token).items.first
    latest = @row.merge("id" => "m2")
    @api.data["POST " + PATH + "/read"] = @api.chat.merge("preview" => latest, "unreadCount" => 1)
    assert_equal 1, @client.read_message(@chat, message, @token)
    assert_equal({ "unread" => 1 }, @client.read(@chat, "m1", @token))
    @api.data["POST " + PATH + "/read"]["unreadCount"] = 0
    assert_equal 1, @client.read_message(@chat, message, @token)
    assert_equal Array.new(3, [PATH + "/read", { "messageID" => "m1" }]), @api.requests.select(&:last)
  end

  def test_explicit_read_requires_count_and_only_reconciles_the_confirmed_preview
    assert_equal({}, @client.read(@chat, "m1", @token))
    assert_equal 1, snapshot.chats.first.unread
    @api.data["POST " + PATH + "/read"] = @api.chat.merge("unreadCount" => 0)
    assert_equal({ "unread" => 0 }, @client.read(@chat, "m1", @token))
    assert_equal 0, snapshot.chats.first.unread
    row = @api.data["chats?accountIDs=id&limit=40"]["items"].first
    row.merge!("unreadCount" => 0, "isMarkedUnread" => true)
    reminder = snapshot.chats.first
    assert reminder.reminder
    assert_equal 1, reminder.unread
    row.merge!("unreadCount" => 1, "isMarkedUnread" => false, "preview" => @row.merge("id" => "m2"))
    assert snapshot.chats.first.new_incoming?
    assert_equal 2, @api.requests.count(&:last)
  end

  def test_read_rejects_mismatched_chat_or_account_and_bad_counts_without_retry
    message = @client.history(@chat, nil, @token).items.first
    [{ "id" => "other" }, { "chatID" => "other" }, { "accountID" => "other" },
      { "unreadCount" => -1 }, { "unreadCount" => "0" }, { "isArchived" => true }].each do |change|
      @api.data["POST " + PATH + "/read"] = @api.chat.merge(change)
      @api.requests.clear
      error = assert_raises(Failure) { @client.read_message(@chat, message, @token) }
      assert_equal :uncertain, error.reason
      assert_equal 1, @api.requests.count(&:last)
      assert_equal 1, snapshot.chats.first.unread
    end
  end
end
