class TelegramTest < Minitest::Test
  include Communicator

  class API
    attr_accessor :available, :added, :reaction_settings, :show_preview, :forward_result, :blocked_id
    attr_reader :requests, :chats, :users, :groups, :group_calls, :messages, :revision, :drains, :closed, :scope, :limits
    attr_accessor :account_id, :properties, :read_date, :viewers, :recipient, :sent, :mute_for, :delete_result
    attr_accessor :property_check

    def initialize
      @requests = []
      @scope, @limits = {}, {}
      @reaction_updates = {}
      @group_calls = {}
      @chats, @users, @groups, @messages, @versions = {}, {}, {}, {}, {}
      @revision = @drains = @mute_for = 0
      @account_id = "1"
      @properties = { "can_be_replied" => true }
      @viewers = []
      @sent = { "@type" => "message", "id" => 74, "is_outgoing" => true }
    end

    def display_name = "Tester"
    def drain_calls = []
    def cached_user(id) = @users[id]
    def notification_limits(chat, message) = @limits[[chat, message]]
    def deleted_message_ids(_chat) = {}
    def watch_history(_chat, _items) = nil
    def chat_revision(id) = @versions.fetch(id, 0)
    def typing?(id) = id == @recipient
    def close = @closed = true
    def methods_called = @requests.map { |query| query.fetch("@type") }

    def change(id)
      @versions[id] = (@revision += 1)
    end

    def reacted(chat_id, message_id, user_id, emoji)
      change(chat_id)
      @reaction_updates[[chat_id, message_id]] = [
        [{ "@type" => "messageSenderUser", "user_id" => user_id }, { "@type" => "reactionTypeEmoji", "emoji" => emoji }]
      ]
    end

    def take_reaction_updates
      pending, @reaction_updates = @reaction_updates, {}
      pending
    end

    def drain(token)
      token.raise_if_cancelled!
      @drains += 1
    end

    def request(query, token)
      token.raise_if_cancelled!
      @requests << query
      id = query["chat_id"]
      case query["@type"]
      when "getChats"
        { "@type" => "chats", "chat_ids" => @chats.keys.first(query["limit"]) }
      when "getChat" then @chats.fetch(id)
      when "getUser" then @users.fetch(query["user_id"]) { raise Communicator::Failure.new(:unavailable) }
      when "getSupergroup" then @groups.fetch(query["supergroup_id"])
      when "getGroupCall"
        result = @group_calls.fetch(query["group_call_id"]) { raise Communicator::Failure.new(:unavailable) }
        raise result if result.is_a?(Exception)
        result
      when "getChatHistory"
        start = query["from_message_id"]
        rows = @messages.fetch(id).select { |row| start.zero? || row["id"] <= start }
        { "@type" => "messages", "messages" => rows.first(query["limit"]) }
      when "getMessage"
        @messages.fetch(id).find { |item| item["id"] == query["message_id"] } || raise(Communicator::Failure.new(:unavailable))
      when "getMessages"
        by_id = @messages.fetch(id).to_h { |row| [row["id"], row] }
        { "@type" => "messages", "messages" => by_id.values_at(*query["message_ids"]) }
      when "getMessageProperties"
        props = @properties.merge("@type" => "messageProperties")
        props["can_be_forwarded"] = false if @blocked_id == query["message_id"]
        @property_check&.call(query["message_id"], props)
        props
      when "deleteMessages"
        raise @delete_result if @delete_result.is_a?(Exception)
        return @delete_result if @delete_result
        @messages.fetch(id).reject! { |row| query.fetch("message_ids").include?(row["id"]) }
        @chats.fetch(id)["last_message"] = @messages.fetch(id).first
        { "@type" => "ok" }
      when "forwardMessages"
        raise @forward_result if @forward_result.is_a?(Exception)
        @forward_result || { "@type" => "messages", "messages" => query["message_ids"].each_index.map do |index|
          @sent.merge("chat_id" => id, "id" => 1000 + index)
        end }
      when "getMessageReadDate" then @read_date
      when "getMessageViewers" then { "@type" => "messageViewers", "viewers" => @viewers }
      when "editMessageText"
        target = @messages.fetch(id).find { |entry| entry["id"] == query["message_id"] }
        target["content"]["text"] = query.dig("input_message_content", "text")
        target["edit_date"] = 1_701_000_000
        target
      when "getMessageAvailableReactions" then @available
      when "getMessageAddedReactions"
        result = @added.fetch(query["offset"])
        raise result if result.is_a?(Exception)
        result.merge("@type" => "addedReactions")
      when "addMessageReaction", "removeMessageReaction" then { "@type" => "ok" }
      when "sendMessage" then { "chat_id" => id }.merge(@sent)
      when "sendChatAction" then { "@type" => "ok" }
      when "viewMessages"
        result = @chats.fetch(id)
        result["last_read_inbox_message_id"] = query.fetch("message_ids").max
        result["unread_count"] = @messages.fetch(id).count do |item|
          !item["is_outgoing"] && item["id"] > result["last_read_inbox_message_id"]
        end
        { "@type" => "ok" }
      when "toggleChatIsPinned"
        main = @chats.fetch(id).fetch("positions").find { |pos| pos["list"] == query["chat_list"] }
        main["is_pinned"] = query.fetch("is_pinned")
        { "@type" => "ok" }
      when "toggleChatIsMarkedAsUnread"
        @chats.fetch(id)["is_marked_as_unread"] = query.fetch("is_marked_as_unread")
        { "@type" => "ok" }
      when "getScopeNotificationSettings"
        { "@type" => "scopeNotificationSettings", "mute_for" => @mute_for, "show_preview" => @show_preview }.merge(@scope)
      when "setChatNotificationSettings"
        @chats.fetch(id)["notification_settings"] = query.fetch("notification_settings")
        { "@type" => "ok" }
      else raise "Unexpected method #{query['@type']}"
      end
    end
  end

  def setup
    @api = API.new
    @log = Diagnostics.new
    @client = Telegram.new(@api, @log)
    @token = EltenAPI::Tasks::CancellationToken.new
    @api.users[2] = { "@type" => "user", "id" => 2, "first_name" => "Łukasz", "type" => { "@type" => "userTypeRegular" } }
    @private = add_chat(2, "Łukasz", "@type" => "chatTypePrivate", "user_id" => 2)
  end

  def add_chat(id, title, type)
    messages = @api.messages[id] = [item(id, 63), item(id, 62)]
    @api.chats[id] = { "@type" => "chat", "id" => id, "title" => title, "type" => type,
      "has_protected_content" => false, "message_auto_delete_time" => 0,
      "permissions" => { "can_send_basic_messages" => true }, "last_message" => messages.first,
      "unread_count" => 2, "last_read_inbox_message_id" => 61, "last_read_outbox_message_id" => 0,
      "notification_settings" => { "@type" => "chatNotificationSettings", "use_default_mute_for" => false,
        "mute_for" => 0, "sound_id" => "186416", "show_preview" => false } }
  end

  def item(chat, id, fields = {})
    { "@type" => "message", "id" => id, "chat_id" => chat, "date" => 1_700_000_000 + id,
      "is_outgoing" => false, "sender_id" => { "@type" => "messageSenderUser", "user_id" => 2 },
      "can_be_saved" => true, "self_destruct_in" => 0.0, "auto_delete_in" => 0.0,
      "content" => { "@type" => "messageText", "text" => { "text" => "Dzień dobry" } } }.merge(fields)
  end

  def snapshot(limit = 40)
    @client.snapshot(["telegram"], limit, @token)
  end

  def test_direct_account_identity_ignores_display_name_but_requires_service_and_route
    chat = snapshot.chats.fetch(0)
    account = chat.account
    assert_equal "Tester", account.name
    renamed = account.with(name: "New name")
    assert chat.same_thread?(chat.with(account: renamed))
    assert_equal 1, [account, renamed].uniq.size
    refute_equal account, account.with(network: "messenger")
    refute_equal account, Account.new("telegram", account.id, account.name)
    refute_equal account, account.with(id: "2")
  end

  def test_pending_connection_keeps_the_account_preview_but_does_not_replay_notifications
    waiting = false
    @api.define_singleton_method(:connection_pending?) { waiting }
    initial = snapshot
    refute_empty initial.chats
    waiting = true
    current = snapshot
    assert_equal [["telegram", :busy]], current.errors
    assert_equal initial.chats, current.chats
    assert_empty current.reaction_events
    assert_empty @client.snapshot(["messenger"], 40, @token).chats
    @api.account_id = "9"
    assert_equal :expired, assert_raises(Failure) { snapshot }.reason
    @api.account_id = "1"
    waiting = false
    assert_empty snapshot.errors
  end

  def chat
    snapshot.chats.first
  end

  def add_group
    add_chat(-5, "Readers", "@type" => "chatTypeBasicGroup", "basic_group_id" => 5)
  end

  def active_video_chat(id)
    { "@type" => "groupCall", "id" => id, "is_active" => true, "is_video_chat" => true,
      "scheduled_start_date" => 0, "is_live_story" => false, "is_rtmp_stream" => false,
      "is_joined" => false, "need_rejoin" => false }
  end

  def deletion_fixture
    row = chat
    items = @client.history(row, nil, @token).items
    @api.properties.merge!("can_be_deleted_only_for_self" => true, "can_be_deleted_for_all_users" => true)
    @api.requests.clear
    [row, items]
  end

  def test_delete_batch_at_limit_uses_one_request_for_all_selected_ids
    @api.messages[2] = 100.downto(1).map { |id| item(2, id, "is_outgoing" => id.even?) }
    @private["last_message"] = @api.messages[2].first
    row, recent = deletion_fixture
    items = @client.history(row, recent.first.id, @token).items + recent
    assert_equal 100, items.size
    assert_equal true, @client.delete_messages(row, items, :everyone, @token)
    assert_equal 1, @api.methods_called.count("getMessages")
    assert_equal (1..100).to_a, @api.requests.filter_map { |q| q["message_id"] if q["@type"] == "getMessageProperties" }
    assert_equal [{ "@type" => "deleteMessages", "chat_id" => 2, "message_ids" => (1..100).to_a, "revoke" => true }],
      @api.requests.select { |q| q["@type"] == "deleteMessages" }
    assert_empty @client.history(row, nil, @token).items
  end

  def test_delete_batch_rejects_invalid_counts_ids_and_scopes_without_requests
    row, items = deletion_fixture
    [nil, [], [nil], [items.first, items.first], [items.first.with(id: "0")],
      [items.first.with(id: (Telegram::MAX_ID + 1).to_s)], (1..101).map { |i| items.first.with(id: i.to_s) }].each do |bad|
      assert_equal :format, assert_raises(Failure) { @client.delete_messages(row, bad, :me, @token) }.reason
    end
    assert_equal :format, assert_raises(Failure) { @client.delete_messages(row, items, :all, @token) }.reason
    refute @api.requests.any?
  end

  def test_delete_batch_scope_must_remain_available_for_every_message
    row, items = deletion_fixture
    items.each { |m| assert_equal [:me, :everyone], @client.delete_message_scopes(row, m, @token) }
    @api.property_check = proc do |id, props|
      props[id == 62 ? "can_be_deleted_only_for_self" : "can_be_deleted_for_all_users"] = false
    end
    [:everyone, :me].each do |scope|
      assert_equal :denied, assert_raises(Failure) { @client.delete_messages(row, items, scope, @token) }.reason
    end
    refute_includes @api.methods_called, "deleteMessages"
    assert_equal 2, @api.messages[2].size
  end

  def test_delete_batch_rejects_foreign_missing_and_replaced_targets
    add_group
    row, items = deletion_fixture
    other = snapshot.chats.last
    foreign = @client.history(other, nil, @token).items.first
    assert_raises(Failure) { @client.delete_messages(row, [foreign, items.last], :everyone, @token) }
    @api.messages[2].first["edit_date"] = 1_701_000_000
    assert_raises(Failure) { @client.delete_messages(row, items, :me, @token) }
    @api.messages[2].shift
    assert_raises(Failure) { @client.delete_messages(row, items, :me, @token) }
    refute_includes @api.methods_called, "deleteMessages"
  end

  def test_delete_batch_rechecks_edits_during_permission_checks_but_allows_unrelated_messages
    row, items = deletion_fixture
    pass = 0
    @api.property_check = proc do |id, _props|
      next unless id == 63
      pass += 1
      @api.messages[2].last["edit_date"] = 1_701_000_000 if pass == 2
      @api.change(2)
    end
    assert_equal :unavailable, assert_raises(Failure) { @client.delete_messages(row, items, :me, @token) }.reason
    refute_includes @api.methods_called, "deleteMessages"
    items = @client.history(row, nil, @token).items
    @api.property_check = proc do |id, _props|
      next unless id == 63
      @api.property_check = nil
      @api.messages[2].unshift(item(2, 64))
      @api.change(2)
    end
    assert @client.delete_messages(row, items.reverse, :me, @token)
    assert_equal [64], @api.messages[2].map { |m| m["id"] }
    assert_equal [{ "@type" => "deleteMessages", "chat_id" => 2, "message_ids" => [63, 62], "revoke" => false }],
      @api.requests.select { |q| q["@type"] == "deleteMessages" }
  end

  def test_delete_batch_rejects_an_account_switch_during_permission_checks
    row, items = deletion_fixture
    @api.property_check = proc { |id, _props| @api.account_id = "7" if id == 63 }
    assert_equal :expired, assert_raises(Failure) { @client.delete_messages(row, items, :everyone, @token) }.reason
    refute_includes @api.methods_called, "deleteMessages"
  end

  def test_delete_batch_is_never_retried_or_split_on_denial_or_interruption
    row, items = deletion_fixture
    [[:denied, :denied], [:timeout, :uncertain], [:offline, :uncertain]].each do |reason, expected|
      @api.delete_result = Failure.new(reason)
      @api.requests.clear
      assert_equal expected, assert_raises(Failure) { @client.delete_messages(row, items, :everyone, @token) }.reason
      assert_equal [[62, 63]], @api.requests.filter_map { |q| q["message_ids"] if q["@type"] == "deleteMessages" }
    end
    @api.delete_result = nil
    @api.requests.clear
    @api.property_check = proc { |id, _props| @token.cancel if id == 63 }
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.delete_messages(row, items, :me, @token) }
    refute_includes @api.methods_called, "deleteMessages"
  end

  def test_delete_received_message_for_me_refreshes_only_that_chat_even_when_readonly
    @private["permissions"]["can_send_basic_messages"] = false
    add_group
    row = chat
    assert row.readonly
    original = @client.history(row, nil, @token).items.last
    @api.properties.merge!("can_be_deleted_only_for_self" => true, "can_be_deleted_for_all_users" => true)
    assert_equal [:me, :everyone], @client.delete_message_scopes(row, original, @token)
    @api.requests.clear
    assert_equal true, @client.delete_message(row, original, :me, @token)
    assert_equal %w[getChat getMessage getMessageProperties deleteMessages], @api.methods_called
    assert_equal({ "@type" => "deleteMessages", "chat_id" => 2, "message_ids" => [63], "revoke" => false }, @api.requests.last)
    @api.requests.clear
    assert_equal "62", snapshot.chats.first.preview
    assert_equal [2], @api.requests.select { |q| q["@type"] == "getChat" }.map { |q| q["chat_id"] }
    assert_equal ["62"], @client.history(row, nil, @token).items.map(&:id)
    assert_equal [63, 62], @api.messages[-5].map { |m| m["id"] }
    refute_includes @log.report, "Dzień dobry"
  end

  def test_delete_permissions_can_change_after_confirmation_and_never_switch_scope
    row = chat
    original = @client.history(row, nil, @token).items.last
    @api.properties["can_be_deleted_for_all_users"] = true
    assert_equal [:everyone], @client.delete_message_scopes(row, original, @token)
    @api.properties["can_be_deleted_for_all_users"] = "true"
    assert_empty @client.delete_message_scopes(row, original, @token)
    @api.properties["can_be_deleted_only_for_self"] = true
    assert_equal :denied, assert_raises(Failure) { @client.delete_message(row, original, :everyone, @token) }.reason
    assert_equal [:me], @client.delete_message_scopes(row, original, @token)
    [nil, false, "everyone", :self].each do |scope|
      assert_equal :format, assert_raises(Failure) { @client.delete_message(row, original, scope, @token) }.reason
    end
    @token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.delete_message(row, original, :me, @token) }
    refute_includes @api.methods_called, "deleteMessages"
  end

  def test_delete_in_a_supergroup_is_always_for_everyone
    @api.groups[11] = { "@type" => "supergroup", "id" => 11, "is_channel" => false }
    add_chat(-11, "Book club", "@type" => "chatTypeSupergroup", "supergroup_id" => 11, "is_channel" => false)
    @api.messages[-11].first["is_outgoing"] = true
    @api.properties.merge!("can_be_deleted_only_for_self" => true, "can_be_deleted_for_all_users" => true)
    row = snapshot.chats.last
    original = @client.history(row, nil, @token).items.last
    assert_equal [:everyone], @client.delete_message_scopes(row, original, @token)
    assert_equal :denied, assert_raises(Failure) { @client.delete_message(row, original, :me, @token) }.reason
    assert_equal true, @client.delete_message(row, original, :everyone, @token)
    assert_equal({ "@type" => "deleteMessages", "chat_id" => -11, "message_ids" => [63], "revoke" => true }, @api.requests.last)
    assert_equal 1, @api.methods_called.count("deleteMessages")
  end

  def test_delete_rejects_replaced_or_unavailable_message_chat_sender_or_account
    add_group
    row, other = snapshot.chats
    original = @client.history(row, nil, @token).items.last
    @api.properties["can_be_deleted_for_all_users"] = true
    assert_raises(Failure) { @client.delete_message(other, original, :everyone, @token) }
    assert_raises(Failure) { @client.delete_message(row, original.with(sender: "Different"), :everyone, @token) }
    target = @api.messages[2].first
    [{ "edit_date" => 1 }, { "sending_state" => {} }, { "can_be_saved" => false },
      { "is_outgoing" => true }, { "date" => 10 }, { "id" => 88 }, { "chat_id" => -5 },
      { "content" => { "@type" => "messageText", "text" => { "text" => "New" } } }].each do |change|
      @api.messages[2][0] = target.merge(change)
      assert_raises(Failure) { @client.delete_message(row, original, :everyone, @token) }
    end
    @api.messages[2][0] = target
    @api.account_id = "7"
    assert_equal :expired, assert_raises(Failure) { @client.delete_message(row, original, :everyone, @token) }.reason
    refute_includes @api.methods_called, "deleteMessages"
  end

  def test_delete_poll_without_enabling_forwarding_or_hidden_content
    row = chat
    target = @api.messages[2].first
    poll = { "question" => { "text" => "Tea?" }, "options" => [{ "text" => { "text" => "Yes" } }] }
    target["content"] = { "@type" => "messagePoll", "poll" => poll }
    @api.properties["can_be_deleted_only_for_self"] = true
    original = @client.history(row, nil, @token).items.last
    assert_equal false, original.forwardable
    assert_equal [:me], @client.delete_message_scopes(row, original, @token)
    poll["options"].first["text"]["entities"] = [{ "type" => { "@type" => "textEntityTypeSpoiler" } }]
    assert_raises(Failure) { @client.delete_message(row, original, :me, @token) }
    [target["content"], { "@type" => "messageChatAddMembers" }, { "@type" => "messageVideoChatEnded" }].each do |content|
      target["content"] = content
      hidden = @client.history(row, nil, @token).items.last
      refute hidden.forward_revision
      assert_equal :unsupported, assert_raises(Failure) { @client.delete_message(row, hidden, :me, @token) }.reason
    end
    refute_includes @api.methods_called, "deleteMessages"
  end

  def test_delete_never_retries_uncertain_requests_or_reports_them_as_success
    row = chat
    original = @client.history(row, nil, @token).items.last
    @api.properties["can_be_deleted_only_for_self"] = true
    [Failure.new(:offline), Failure.new(:timeout), { "@type" => "message" }, EltenAPI::Tasks::Cancelled.new].each do |result|
      @api.delete_result = result
      @api.requests.clear
      assert_equal :uncertain, assert_raises(Failure) { @client.delete_message(row, original, :me, @token) }.reason
      assert_equal 1, @api.methods_called.count("deleteMessages")
    end
    @api.delete_result = Failure.new(:denied)
    assert_equal :denied, assert_raises(Failure) { @client.delete_message(row, original, :me, @token) }.reason
  end

  def test_edit_only_current_own_plain_text_after_server_check
    target = @api.messages[2].first
    target["is_outgoing"] = true
    row = chat
    message = @client.history(row, nil, @token).items.last
    assert message.actions.editable
    assert_equal :readonly, assert_raises(Failure) { @client.edit_message(row, message, "Poprawka", @token) }.reason
    @api.properties["can_be_edited"] = true
    @client.edit_message(row, message, "Poprawka", @token)
    updated = @client.history(row, nil, @token).items.last
    assert_equal "Poprawka", updated.text
    assert updated.actions.edited
    assert_equal :unavailable, assert_raises(Failure) { @client.edit_message(row, message, "Stary tekst", @token) }.reason
    target["content"]["text"]["entities"] = [{ "type" => { "@type" => "textEntityTypeBold" } }]
    refute @client.history(row, nil, @token).items.last.actions.editable
    assert_equal 1, @api.methods_called.count("editMessageText")
    refute_includes @log.report, "Poprawka"
  end

  def test_emoji_matches_only_available_free_reactions_and_removes_own
    row = chat
    message = @client.history(row, nil, @token).items.last
    type = { "@type" => "reactionTypeEmoji", "emoji" => "❤" }
    choice = { "type" => type, "needs_premium" => true }
    @api.available = { "@type" => "availableReactions", "top_reactions" => [choice] }
    assert_empty @client.available_reactions(row, message, @token)
    assert_equal :unsupported, assert_raises(Failure) { @client.react(row, message, "❤️", @token) }.reason
    choice["needs_premium"] = false
    @api.available["popular_reactions"] = [choice, { "type" => { "@type" => "reactionTypePaid" } }]
    assert_equal ["❤️"], @client.available_reactions(row, message, @token)
    @client.react(row, message, "❤️", @token)
    assert_equal "addMessageReaction", @api.methods_called.last
    assert_equal type, @api.requests.last["reaction_type"]
    assert_equal 63, @api.requests.last["message_id"]
    assert_raises(Failure) { @client.react(row, message, "", @token) }
    target = @api.messages[2].first
    target["interaction_info"] = { "reactions" => { "reactions" => [{ "is_chosen" => true, "type" => type }] } }
    current = @client.history(row, nil, @token).items.last
    assert_equal "❤", current.actions.reaction
    @client.react(row, current, "", @token)
    assert_equal "removeMessageReaction", @api.methods_called.last
    target["can_be_saved"] = false
    assert_raises(Failure) { @client.react(row, current, "❤️", @token) }
    assert_equal 1, @api.methods_called.count("addMessageReaction")
  end

  def test_reaction_picker_preserves_free_service_choices_and_rechecks_before_sending
    row = chat
    message = @client.history(row, nil, @token).items.last
    top = ["🔥", "👎", "🫶", "🔥", "bad", "👍👎", "🧑‍💻"].map do |emoji|
      { "type" => { "@type" => "reactionTypeEmoji", "emoji" => emoji } }
    end
    top << { "type" => { "@type" => "reactionTypeEmoji", "emoji" => "👍" }, "needs_premium" => true }
    top << { "type" => { "@type" => "reactionTypeCustomEmoji", "custom_emoji_id" => 1 } }
    @api.available = { "@type" => "availableReactions", "top_reactions" => top }
    assert_equal %w[🔥 👎 🫶 🧑‍💻], @client.available_reactions(row, message, @token)
    @client.react(row, message, "🔥", @token)
    assert_equal "🔥", @api.requests.last.dig("reaction_type", "emoji")
    @api.available["top_reactions"] = []
    assert_raises(Failure) { @client.react(row, message, "🔥", @token) }
    assert_equal 1, @api.methods_called.count("addMessageReaction")
  end

  def test_reaction_details_preserve_counts_and_support_own_choice_and_missing_names
    type = { "@type" => "reactionTypeEmoji", "emoji" => "❤" }
    me, friend, other = (1..3).map { |id| { "@type" => "messageSenderUser", "user_id" => id } }
    reaction = { "type" => type, "total_count" => 5, "is_chosen" => true, "used_sender_id" => me,
      "recent_sender_ids" => [me, friend] }
    state = { "reactions" => [reaction], "can_get_added_reactions" => true }
    add_group
    @api.messages[-5].first["interaction_info"] = { "reactions" => state }
    group = snapshot.chats.last
    item = @client.history(group, nil, @token).items.last
    assert_equal [Reaction.new("❤️", "", true, 1), Reaction.new("❤️", "Łukasz", false, 1),
      Reaction.new("❤️", "", false, 3)], item.actions.reactions
    refute_includes @api.methods_called, "getMessageAddedReactions"
    @api.users[3] = { "id" => 3, "first_name" => "Łukasz" }
    entry = { "type" => type, "sender_id" => friend, "is_outgoing" => false }
    @api.added = {
      "" => { "reactions" => [entry, entry.merge("sender_id" => me, "is_outgoing" => true)], "next_offset" => "more" },
      "more" => { "reactions" => [entry, entry.merge("sender_id" => other)], "next_offset" => "more" }
    }
    rows = @client.message_reactions(group, item, @token)
    assert_equal 5, rows.sum(&:count)
    assert_equal 1, rows.count(&:mine)
    assert_equal 2, rows.count { |row| row.name == "Łukasz" }
    assert_equal 2, rows.last.count
    assert_equal 2, @api.methods_called.count("getMessageAddedReactions")
    @api.added = { "" => Failure.new(:denied) }
    assert_equal item.actions.reactions, @client.message_reactions(group, item, @token)
    state["can_get_added_reactions"] = false
    assert_equal item.actions.reactions, @client.message_reactions(group, item, @token)
    state["are_tags"] = true
    assert_empty @client.message_reactions(group, item, @token)
    assert_equal 3, @api.methods_called.count("getMessageAddedReactions")
  end

  def test_notifications_use_only_permitted_visible_message_preview
    settings = @private["notification_settings"]
    hub = Hub.new(Host.new)
    item = @client.history(chat, nil, @token).items.last
    assert_nil chat.preview_text
    assert_equal "private", chat.notice_kind
    assert_equal "Nieprzeczytane wiadomości. 2.", hub.message_announcement(chat, item)
    @private["unread_count"] = 1
    @api.change(2)
    assert_equal "Nowa wiadomość.", hub.message_announcement(chat, item)
    settings["use_default_show_preview"] = true
    @api.show_preview = true
    @api.change(2)
    assert_equal "Dzień dobry", chat.preview_text
    assert_includes hub.message_announcement(chat, item), "Dzień dobry"
    assert_equal "Nowa wiadomość.", hub.message_announcement(chat, item.with(id: "different"))
    @private["last_message"]["content"]["text"]["entities"] = [{ "type" => { "@type" => "textEntityTypeSpoiler" } }]
    @api.change(2)
    assert_equal "Wiadomość z ukrytą treścią.", chat.preview_text
    assert_equal "private", chat.notice_kind
    refute_includes hub.message_announcement(chat, item), "Dzień dobry"
    @private["last_message"]["content"] = { "@type" => "messagePhoto" }
    @api.change(2)
    assert_equal "Zdjęcie", chat.preview_text
    assert_equal "media", chat.notice_kind
    @private["last_message"]["is_outgoing"] = true
    @api.change(2)
    assert_nil chat.preview_text
    assert_nil chat.notice_kind
    assert_nil chat.preview
  end

  def test_group_call_details_distinguish_conferences_from_video_chats
    group = add_group
    group["notification_settings"]["show_preview"] = true
    group["video_chat"] = { "@type" => "videoChat", "group_call_id" => 16, "has_participants" => true }
    group["last_message"]["content"] = { "@type" => "messageVideoChatStarted", "group_call_id" => 16 }
    row = snapshot.chats.last
    assert_match(/bez szyfrowania od końca/, @client.group_call_info(row))
    assert_match(/bez szyfrowania od końca/, row.preview_text)
    assert_nil @client.group_call_info(row.with(account: Account.new("telegram", "999", "")))
    assert_nil @client.group_call_info(snapshot.chats.first)
    info = @client.message_info(row, "63", @token)
    assert_match(/bez szyfrowania od końca/, info.group_call_info)
    group["video_chat"]["group_call_id"] = 0
    @api.change(-5)
    assert_nil @client.group_call_info(row)
    assert_nil @client.group_call_info(snapshot.chats.last)
    @private["last_message"]["content"] = { "@type" => "messageGroupCall", "is_video" => false,
      "is_active" => false, "was_missed" => true, "unique_id" => "11235813" }
    @api.change(2)
    conference = snapshot.chats.first
    details = @client.message_info(conference, "63", @token)
    assert_match(/Konferencja głosowa z szyfrowaniem/, details.group_call_info)
    assert_match(/Nieodebrana/, details.group_call_info)
    refute_includes details.group_call_info, "11235813"
    assert_equal details.group_call_info, @client.group_call_info(conference)
    assert_nil conference.preview_text
    refute @api.methods_called.any? { |name| name.start_with?("join") }
  end

  def test_video_chat_event_history_does_not_expose_other_participants
    row = chat
    { "messageVideoChatScheduled" => /Zaplanowano/, "messageVideoChatEnded" => /1:03/,
      "messageInviteVideoChatParticipants" => /Zaproszenie/, "messageGroupCall" => /W trakcie/ }.each do |type, pattern|
      @private["last_message"]["content"] = { "@type" => type, "duration" => 63, "user_ids" => [345678],
        "start_date" => 1_800_000_000, "is_active" => true, "is_video" => true }
      event = @client.history(row, nil, @token).items.last
      assert_match pattern, event.text
      refute_includes event.text, "345678"
    end
  end

  def test_group_creation_rechecks_admin_rights_and_does_not_replace_a_join
    rights = { "can_manage_video_chats" => true }
    @api.groups[11] = { "@type" => "supergroup", "id" => 11, "is_channel" => false,
      "status" => { "@type" => "chatMemberStatusAdministrator", "rights" => rights } }
    group = add_chat(-11, "Radio", "@type" => "chatTypeSupergroup", "supergroup_id" => 11, "is_channel" => false)
    group["video_chat"] = { "@type" => "videoChat", "group_call_id" => 0, "has_participants" => false }
    def @api.live_group_audio? = true
    def @api.live_group_create? = true
    def @api.start_live(ticket, peer, invitation, token, group_call_id:, channel:) = [peer, group_call_id, channel]
    row = snapshot.chats.last
    assert @client.call_target?(row, nil)
    assert_equal [-11, :create, false], @client.start_live("a" * 32, row, nil, @token)
    rights["is_anonymous"] = true
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    rights.delete("is_anonymous")
    rights["can_manage_video_chats"] = false
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    rights["can_manage_video_chats"] = true
    group["video_chat"]["group_call_id"] = 17
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    group["video_chat"]["has_participants"] = true
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    @api.change(-11)
    assert_equal 17, snapshot.chats.last.group_call_ref
  end

  def test_group_channel_join_is_readonly_and_requires_explicit_capability_and_membership
    member = { "@type" => "chatMemberStatusMember" }
    @api.groups[11] = { "@type" => "supergroup", "id" => 11, "is_channel" => true, "status" => member }
    channel = add_chat(-11, "Radio", "@type" => "chatTypeSupergroup", "supergroup_id" => 11, "is_channel" => true)
    channel["video_chat"] = { "@type" => "videoChat", "group_call_id" => 16, "has_participants" => true }
    def @api.live_group_audio? = true
    assert_equal ["2"], snapshot.chats.map(&:id)
    def @api.live_group_channel? = true
    def @api.start_live(ticket, peer, invitation, token, group_call_id:, channel:) = [peer, group_call_id, channel]
    @api.change(-11)
    row = snapshot.chats.last
    assert_equal "-11", row.id
    assert row.readonly
    assert row.notice_silent
    assert_nil row.preview_text
    assert @client.call_target?(row, nil)
    assert_equal [-11, 16, true], @client.start_live("a" * 32, row, nil, @token)
    assert_raises(Failure) { @client.send_text(row, "message", @token) }
    member["@type"] = "chatMemberStatusLeft"
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    @api.change(-11)
    assert_equal ["2"], snapshot.chats.map(&:id)
    member["@type"] = "chatMemberStatusMember"
    channel["video_chat"]["has_participants"] = false
    @api.change(-11)
    assert_equal ["2"], snapshot.chats.map(&:id)
    @api.group_calls[16] = active_video_chat(16)
    @api.change(-11)
    row = snapshot.chats.last
    assert row.readonly
    assert_equal [-11, 16, true], @client.start_live("a" * 32, row, nil, @token)
    @api.group_calls[16]["is_rtmp_stream"] = true
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    @api.change(-11)
    assert_equal ["2"], snapshot.chats.map(&:id)
  end

  def test_empty_active_video_chat_can_be_rejoined_but_never_recreated
    group = add_group
    video = group["video_chat"] = { "@type" => "videoChat", "group_call_id" => 16, "has_participants" => false }
    @api.group_calls[16] = active_video_chat(16)
    def @api.live_group_audio? = true
    def @api.live_group_create? = true
    def @api.start_live(ticket, peer, invitation, token, group_call_id:, channel:) = [peer, group_call_id, channel]
    row = snapshot.chats.last
    assert_equal 16, row.group_call_ref
    assert @client.call_target?(row, nil)
    assert_equal [-5, 16, false], @client.start_live("a" * 32, row, nil, @token)
    refute @client.call_target?(row.with(account: Account.new("telegram", "999", "")), nil)
    [{ "@type" => "messageSenderUser", "user_id" => 999 }, { "@type" => "messageSenderChat", "chat_id" => -5 }].each do |sender|
      video["default_participant_id"] = sender
      assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    end
    video["default_participant_id"] = { "@type" => "messageSenderUser", "user_id" => 1 }
    [{ "scheduled_start_date" => 1_800_000_000 }, { "is_active" => false }, { "is_video_chat" => false },
      { "is_live_story" => true }, { "is_rtmp_stream" => true }, { "id" => 17 }, { "is_joined" => true },
      { "need_rejoin" => true }, { "is_live_story" => nil }].each do |change|
      @api.group_calls[16] = active_video_chat(16).merge(change)
      assert_raises(Failure, change.inspect) { @client.start_live("a" * 32, row, nil, @token) }
    end
    @api.change(-5)
    assert_nil snapshot.chats.last.group_call_ref
  end

  def test_failed_empty_room_lookup_keeps_group_messages_available
    group = add_group
    group["video_chat"] = { "@type" => "videoChat", "group_call_id" => 16, "has_participants" => false }
    def @api.live_group_audio? = true
    [Failure.new(:timeout), Failure.new(:rejected), { "@type" => "error" }].each do |error|
      @api.group_calls[16] = error
      @api.change(-5)
      row = snapshot.chats.last
      assert_equal "-5", row.id
      assert_nil row.group_call_ref
      assert_equal "Dzień dobry", @client.history(row, nil, @token).items.last.text
    end
    @api.group_calls[16] = Failure.new(:expired)
    @api.change(-5)
    assert_equal :expired, assert_raises(Failure) { snapshot }.reason
  end

  def test_group_audio_requires_a_current_active_chat_and_personal_identity
    group = add_group
    video = group["video_chat"] = { "@type" => "videoChat", "group_call_id" => 16, "has_participants" => true }
    row = snapshot.chats.last
    refute @client.call_target?(row, nil)
    def @api.live_group_audio? = true
    def @api.start_live(ticket, peer, invitation, token, group_call_id:, channel:) = [peer, group_call_id, invitation, channel]
    assert @client.call_target?(row, nil)
    refute @client.call_target?(row.with(group_call_ref: 17), nil)
    assert_equal [-5, 16, nil, false], @client.start_live("a" * 32, row, nil, @token)
    video["group_call_id"] = 17
    assert_raises(Failure) { @client.start_live("a" * 32, row, nil, @token) }
    @api.change(-5)
    refute @client.call_target?(row, nil)
    assert @client.call_target?(snapshot.chats.last, nil)
    video["default_participant_id"] = { "@type" => "messageSenderChat", "chat_id" => -5 }
    @api.change(-5)
    refute @client.call_target?(snapshot.chats.last, nil)
    video.delete("default_participant_id")
    video["has_participants"] = false
    @api.change(-5)
    refute @client.call_target?(snapshot.chats.last, nil)
  end

  def test_notice_categories_require_a_visible_incoming_message_and_preview_id
    group = add_group
    group["notification_settings"]["show_preview"] = true
    last = group["last_message"]
    {
      "messageText" => "group", "messageVoiceNote" => "voice", "messageVideoNote" => "media",
      "messagePhoto" => "media", "messageVideo" => "media", "messageAudio" => "media",
      "messageDocument" => "file", "messageSticker" => "sticker", "messagePoll" => "poll",
      "messageLocation" => "location", "messageChecklistTasksAdded" => "checklist",
      "messagePinMessage" => "pin", "messageChatAddMembers" => "group_event",
      "messageChatDeleteMember" => "group_event", "messageForumTopicCreated" => "topic",
      "messageVideoChatScheduled" => "video_chat", "messageInviteVideoChatParticipants" => "video_chat"
    }.each do |type, kind|
      last["content"] = { "@type" => type, "member_user_ids" => [7] }
      @api.change(-5)
      current = snapshot.chats.last
      assert_equal "63", current.preview, type
      assert_equal kind, current.notice_kind, type
      refute current.notice_silent, type
      refute_includes current.preview_text.to_s, "nieobsługiwany", type unless type == "messageText"
    end
    last["content"] = { "@type" => "messageChatAddMembers", "member_user_ids" => [1, 2] }
    @api.change(-5)
    assert_equal "invite", snapshot.chats.last.notice_kind
    last["can_be_saved"] = false
    @api.change(-5)
    refute snapshot.chats.last.preview
    refute snapshot.chats.last.notice_kind
    refute snapshot.chats.last.preview_text
    @private["notification_settings"]["show_preview"] = true
    @private["last_message"]["content"] = { "@type" => "messageContactRegistered" }
    @api.change(2)
    assert_equal "contact", chat.notice_kind
    @client.read(chat, chat.preview, @token)
    assert_equal 0, chat.unread
  end

  def test_notice_replies_require_a_known_own_target_in_the_same_chat_without_extra_requests
    add_group
    @api.messages[2].last["is_outgoing"] = true
    @private["notification_settings"]["show_preview"] = true
    last = @private["last_message"]
    last["reply_to"] = { "@type" => "messageReplyToMessage", "chat_id" => 2, "message_id" => 62 }
    assert_equal "private", chat.notice_kind
    @client.history(chat, nil, @token)
    last["contains_unread_mention"] = true
    @api.change(2)
    assert_equal "reply", chat.notice_kind
    last["reply_to"]["chat_id"] = -5
    @api.change(2)
    assert_equal "mention", chat.notice_kind
    last["contains_unread_mention"] = false
    @api.change(2)
    assert_equal "private", chat.notice_kind
    @api.chats[-5]["notification_settings"]["show_preview"] = true
    @api.chats[-5]["last_message"]["reply_to"] = last["reply_to"]
    @api.change(-5)
    assert_equal "group", snapshot.chats.last.notice_kind
    assert_equal 1, @api.methods_called.count("getChatHistory")
    refute_includes @api.methods_called, "getMessage"
  end

  def test_network_notification_settings_override_content_and_scope
    group = add_group
    settings = group["notification_settings"]
    settings.merge!("use_default_sound" => true, "use_default_disable_pinned_message_notifications" => true,
      "use_default_disable_mention_notifications" => true)
    @api.scope.merge!("sound_id" => "0", "disable_pinned_message_notifications" => true,
      "disable_mention_notifications" => true)
    last = group["last_message"]
    last["content"] = { "@type" => "messageVoiceNote", "caption" => { "text" => "Szczegóły" } }
    current = snapshot.chats.last
    assert current.notice_silent
    assert_equal "group", current.notice_kind
    assert_nil current.preview_text
    assert_equal 1, @api.methods_called.count("getScopeNotificationSettings")
    settings.merge!("use_default_sound" => false, "show_preview" => true)
    last["contains_unread_mention"] = true
    @api.change(-5)
    current = snapshot.chats.last
    refute current.notice_silent
    assert_equal "group", current.notice_kind
    assert_equal "Szczegóły", current.preview_text
    last["content"] = { "@type" => "messagePinMessage" }
    @api.change(-5)
    assert_equal "group", snapshot.chats.last.notice_kind
    settings.merge!("use_default_disable_pinned_message_notifications" => false, "sound_id" => 0)
    @api.change(-5)
    assert_equal "pin", snapshot.chats.last.notice_kind
    assert snapshot.chats.last.notice_silent
  end

  def test_per_message_restrictions_spoilers_and_call_history_never_leak
    @private["notification_settings"]["show_preview"] = true
    last = @private["last_message"]
    last["content"] = { "@type" => "messagePhoto", "caption" => { "text" => "Prywatne" }, "has_spoiler" => true }
    assert_equal "private", chat.notice_kind
    refute_includes chat.preview_text, "Prywatne"
    last["content"]["has_spoiler"] = false
    @api.limits[[2, 63]] = { silent: true, hidden: true }
    @api.change(2)
    assert chat.notice_silent
    assert_nil chat.preview_text
    assert_equal "private", chat.notice_kind
    @api.limits.clear
    last["content"] = { "@type" => "messageCall" }
    @api.change(2)
    assert_equal "silent", chat.notice_kind
    assert chat.notice_silent
    assert_nil chat.preview_text
    refute_includes @log.report, "Prywatne"
  end

  def test_message_keeps_line_breaks_and_tabs_but_drops_control_sequences
    @private["last_message"]["content"]["text"]["text"] = "Ł\tA\r\n\u202E\u0000B\u2069"
    assert_equal "Ł\tA\r\nB", @client.history(chat, nil, @token).items.last.text
  end

  def test_reaction_tags_are_private_and_nonstandard_types_are_described_without_ids
    own = { "type" => { "@type" => "reactionTypeEmoji", "emoji" => "👍" }, "total_count" => 1, "is_chosen" => true }
    paid = { "type" => { "@type" => "reactionTypePaid" }, "total_count" => 2 }
    custom = { "type" => { "@type" => "reactionTypeCustomEmoji", "custom_emoji_id" => "987654321" }, "total_count" => 1 }
    state = { "reactions" => [own, paid, custom], "are_tags" => true }
    @api.messages[2].first["interaction_info"] = { "reactions" => state }
    row = chat
    item = @client.history(row, nil, @token).items.last
    assert_nil item.actions.reaction
    refute item.actions.reactable
    assert_empty Reactions.entries(item.actions)
    state["are_tags"] = false
    assert_raises(Failure) { @client.message_reactions(row, item.with(mine: true), @token) }
    rows = @client.message_reactions(row, item, @token)
    assert_equal ["👍", :paid, :custom], rows.map(&:emoji)
    assert_equal [1, 2, 1], rows.map(&:count)
    refute_includes rows.inspect, "987654321"
  end

  def test_other_people_reacting_does_not_invalidate_the_picker_but_my_own_reaction_does
    row = chat
    item = @client.history(row, nil, @token).items.last
    type = { "@type" => "reactionTypeEmoji", "emoji" => "👍" }
    @api.available = { "@type" => "availableReactions", "top_reactions" => [{ "type" => type }] }
    detail = { "total_count" => 1, "type" => type, "is_chosen" => false }
    @api.messages[2].first["interaction_info"] = { "reactions" => { "reactions" => [detail] } }
    assert_equal ["👍"], @client.available_reactions(row, item, @token)
    detail["is_chosen"] = true
    assert_raises(Failure) { @client.react(row, item, "", @token) }
    refute_includes @api.methods_called, "removeMessageReaction"
  end

  def test_live_reaction_is_delivered_once_without_history_own_echoes_or_protected_messages
    @private["notification_settings"]["show_preview"] = true
    @api.messages[2].last["is_outgoing"] = true
    @api.reacted(2, 62, 2, "👍")
    first = snapshot
    assert_empty first.reaction_events
    @api.reacted(2, 62, 2, "❤")
    expected = ReactionEvent.new(first.chats.first.key, "62", "Łukasz", "❤️", "Dzień dobry", true)
    assert_equal [expected], snapshot.reaction_events
    assert_empty snapshot.reaction_events
    @api.reacted(2, 62, 1, "👍")
    assert_empty snapshot.reaction_events
    @api.reaction_settings = { "message_reaction_source" => { "@type" => "reactionNotificationSourceContacts" } }
    @api.reacted(2, 62, 2, "👍")
    assert_empty snapshot.reaction_events
    @api.users[2]["is_contact"] = true
    @private["notification_settings"]["show_preview"] = false
    @api.reacted(2, 62, 2, "🙏")
    assert_equal [expected.with(emoji: "🙏", text: nil)], snapshot.reaction_events
    @api.reaction_settings["show_preview"] = false
    @api.reacted(2, 62, 2, "❤")
    assert_empty snapshot.reaction_events
    @api.reaction_settings = { "sound_id" => "0", "show_preview" => true }
    @api.reacted(2, 62, 2, "❤")
    assert_empty snapshot.reaction_events
    @api.reaction_settings = nil
    @api.messages[2].last["can_be_saved"] = false
    @api.reacted(2, 62, 2, "🤣")
    assert_empty snapshot.reaction_events
    refute_includes @log.report, "Dzień dobry"
  end

  def test_copy_and_forward_recheck_per_message_rights
    row = chat
    assert_raises(Failure) { @client.copyable_message(row, "63", @token, forwarding: false) }
    @api.properties["can_be_copied"] = true
    assert_equal "Dzień dobry", @client.copyable_message(row, "63", @token, forwarding: false).text
    assert_raises(Failure) { @client.copyable_message(row, "63", @token, forwarding: true) }
    @api.properties["can_be_forwarded"] = true
    assert_equal "63", @client.copyable_message(row, "63", @token, forwarding: true).id
    @api.properties["has_protected_content_by_other_user"] = true
    assert_raises(Failure) { @client.copyable_message(row, "63", @token, forwarding: true) }
  end

  def forward_fixture
    add_group
    @api.properties.merge!("can_be_forwarded" => true, "can_be_copied" => false)
    source, destination = snapshot.chats
    [source, @client.history(source, nil, @token).items, destination]
  end

  def test_forward_uses_one_native_batch_preserves_author_and_caption_and_refreshes_only_destination
    @private["permissions"]["can_send_basic_messages"] = false
    source, items, destination = forward_fixture
    assert source.readonly
    @api.chats[-5]["default_disable_notification"] = true
    @api.requests.clear
    assert_equal %w[62 63], @client.forward_messages(source, items, destination, @token)
    assert_equal %w[getChat getMessages getMessageProperties getMessageProperties getChat forwardMessages], @api.methods_called
    assert_equal({ "@type" => "forwardMessages", "chat_id" => -5, "from_chat_id" => 2, "message_ids" => [62, 63],
      "send_copy" => false, "remove_caption" => false,
      "options" => { "@type" => "messageSendOptions", "disable_notification" => true } }, @api.requests.last)
    @api.requests.clear
    assert_same source, snapshot.chats.first
    assert_equal [-5], @api.requests.filter_map { |query| query["chat_id"] }
    refute_includes @log.report, "Dzień dobry"
  end

  def test_forward_limits_order_account_and_cancellation_before_access
    source, items, destination = forward_fixture
    @api.requests.clear
    [[], [nil], items.reverse, [items.first] * 2, [items.first.with(id: "0")],
      [items.first.with(id: (Telegram::MAX_ID + 1).to_s)], [items.first] * 101].each do |bad|
      assert_equal :format, assert_raises(Failure) { @client.forward_messages(source, bad, destination, @token) }.reason
    end
    other = destination.with(account: destination.account.with(id: "100"))
    assert_raises(Failure) { @client.forward_messages(source, items, other, @token) }
    @token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.forward_messages(source, items, destination, @token) }
    assert_empty @api.requests
  end

  def test_forward_exact_limit_across_history_pages
    @api.messages[2] = 100.downto(1).map { |id| item(2, id) }
    @private["last_message"] = @api.messages[2].first
    source, recent, destination = forward_fixture
    older = @client.history(source, recent.first.id, @token).items
    items = older + recent
    assert_equal 100, items.size
    assert_equal items.map(&:id), @client.forward_messages(source, items, destination, @token)
    assert_equal 1, @api.methods_called.count("forwardMessages")
    assert_equal 100, @api.methods_called.count("getMessageProperties")
  end

  def test_forward_rechecks_each_source_and_the_target_before_sending
    source, items, destination = forward_fixture
    @api.blocked_id = 63
    assert_equal :denied, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    @api.blocked_id = nil
    @api.properties["has_protected_content_by_current_user"] = true
    assert_equal :denied, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    @api.properties.clear
    assert_equal :denied, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    @api.properties["can_be_forwarded"] = true
    @api.chats[-5]["permissions"]["can_send_basic_messages"] = false
    assert_equal :readonly, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    @api.chats[-5]["permissions"]["can_send_basic_messages"] = true
    @api.chats[-5]["type"] = { "@type" => "chatTypeSecret" }
    assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }
    @api.messages[2].shift
    assert_equal :unavailable, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    assert_empty @api.methods_called.grep(/^(forward|send)/)
  end

  def test_forward_rejects_an_edited_hidden_link_and_content_from_a_different_chat
    link = { "type" => { "@type" => "textEntityTypeTextUrl", "url" => "https://example.test/a" } }
    @api.messages[2].first["content"]["text"]["entities"] = [link]
    source, items, destination = forward_fixture
    assert_equal :unavailable, assert_raises(Failure) { @client.forward_messages(destination, items, source, @token) }.reason
    link["type"]["url"] = "https://example.test/b"
    assert_equal :unavailable, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    link["type"] = { "@type" => "textEntityTypeSpoiler" }
    hidden = @client.history(source, nil, @token).items
    assert_equal false, hidden.last.forwardable
    assert_equal :unsupported, assert_raises(Failure) { @client.forward_messages(source, hidden, destination, @token) }.reason
    refute_includes @api.methods_called, "forwardMessages"
  end

  def test_forward_document_without_download_and_reject_a_replacement_with_the_same_name
    file = { "@type" => "file", "id" => 36, "size" => 712 }
    @api.messages[2].first["content"] = { "@type" => "messageDocument", "caption" => { "text" => "Plan" },
      "document" => { "file_name" => "Plan.pdf", "document" => file } }
    source, items, destination = forward_fixture
    @api.chats[-5]["permissions"]["can_send_documents"] = false
    assert_equal :readonly, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    @api.chats[-5]["permissions"]["can_send_documents"] = true
    file["local"] = { "is_downloading_completed" => true }
    assert_equal %w[62 63], @client.forward_messages(source, items, destination, @token)
    file["id"] = 37
    assert_equal :unavailable, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    assert_equal 1, @api.methods_called.count("forwardMessages")
    refute_includes @api.methods_called, "downloadFile"
  end

  def test_forward_maps_partial_results_by_source_position_and_handles_saved_messages
    source, items, destination = forward_fixture
    sent = @api.sent.merge("chat_id" => -5, "sending_state" => { "@type" => "messageSendingStatePending" })
    failed = sent.merge("id" => 72, "sending_state" => { "@type" => "messageSendingStateFailed" })
    @api.forward_result = { "@type" => "messages", "messages" => [nil, sent] }
    assert_equal ["63"], @client.forward_messages(source, items, destination, @token)
    assert_equal :partial, @log.entries.last.result
    @api.forward_result["messages"] = [sent, failed]
    assert_equal ["62"], @client.forward_messages(source, items, destination, @token)
    @api.forward_result["messages"] = [nil, failed]
    assert_equal :rejected, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    @api.users[1] = @api.users[2].merge("id" => 1)
    add_chat(1, "Saved", "@type" => "chatTypePrivate", "user_id" => 1)
    @api.change(1)
    @api.forward_result["messages"] = [sent.merge("chat_id" => 1, "is_outgoing" => false,
      "forward_info" => { "@type" => "messageForwardInfo" })]
    assert_equal ["62"], @client.forward_messages(source, items.first(1), snapshot.chats.last, @token)
  end

  def test_forward_never_retries_an_unknown_result
    source, items, destination = forward_fixture
    sent = @api.sent.merge("chat_id" => -5)
    invalid = [[], [sent], [sent, sent], [nil, "invalid"], [nil, sent.merge("id" => 0)],
      [nil, sent.merge("chat_id" => 2)], [nil, sent.merge("is_outgoing" => false)],
      [nil, sent.merge("sending_state" => { "@type" => "other" })]]
    results = invalid.map { |rows| { "@type" => "messages", "messages" => rows } }
    results.concat([{ "@type" => "ok" }, Failure.new(:timeout), Failure.new(:offline)])
    results.each do |result|
      @api.forward_result = result
      assert_equal :uncertain, assert_raises(Failure) { @client.forward_messages(source, items, destination, @token) }.reason
    end
    assert_equal results.size, @api.methods_called.count("forwardMessages")
    refute_includes @api.methods_called, "sendMessage"
    %w[format timeout offline].each do |reason|
      assert_includes @log.report, "result=uncertain point=forward_result reason=#{reason} phase=response handled=true retry=false"
    end
  end

  def test_selection_and_cancelled_tasks_do_not_access_service
    assert_empty @client.snapshot(["whatsapp"], 10, @token).chats
    @token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { snapshot }
    assert_empty @api.requests
    @client.close
    assert @api.closed
  end

  def test_cached_data_is_invalidated_only_for_changed_chat
    add_group
    first = snapshot
    assert_same first, snapshot
    assert_equal 2, @api.drains
    assert_equal %w[getChats getChat getChat], @api.methods_called
    @api.requests.clear
    @api.chats[-5]["title"] = "Friends"
    @api.change(-5)
    second = snapshot
    assert_same first.chats.first, second.chats.first
    assert_equal "Friends", second.chats.last.title
    assert_equal %w[getChats getChat], @api.methods_called
    assert_equal(-5, @api.requests.last["chat_id"])
  end

  def older_private_chat(id)
    @api.users[id] = @api.users[2].merge("id" => id)
    row = add_chat(id, "Kontakt", "@type" => "chatTypePrivate", "user_id" => id)
    row["chat_lists"] = [Telegram::MAIN_LIST]
    row["positions"] = [{ "list" => Telegram::MAIN_LIST, "order" => "123", "is_pinned" => false }]
    row
  end

  def active_snapshot(id)
    @client.snapshot(["telegram"], 1, @token, active: ["telegram", "1", id.to_s])
  end

  def test_direct_active_snapshot_keeps_page_and_only_adds_verified_private_chat
    (3..6).each { |id| older_private_chat(id) }
    ordinary = snapshot(1)
    page = active_snapshot(6)
    assert_equal %w[2 6], page.chats.map(&:id)
    assert_same ordinary.chats.first, page.chats.first
    assert page.more
    assert_nil page.chats.last.preview_text
    assert_equal 1, @api.requests.count { |request| request["chat_id"] == 6 }
    assert_same page, active_snapshot(6)
    assert_equal %w[2 5], active_snapshot(5).chats.map(&:id)
    assert_equal ["2"], active_snapshot(2).chats.map(&:id)
    assert_equal ["2"], snapshot(1).chats.map(&:id)
    refute @api.methods_called.intersect?(%w[sendMessage viewMessages getChatHistory])
  end

  def test_active_lookahead_is_not_itself_a_reason_to_show_more
    older_private_chat(3)
    page = active_snapshot(3)
    assert_equal %w[2 3], page.chats.map(&:id)
    refute page.more
    assert snapshot(1).more
    older_private_chat(4)
    @api.change(4)
    assert active_snapshot(3).more
    assert active_snapshot(4).more
  end

  def test_a_verified_chat_beyond_200_does_not_evict_any_regular_chat
    (3..205).each { |id| older_private_chat(id) }
    ordinary = snapshot(Inbox::MAX_LIMIT)
    page = @client.snapshot(["telegram"], Inbox::MAX_LIMIT, @token, active: ["telegram", "1", "205"])
    assert_equal ordinary.chats, page.chats.first(Inbox::MAX_LIMIT)
    assert_equal 201, page.chats.size
    assert_equal "205", page.chats.last.id
    assert page.more
    assert_equal ordinary.chats, snapshot(Inbox::MAX_LIMIT).chats
  end

  def test_wrong_owner_or_invalid_active_id_never_queries_an_extra_chat
    page = snapshot(1)
    @api.requests.clear
    [["telegram", "2", "6"], ["telegram", "1", "6", "extra"], ["whatsapp", "1", "6"],
     ["telegram", "1"], ["telegram", "1", "-5"], ["telegram", "1", "06"],
     ["telegram", "1", "9007199254740992"], ["telegram", "1", 6], "telegram"].each do |key|
      assert_same page, @client.snapshot(["telegram"], 1, @token, active: key)
    end
    assert_empty @api.requests
    assert_equal 3, @log.report.scan("point=td_fallback td_step=active_key reason=format handled=true").size
    refute_includes @log.report, "9007199254740992"
  end

  def test_inaccessible_extra_chat_does_not_remove_other_chats_or_retry_a_missing_row
    (3..5).each { |id| older_private_chat(id) }
    def @api.request(query, token)
      if query["@type"] == "getChat" && [3, 5].include?(query["chat_id"])
        requests << query
        raise Communicator::Failure.new(query["chat_id"] == 3 ? :unavailable : :denied)
      end
      super
    end
    @api.chats.delete(5)
    missing = active_snapshot(3)
    assert_equal ["2"], missing.chats.map(&:id)
    assert missing.more
    assert_equal 1, @api.requests.count { |request| request["chat_id"] == 3 }
    assert_equal ["2"], active_snapshot(5).chats.map(&:id)
    assert_includes @log.report, "point=td_fallback td_step=preview reason=unavailable handled=true"
    assert_includes @log.report, "point=td_fallback td_step=active_preview reason=denied handled=true"
    refute_match(/Łukasz|chat_id|request_id/, @log.report)
  end

  def test_account_change_while_fetching_a_private_chat_discards_the_snapshot
    (3..5).each { |id| older_private_chat(id) }
    def @api.request(query, token)
      self.account_id = "8" if query["chat_id"] == 5
      super
    end
    assert_equal :expired, assert_raises(Failure) { active_snapshot(5) }.reason
  end

  def test_archiving_hiding_or_protecting_an_active_chat_invalidates_its_preview
    (3..5).each { |id| older_private_chat(id) }
    row = @api.chats.fetch(5)
    original = row.dup
    position = original["positions"].first
    archive = { "@type" => "chatListArchive" }
    assert_equal %w[2 5], active_snapshot(5).chats.map(&:id)
    [{ "chat_lists" => [] }, { "chat_lists" => [archive] }, { "chat_lists" => [Telegram::MAIN_LIST, archive] },
     { "positions" => [position.merge("list" => archive)] }, { "positions" => [] },
     { "positions" => [position.merge("order" => "0")] }, { "positions" => [position.merge("source" => {})] },
     { "type" => { "@type" => "chatTypePrivate", "user_id" => 3 } }, { "type" => { "@type" => "chatTypeBasicGroup" } },
     { "type" => { "@type" => "chatTypeSecret" } }, { "block_list" => {} },
     { "has_protected_content" => true }, { "message_auto_delete_time" => 6 }].each do |change|
      row.replace(original.merge(change))
      @api.change(5)
      assert_equal ["2"], active_snapshot(5).chats.map(&:id)
    end
    row.replace(original)
    @api.change(5)
    assert_equal %w[2 5], active_snapshot(5).chats.map(&:id)
  end

  def test_filter_before_limit_hides_private_bot_secret_channel_and_expiring_chats
    @api.users[3] = { "@type" => "user", "id" => 3, "type" => { "@type" => "userTypeBot" } }
    add_chat(3, "Bot", "@type" => "chatTypePrivate", "user_id" => 3)
    add_chat(-7, "Secret", "@type" => "chatTypeSecret")
    add_chat(-8, "Channel", "@type" => "chatTypeSupergroup", "is_channel" => true)
    add_chat(-9, "Protected", "@type" => "chatTypeBasicGroup")["has_protected_content"] = true
    add_chat(-10, "Expires", "@type" => "chatTypeBasicGroup")["message_auto_delete_time"] = 120
    add_group
    @api.groups[11] = { "@type" => "supergroup", "id" => 11, "is_channel" => false }
    add_chat(-11, "Book club", "@type" => "chatTypeSupergroup", "supergroup_id" => 11, "is_channel" => false)
    @api.groups[12] = { "@type" => "supergroup", "id" => 12, "is_direct_messages_group" => true }
    add_chat(-12, "Channel inbox", "@type" => "chatTypeSupergroup", "supergroup_id" => 12, "is_channel" => false)
    page = snapshot(2)
    assert page.more
    assert_equal ["2", "-5"], page.chats.map(&:id)
    assert_equal ["2", "-5", "-11"], snapshot.chats.map(&:id)
    refute snapshot.more
    assert_equal 2, @api.methods_called.count("getSupergroup")
  end

  def test_group_author_and_private_name_never_fall_back_to_identifiers
    group = add_group
    group["last_message"]["sender_id"]["user_id"] = 4
    @api.users[4] = { "@type" => "user", "id" => 4, "usernames" => { "active_usernames" => ["reader"] } }
    private_chat, group_chat = snapshot.chats
    assert_equal ["telegram", "1", "2"], private_chat.key
    refute private_chat.group
    assert_equal "Łukasz", private_chat.last_sender
    assert group_chat.group
    assert_equal "@reader", group_chat.last_sender
    @api.users[4]["first_name"] = "123456789"
    @api.users[4].delete("usernames")
    @api.change(-5)
    assert_empty snapshot.chats.last.last_sender
    assert_equal "63", private_chat.preview
  end

  def test_numeric_display_name_uses_peer_name_and_inspect_does_not_log_private_metadata
    @private["title"] = "123456789"
    current = chat
    assert_equal "Łukasz", current.title
    assert_equal current.title, current.last_sender
    assert_equal current.title, @client.history(current, nil, @token).items.first.sender
    refute_includes @client.inspect, current.title
    refute_includes @client.inspect, "Dzień dobry"
  end

  def test_history_is_chronological_without_overlapping_page_items
    incoming = @api.messages[2].first
    incoming["reply_to"] = { "@type" => "messageReplyToMessage", "chat_id" => 2, "message_id" => 62 }
    outgoing = @api.messages[2].last
    outgoing["is_outgoing"] = true
    outgoing["content"]["text"]["text"] = "Ok\u0000\u202e!"
    outgoing["reply_to"] = { "@type" => "messageReplyToMessage", "chat_id" => 3, "message_id" => 52 }
    page = @client.history(chat, nil, @token)
    assert_equal %w[62 63], page.items.map(&:id)
    assert_equal "Ok!", page.items.first.text
    assert_equal "62", page.items.last.reply_to
    assert_nil page.items.first.reply_to
    assert page.items.last.unread
    refute page.items.first.unread
    assert_equal "62", page.cursor
    @api.messages[2] << item(2, 60)
    older = @client.history(chat, page.cursor, @token)
    assert_equal ["60"], older.items.map(&:id)
    refute older.items.first.unread
    assert_nil @client.history(chat, older.cursor, @token).cursor
    refute_includes @api.methods_called, "viewMessages"
  end

  def test_protected_timed_and_ephemeral_content_is_not_exposed
    @api.messages[2].first["can_be_saved"] = false
    @api.messages[2].last["self_destruct_in"] = 1.0
    @api.messages[2].push(item(2, 61, "ephemeral_content" => {}), item(2, 60, "auto_delete_in" => 15.0),
      item(2, 59, "self_destruct_type" => { "@type" => "messageSelfDestructTypeImmediately" }),
      item(2, 58, "restriction_info" => {}))
    current = chat
    assert_nil current.preview
    assert_nil current.last_mine
    assert_empty @client.history(current, nil, @token).items
    assert_raises(Failure) { @client.message_info(current, "63", @token) }
    assert_raises(Failure) { @client.send_text(current, "Test", @token, reply_to: "62") }
    refute_includes @api.methods_called, "sendMessage"
  end

  def test_caption_and_hidden_text
    @api.messages[2].first["content"]["text"]["entities"] = [{ "type" => { "@type" => "textEntityTypeSpoiler" } }]
    @api.messages[2].last["content"] = { "@type" => "messagePhoto", "caption" => { "text" => "Caption" } }
    messages = @client.history(chat, nil, @token).items
    assert messages.first.attachment
    assert_equal "Caption", messages.first.text
    refute_includes messages.last.text, "Dzień dobry"
  end

  def test_sending_states_and_acknowledgements_are_not_guessed
    row = @private["last_message"]
    row["is_outgoing"] = true
    row["sending_state"] = { "@type" => "messageSendingStatePending" }
    current = chat
    assert_nil current.preview
    assert_equal "PENDING", current.last_status
    assert_equal "PENDING", @client.message_info(current, "63", @token).status
    refute_includes @api.methods_called, "getMessageProperties"
    row["sending_state"] = { "@type" => "messageSendingStateFailed", "can_retry" => true }
    assert_equal "FAIL_RETRIABLE", @client.message_info(current, "63", @token).status
    row.delete("sending_state")
    info = @client.message_info(current, "63", @token)
    assert_equal "SUCCESS", info.status
    assert_empty info.delivered
    assert_empty info.readers
    @private["last_read_outbox_message_id"] = 63
    assert_equal "READ", @client.message_info(current, "63", @token).status
    refute_includes @api.methods_called, "getMessageReadDate"
  end

  def test_private_receipts_require_rights_and_a_known_date
    @private["last_message"]["is_outgoing"] = true
    @api.properties["can_get_read_date"] = true
    @api.read_date = { "@type" => "messageReadDateUserPrivacyRestricted" }
    assert_empty @client.message_info(chat, "63", @token).readers
    @api.read_date = { "@type" => "messageReadDateRead", "read_date" => 1_700_000_100 }
    info = @client.message_info(chat, "63", @token)
    assert_equal "READ", info.status
    assert_equal ["Łukasz"], info.readers.map(&:name)
    assert_equal 1_700_000_100, info.readers.first.time.to_i
    assert_empty info.delivered
    refute_includes @api.methods_called, "getMessageViewers"
  end

  def test_optional_details_report_the_failed_query_without_blocking_a_chat
    def @api.request(query, *)
      raise Communicator::Failure.new(query["@type"] == "getUser" ? :unavailable : :denied)
    end
    def @api.live_group_audio? = true
    assert_empty @client.send(:receipts, @private, @private["last_message"], @token)
    assert_nil @client.send(:added_reactions, @private, @private["last_message"], @token)
    assert_nil @client.send(:user_for, 2001, @token)
    refute @client.send(:active_video_chat?, { "video_chat" => {} }, 12, @token)
    @client.send(:cleanup_media, 54, :download)
    report = @log.report
    %w[receipts reaction_senders group_call cleanup].each do |step|
      assert_includes report, "result=skipped point=td_fallback td_step=#{step} reason=denied handled=true"
    end
    assert_includes report, "point=td_fallback td_step=user reason=unavailable handled=true"
    assert_match(/module=telegram .*stage=download result=denied .*exception=Communicator::Failure/, report)
    refute_match(/Łukasz|chat_id|message_id|group_call_id/, report)
  end

  def test_group_receipts_include_only_available_names_and_times
    add_group["last_message"]["is_outgoing"] = true
    group = snapshot.chats.last
    @api.properties["can_get_viewers"] = true
    @api.viewers = [{ "user_id" => 2, "view_date" => 1_700_000_120 }, { "user_id" => 4, "view_date" => 0 }]
    info = @client.message_info(group, "63", @token)
    assert_equal ["Łukasz", nil], info.readers.map(&:name)
    assert_nil info.readers.last.time
    assert_equal "READ", info.status
    assert_empty info.delivered
    refute_includes @api.methods_called, "getMessageReadDate"
  end

  def test_send_plain_text_and_reply_without_quote_or_preview
    @private["default_disable_notification"] = true
    assert_equal "74", @client.send_text(chat, "Nowa\nlinia", @token, reply_to: "62")
    data = @api.requests.last
    assert_equal "sendMessage", data["@type"]
    assert_equal 2, data["chat_id"]
    assert_equal({ "@type" => "inputMessageReplyToMessage", "message_id" => 62 }, data["reply_to"])
    assert data.dig("options", "disable_notification")
    assert_equal "Nowa\nlinia", data.dig("input_message_content", "text", "text")
    assert data.dig("input_message_content", "link_preview_options", "is_disabled")
    refute data.dig("input_message_content", "clear_draft")
    refute_includes @log.report, "Nowa"
    @client.send_text(chat, "Another", @token)
    refute @api.requests.last.key?("reply_to")
  end

  def test_invalid_or_disallowed_reply_and_unknown_confirmation
    current = chat
    @api.properties["can_be_replied"] = false
    assert_raises(Failure) { @client.send_text(current, "No", @token, reply_to: "63") }
    assert_raises(Failure) { @client.send_text(current, "No", @token, reply_to: "63x") }
    assert_raises(Failure) { @client.send_text(current, " ", @token) }
    refute_includes @api.methods_called, "sendMessage"
    @api.sent["chat_id"] = 8
    assert_equal :uncertain, assert_raises(Failure) { @client.send_text(current, "Text", @token) }.reason
    assert_equal 1, @api.methods_called.count("sendMessage")
  end

  def test_fresh_rights_title_peer_and_identity_are_checked_before_writes
    current = chat
    @private["permissions"]["can_send_basic_messages"] = false
    assert_equal :readonly, assert_raises(Failure) { @client.typing(current, @token) }.reason
    @private["permissions"]["can_send_basic_messages"] = true
    @api.users[2]["paid_message_star_count"] = 5
    assert_equal :readonly, assert_raises(Failure) { @client.send_text(current, "No", @token) }.reason
    @private["title"] = "Changed"
    assert_raises(Failure) { @client.read(current, "63", @token) }
    @private["title"] = current.title
    @private["has_protected_content"] = true
    assert_raises(Failure) { @client.set_muted(current, true, @token) }
    @api.account_id = "9"
    assert_equal :expired, assert_raises(Failure) { @client.unread(current, @token) }.reason
    assert_empty @api.methods_called.grep(/\A(send|view|toggle|set)/)
  end

  def test_online_scheduling_requires_fresh_explicit_contact_presence
    current = chat
    user = @api.users.fetch(2)
    refute @client.contact_online?(current, @token)
    user["status"] = { "@type" => "userStatusRecently" }
    refute @client.contact_online?(current, @token)
    user["status"] = { "@type" => "userStatusOnline", "expires" => Time.now.to_i - 1 }
    refute @client.contact_online?(current, @token)
    user["status"]["expires"] = Time.now.to_i + 60
    assert @client.contact_online?(current, @token)
    refute @client.presence_available?(current.with(group: true))
    refute @client.presence_available?(current.with(id: @client.account.id))
  end

  def test_typing_is_scoped_to_chat_and_account
    current = chat
    @api.recipient = current.id
    assert @client.typing?(current)
    refute @client.typing?(current.with(account: Account.new("telegram", "3", "Other")))
    @client.typing(current, @token)
    assert_equal "sendChatAction", @api.methods_called.last
    assert_equal "chatActionTyping", @api.requests.last.dig("action", "@type")
  end

  def test_telegram_typing_ignores_legacy_setting_and_requires_the_active_writable_chat
    session = Session.token
    Session.token = "typing-test"
    host = Host.new
    host.state = { "telegram_typing" => false }
    hub = host.hub = Hub.new(host)
    networks = ["telegram"]
    hub.configure(networks, false, false, routes: { "telegram" => "direct" }, wa_typing: false)
    refute host.state.key?("telegram_typing")
    hub.send(:attach, Connections.new(telegram: @client), snapshot, networks)
    current = chat
    refute hub.typing(current)
    hub.active = current.key
    refute hub.typing(current.with(readonly: true))
    refute_includes @api.methods_called, "sendChatAction"
    assert hub.typing(current)
    refute hub.typing(current, cancel: true)
    hub.active = nil
    refute hub.typing(current)
    assert_equal 1, @api.methods_called.count("sendChatAction")
  ensure
    hub&.disconnect
    Session.token = session
  end

  def test_sending_as_a_channel_or_to_a_topic_is_not_an_implicit_choice
    group = add_group
    current = snapshot.chats.last
    group["message_sender_id"] = { "@type" => "messageSenderChat", "chat_id" => -35 }
    assert_equal :readonly, assert_raises(Failure) { @client.send_text(current, "No", @token) }.reason
    group["message_sender_id"] = { "@type" => "messageSenderUser", "user_id" => 1 }
    group["view_as_topics"] = true
    assert_equal :readonly, assert_raises(Failure) { @client.typing(current, @token) }.reason
    group["view_as_topics"] = false
    assert_equal "74", @client.send_text(current, "Yes", @token)
    assert_equal 1, @api.methods_called.count("sendMessage")
  end

  def test_timed_mute_uses_the_service_and_expires_without_a_revision_change
    @client.set_muted(chat, true, @token, seconds: 900)
    assert_equal 900, @api.requests.last.dig("notification_settings", "mute_for")
    assert chat.muted
    @private["notification_settings"]["mute_for"] = 0
    @client.instance_variable_set(:@mute_expiry, 0)
    refute chat.muted
  end

  def test_remote_mute_inherits_scope_preserves_settings_and_expires_cached_preview
    @private["notification_settings"]["use_default_mute_for"] = true
    @api.mute_for = 300
    current = chat
    assert current.muted
    @client.set_muted(current, false, @token)
    settings = @api.requests.last["notification_settings"]
    refute settings["use_default_mute_for"]
    assert_equal 0, settings["mute_for"]
    assert_equal "186416", settings["sound_id"]
    refute settings["show_preview"]
    refute chat.muted
    assert_raises(Failure) { @client.set_muted(current, false, @token) }
    @client.set_muted(chat, true, @token)
    assert_equal 2_147_483_647, @api.requests.last.dig("notification_settings", "mute_for")
  end

  def test_reading_last_telegram_message_includes_all_previous_ones
    current = chat
    last = @client.history(current, nil, @token).items.last
    assert_equal 0, @client.read_message(current, last, @token)
    assert_equal 0, chat.unread
    assert_equal [[63]], @api.requests.filter_map { |r| r["message_ids"] if r["@type"] == "viewMessages" }
  end

  def test_explicit_chat_read_rechecks_the_message_id_after_view_messages
    current = chat
    newer = item(2, 64)
    @api.define_singleton_method(:request) do |query, token|
      answer = super(query, token)
      if query["@type"] == "viewMessages"
        @chats[2].merge!("last_message" => newer, "unread_count" => 1)
      end
      answer
    end
    assert_equal({ "unread" => 1, "changed" => true }, @client.read(current, current.read_boundary, @token))
    assert_equal 1, @api.methods_called.count("viewMessages")
  end

  def test_manual_telegram_reminder_after_own_message_needs_an_explicit_read
    @private["last_message"]["is_outgoing"] = true
    @private["is_marked_as_unread"] = true
    current = chat
    assert current.reminder
    assert_equal "63", current.read_boundary
    assert_nil current.preview
    last = @client.history(current, nil, @token).items.last
    assert_equal 1, @client.read_message(current, last, @token)
    refute_includes @api.methods_called, "toggleChatIsMarkedAsUnread"
    assert_equal({ "unread" => 0, "changed" => false }, @client.read(current, current.read_boundary, @token))
    assert_equal 1, @api.methods_called.count("toggleChatIsMarkedAsUnread")
  end

  def test_own_last_telegram_message_can_cover_an_unloaded_prefix_but_never_a_newer_row
    outgoing = @private["last_message"]
    outgoing["is_outgoing"] = true
    @private["unread_count"] = 1
    current = chat
    assert_equal 0, current.unread
    refute @client.history(current, nil, @token).items.any?(&:unread)
    last = @client.history(current, nil, @token).items.last
    assert last.mine
    @private["last_message"] = item(2, 64)
    assert_equal 1, @client.read_message(current, last, @token)
    refute_includes @api.methods_called, "viewMessages"
    @private["last_message"] = outgoing
    assert_equal 0, @client.read_message(current, last, @token)
    assert_equal [[63]], @api.requests.filter_map { |r| r["@type"] == "viewMessages" ? r["message_ids"] : nil }
  end

  def test_telegram_does_not_clear_a_manual_reminder_or_a_pending_outgoing_chat
    outgoing = @private.fetch("last_message")
    outgoing["is_outgoing"] = true
    @private["unread_count"] = 1
    %w[messageSendingStatePending messageSendingStateFailed].each do |state|
      outgoing["sending_state"] = { "@type" => state }
      @api.change(2)
      assert_equal 1, chat.unread
      assert @client.history(chat, nil, @token).items.first.unread
    end
    outgoing.delete("sending_state")
    @private["is_marked_as_unread"] = true
    @api.change(2)
    assert_equal 1, chat.unread
    refute @client.history(chat, nil, @token).items.first.unread
    refute_includes @api.methods_called, "viewMessages"
  end

  def test_permanent_deletion_wins_over_the_loaded_prefix_and_stale_pages
    rows = @api.messages.fetch(2)
    rows.push(item(2, 61), item(2, 60))
    current = chat
    loaded = @client.history(current, nil, @token)
    watch = LiveHistory.new(current, loaded.items, loaded.cursor)
    rows.pop(2)
    @api.change(2)
    connections = Connections.new(telegram: @client)
    assert_equal %w[60 61 62 63], watch.fetch(connections, snapshot, @token).items.map(&:id)
    @api.define_singleton_method(:deleted_message_ids) { |id| id == 2 ? { "60" => true } : {} }
    page = watch.fetch(connections, snapshot, @token)
    assert_equal %w[61 62 63], page.items.map(&:id)
    assert_equal({ "60" => true }, page.removed_ids)
    rows.push(item(2, 60))
    refute_includes @client.history(current, nil, @token).items.map(&:id), "60"
  end

  def test_telegram_remote_read_updates_older_loaded_rows_without_marking_later_messages
    rows = @api.messages.fetch(2)
    @private["last_read_inbox_message_id"] = 59
    @private["unread_count"] = 4
    rows.push(item(2, 61), item(2, 60))
    current = chat
    loaded = @client.history(current, nil, @token)
    assert loaded.items.all?(&:unread)
    watch = LiveHistory.new(current, loaded.items, loaded.cursor)
    rows.pop(2)
    @private["last_read_inbox_message_id"] = 60
    @private["unread_count"] = 3
    @api.change(2)
    connections = Connections.new(telegram: @client)
    page = watch.fetch(connections, snapshot, @token)
    assert_equal [false, true, true, true], page.items.map(&:unread)
    @private["last_read_inbox_message_id"] = 63
    @private["unread_count"] = 0
    @api.change(2)
    refute watch.fetch(connections, snapshot, @token).items.any?(&:unread)
    refute_includes @api.methods_called, "viewMessages"
  end

  def test_ctrl_w_keeps_the_newer_telegram_message_and_the_other_chat_unread
    previous, Session.token = Session.token, "test-session"
    add_group
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, routes: { "telegram" => "direct" })
    hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
    row = hub.inbox.visible.find { |entry| entry.id == "2" }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.index = list.keys.index("62")
      list.trigger(:focus)
      list.options_menu.shortcuts.fetch("w").call
      form.cancel_button.press
    end]
    ThreadView.new(hub, View.new(host), row).run
    hub.tick
    assert_equal 1, hub.inbox.chats.fetch(row.key).unread
    assert_equal 62, @api.chats.fetch(2)["last_read_inbox_message_id"]
    assert_equal 61, @api.chats.fetch(-5)["last_read_inbox_message_id"]
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = previous
  end

  def test_telegram_tab_keeps_the_original_read_deadline_for_only_the_selected_message
    previous, Session.token = Session.token, "test-session"
    add_group # Same message IDs as the private conversation.
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, routes: { "telegram" => "direct" })
    hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
    row = hub.inbox.visible.find { |entry| entry.id == "2" }
    other = hub.inbox.visible.find { |entry| entry.id == "-5" }
    clock = 0.0
    screen = ThreadView.new(hub, View.new(host), row)
    screen.define_singleton_method(:now) { clock }
    hub.define_singleton_method(:monotonic) { clock }
    Form.steps = [proc do |form|
      list, editor = form.fields
      tick = proc { |n| n.times { clock += 0.25; form.timer.call } }
      assert_same editor, form.fields[form.index]
      editor.trigger(:focus)
      tick.call(16)
      refute_includes @api.methods_called, "viewMessages"
      editor.trigger(:blur)
      form.index = list
      list.index = list.keys.index("62")
      list.trigger(:focus)
      tick.call(6)
      list.trigger(:move)
      list.trigger(:focus)
      list.trigger(:blur)
      form.index = editor
      editor.trigger(:focus)
      tick.call(6)
      refute_includes @api.methods_called, "viewMessages"
      tick.call(3)
      assert_equal 1, hub.inbox.chats.fetch(row.key).unread
      assert_equal 2, hub.inbox.chats.fetch(other.key).unread
      form.cancel_button.press
    end]
    screen.run(reply: true)
    reads = @api.requests.select { |request| request["@type"] == "viewMessages" }
    assert_equal [[2, [62]]], reads.map { |request| request.values_at("chat_id", "message_ids") }
    assert_equal 61, @api.chats.fetch(-5)["last_read_inbox_message_id"]
    assert_match(/point=read_timer .*reason=threshold elapsed_ms=3250/, hub.diagnostics.report)
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = previous
  end

  def test_reading_one_message_uses_exact_id_and_returns_refreshed_count
    current = chat
    first = @client.history(current, nil, @token).items.first
    assert_equal 1, @client.read_message(current, first, @token)
    viewed = @api.requests.find { |request| request["@type"] == "viewMessages" }
    assert_equal [62], viewed["message_ids"]
    assert viewed["force_read"]
    assert_equal "messageSourceChatHistory", viewed.dig("source", "@type")
    assert_equal 1, chat.unread
    assert_equal 1, @client.read_message(current, first, @token)
    assert_equal 1, @api.methods_called.count("viewMessages")
    assert_raises(Failure) { @client.read(current, "62", @token) }
    @client.read(current, "63", @token)
    assert_equal 0, chat.unread
    @client.unread(chat, @token)
    assert_equal 1, chat.unread
    @client.read(chat, "63", @token)
    assert_equal 0, chat.unread
    assert_equal 2, @api.methods_called.count("viewMessages")
  end

  def test_malformed_cross_chat_history_and_invalid_identifiers_are_rejected
    current = chat
    @api.messages[2] << item(-7, 61)
    assert_raises(Failure) { @client.history(current, nil, @token) }
    assert_raises(Failure) { @client.message_info(current, "-1", @token) }
    assert_raises(Failure) { @client.history(current.with(id: "2/../9"), nil, @token) }
    assert_raises(Failure) { @client.history(current, "9007199254740992", @token) }
    refute_includes @api.methods_called, "getMessage"
  end
end
