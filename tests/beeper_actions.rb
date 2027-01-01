class BeeperActionsTest < Minitest::Test
  include Communicator

  class API < FixtureAPI
    attr_reader :write

    def request(path, token, body = nil, action: nil)
      return super(path, token, body) unless action
      @write = [path, action, body]
      { "success" => true, "chatID" => "!r/1:host", "messageID" => "m1", "reactionKey" => "👍" }
    end
  end

  def setup
    @token = EltenAPI::Tasks::CancellationToken.new
    @api = API.new
    path = "chats/%21r%2F1%3Ahost"
    @target = path + "/messages/m1"
    @caps = { "edit" => 2, "reaction" => 2, "allowedReactions" => ["👍"] }
    @details = @api.data[path]
    @details.merge!("capabilities" => @caps, "participants" => { "items" => [{ "id" => "me", "isSelf" => true }] })
    @row = @api.message.merge("isSender" => true, "senderID" => "me", "isHidden" => false,
      "isDeleted" => false, "type" => "TEXT", "reactions" => [])
    @api.data[path + "/messages"]["items"] = [@row]
    @api.data[@target] = @row
    @client = Beeper.new(@api)
    @chat = @client.snapshot(["messenger"], 40, @token).chats.first
  end

  def item = @client.history(@chat, nil, @token).items.first

  def test_batch_deletion_respects_the_beeper_route_and_separates_accounts
    Session.token = "session"
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["messenger"], true, true, routes: { "messenger" => "beeper" })
    hub.connect(@client)
    @caps.merge!("deleteForMe" => true, "delete" => 2)
    other = @row.merge("id" => "m2", "isSender" => false, "senderID" => "peer")
    base = @target.delete_suffix("/m1")
    @api.data[base]["items"].push(other, other.merge("id" => "m3", "accountID" => "elsewhere"))
    @api.data[base + "/m2"] = other
    calls = []
    @api.define_singleton_method(:request) do |path, token, body = nil, action: nil|
      next super(path, token, body, action: action) unless action == :delete_message
      calls << path
      true
    end
    items = hub.history(@chat).items
    assert_equal %w[m1 m2], items.map(&:id).sort
    choices = hub.deletion_choices(@chat, items)
    assert_equal ["m1"], choices.fetch(:everyone).map(&:id)
    assert_equal items, choices.fetch(:me)
    assert_raises(Failure) { hub.delete_messages(@chat, items, :everyone) }
    assert_empty calls
    result = hub.delete_messages(@chat, items, :me)
    assert_nil result.reason
    assert_equal items.map(&:id), result.changes.keys
    assert_equal items.map { |m| "#{base}/#{m.id}?forEveryone=false" }, calls
  end

  def test_delete_uses_explicit_query_and_requires_current_permissions
    @caps.merge!("deleteForMe" => true, "delete" => 2)
    calls = []
    @api.define_singleton_method(:request) do |path, token, body = nil, action: nil|
      next super(path, token, body, action: action) unless action == :delete_message
      calls << [path, body]
      true
    end
    entry = item
    assert_equal [:me, :everyone], @client.delete_message_scopes(@chat, entry, @token)
    @caps["deleteMaxAge"] = 1
    @row["timestamp"] = "2026-01-02T18:20:00.000Z"
    assert_equal [:me], @client.delete_message_scopes(@chat, entry, @token)
    assert_raises(Failure) { @client.delete_message(@chat, entry, :everyone, @token) }
    @caps.delete("deleteMaxAge")
    @caps["deleteForMe"] = false
    assert_raises(Failure) { @client.delete_message(@chat, entry, :me, @token) }
    assert_empty calls
    assert @client.delete_message(@chat, entry, :everyone, @token)
    @row.merge!("isSender" => false, "senderID" => "other")
    @caps["deleteForMe"] = true
    assert_raises(Failure) { @client.delete_message(@chat, entry, :me, @token) }
    assert_equal [:me], @client.delete_message_scopes(@chat, item, @token)
    assert @client.delete_message(@chat, item, :me, @token)
    assert_equal [[@target + "?forEveryone=true", nil], [@target + "?forEveryone=false", nil]], calls
  end

  def test_delete_detects_replaced_media_even_when_album_size_is_unchanged
    @caps["deleteForMe"] = true
    @row["attachments"] = %w[one two].map { |id| { "id" => id, "type" => "audio" } }
    entry = item
    @row["attachments"].last["id"] = "three"
    assert_equal entry.attachment, item.attachment
    assert_raises(Failure) { @client.delete_message(@chat, entry, :me, @token) }
    assert_nil @api.write
  end

  def test_delete_rejects_pending_hidden_wrong_account_and_ambiguous_response
    @caps.merge!("deleteForMe" => true, "delete" => 1)
    entry = item
    assert_equal [:me], @client.delete_message_scopes(@chat, entry, @token)
    { "pendingMessageID" => "m1", "sendStatus" => { "status" => "PENDING" }, "isHidden" => true,
      "accountID" => "other", "chatID" => "other", "id" => "other", "type" => "REACTION" }.each do |key, value|
      @api.data[@target] = @row.merge(key => value)
      assert_raises(Failure) { @client.delete_message(@chat, entry, :me, @token) }
      assert_nil @api.write
    end
    @api.data[@target] = @row
    assert_equal :uncertain, assert_raises(Failure) { @client.delete_message(@chat, entry, :me, @token) }.reason
  end

  def test_message_keeps_line_breaks_and_tabs_but_drops_control_sequences
    @row["text"] = "Ł\tA\r\n\u202E\u0000B\u2069"
    assert_equal "Ł\tA\r\nB", item.text
  end

  def test_edit_limited_to_own_text
    @client.edit_message(@chat, item, "new", @token)
    assert_equal [@target, :edit, { "text" => "new" }], @api.write
    @caps["editMaxAge"] = 1
    @row["timestamp"] = (Time.now - 30).iso8601
    refute item.actions.editable
    @caps.delete("editMaxAge")
    @row.merge!("isSender" => false, "senderID" => "other")
    refute item.actions.editable
    @client.react(@chat, item, "👍", @token)
    assert_equal [@target + "/reactions", :react, { "reactionKey" => "👍" }], @api.write
  end

  def test_missing_and_partial_support
    @caps.merge!("edit" => 1, "reaction" => 1)
    refute item.actions.editable
    refute item.actions.reactable
    @details.delete("capabilities")
    refute item.actions.editable
    refute item.actions.reactable
  end

  def test_recheck_before_mutation
    old = item
    %w[accountID chatID text isProtected isPaid attachments isHidden].each do |key|
      @api.data[@target] = @row.merge(key => "changed")
      assert_raises(Failure) { @client.edit_message(@chat, old, "new", @token) }
      assert_raises(Failure) { @client.react(@chat, old, "👍", @token) }
    end
    assert_nil @api.write
  end

  def test_only_own_identified_reaction
    assert_raises(Failure) { @client.react(@chat, item, "😢", @token) }
    entry = { "id" => "me", "participantID" => "me", "emoji" => true, "reactionKey" => "👍" }
    @row["reactions"] = [entry]
    old = item
    @row["reactions"] = [entry.merge("id" => "other", "participantID" => "other")]
    assert_raises(Failure) { @client.react(@chat, old, "", @token) }
    assert_raises(Failure) { @client.react(@chat, item, "", @token) }
    @row.delete("reactions")
    refute item.actions.reactable
    assert_nil @api.write
    @row["reactions"] = [entry]
    @client.react(@chat, old, "", @token)
    assert_equal [@target + "/reactions/%F0%9F%91%8D", :react, nil], @api.write
  end
end
