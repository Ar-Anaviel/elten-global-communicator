class TransportTest
  def test_delete_uses_http_delete_with_explicit_false_no_body_and_no_retry
    @transport.code = "204"
    @transport.payload = ""
    path = "chats/room/messages/id?forEveryone=false"
    run_local do |client|
      assert_equal true, client.request(path, @token, action: :delete_message)
    end
    assert_equal ["DELETE"], @transport.requests.map(&:method)
    assert_equal "/v1/" + path, @transport.requests.first.path
    assert_nil @transport.received_body
  end
end

class MessengerProbeTest
  def test_messenger_batch_uses_separate_requests_and_marks_only_confirmed_ids
    pipe = login_with("device")
    pipe.message.merge!("mine" => true, "can_delete_everyone" => true, "delete_revision" => "a" * 32)
    earlier = pipe.message.merge("id" => "prior", "time" => pipe.message["time"] - 5, "delete_revision" => "b" * 32)
    pipe.define_singleton_method(:call) do |request, token, **options|
      if request["op"] == "delete"
        @requests << request
        next request.slice("account", "chat", "id", "scope").merge("ok" => true)
      end
      page = super(request, token, **options)
      page["items"] << earlier if request["op"] == "history"
      page["message"] = earlier if request["op"] == "info" && request["id"] == "prior"
      page
    end
    chat = @hub.inbox.visible.first
    items = @hub.history(chat).items
    assert_equal({ everyone: items }, @hub.deletion_choices(chat, items))
    result = @hub.delete_messages(chat, items, :everyone)
    assert_nil result.reason
    assert_equal %w[prior recent], result.changes.keys
    assert result.changes.values.all?(&:deleted)
    assert_equal 2, pipe.ops.count("delete")
  end

  def test_remote_deletion_replaces_only_the_named_message_on_an_earlier_page
    pipe = login_with("device")
    chat = @hub.inbox.visible.first
    last = @hub.history(chat).items.fetch(0)
    original = last.with(id: "earlier", time: last.time - 1)
    untouched = original.with(id: "another", time: original.time - 1)
    watch = LiveHistory.new(chat, [untouched, original, last], "cursor")
    token = EltenAPI::Tasks::CancellationToken.new
    client = @hub.thread_source(chat.key)
    entry = pipe.message.merge("id" => original.id, "time" => original.time.to_i, "deleted" => true)
    pipe.define_singleton_method(:call) do |request, token, **options|
      page = super(request, token, **options)
      page["items"].first["removed_messages"] = [entry] if request["op"] == "snapshot"
      page["cursor"] = "page" if request["op"] == "history"
      page
    end
    snapshot = client.snapshot(["messenger"], 10, token, active: chat.key)
    page = watch.fetch(Connections.new(messenger: client), snapshot, token)
    assert_equal [untouched.id, original.id, last.id], page.items.map(&:id)
    assert_equal [false, true, false], page.items.map(&:deleted)
    assert_equal "Wiadomość usunięta.", page.items[1].text
    assert_nil page.items[1].reply_to
    assert_nil page.items[1].actions
    assert_nil client.snapshot(["messenger"], 10, token).chats.first.states
  end

  def test_delete_only_for_everyone_requires_own_message_and_verified_acknowledgement
    pipe = login_with("device")
    pipe.message.merge!("mine" => true, "delete_revision" => "d" * 32, "can_delete_everyone" => true)
    pipe.define_singleton_method(:call) do |request, token, **options|
      if request["op"] == "delete"
        @requests << request
        next request.slice("account", "chat", "id", "scope").merge("ok" => true)
      end
      super(request, token, **options)
    end
    chat = @hub.inbox.visible.first
    item = @hub.history(chat).items.find { |m| m.id == "recent" }
    assert_equal [:everyone], @hub.delete_message_scopes(chat, item)
    assert_raises(Failure) { @hub.delete_message(chat, item, :me) }
    pipe.message["mine"] = false
    assert_raises(Failure) { @hub.delete_message(chat, item, :everyone) }
    pipe.message["mine"] = true
    assert @hub.delete_message(chat, item, :everyone)
    assert_equal 1, pipe.ops.count("delete")
    assert_equal "everyone", pipe.requests.find { |r| r["op"] == "delete" }["scope"]
  end
end

class MessageDeletionTest < Minitest::Test
  include Communicator

  class Pipe < WhatsAppTest::Pipe
    attr_accessor :response
    def call(data, token, **options)
      case data.fetch("op")
      when "info"
        @requests << data
        { "message" => messages.find { |row| row["id"] == data["id"] } }
      when "delete"
        @requests << data
        return @response unless @response.nil?
        messages.delete_if { |row| row["id"] == data.fetch("id") }
        data.slice("account", "chat", "id", "scope").merge("ok" => true)
      else super
      end
    end

    def writes = requests.select { |r| r["op"] == "delete" }
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @hub.configure(["whatsapp"], false, true, newest_first: false)
    @pipe = Pipe.new
    @pipe.unread = 0
    @pipe.messages = 3.times.map do |i|
      { "id" => "id-#{i}", "time" => 1_720_000_000 + i, "sender" => "Jan", "mine" => i.positive?,
        "text" => "Private-#{i}", "delete_revision" => (i + 1).to_s * 32,
        "can_delete_me" => true, "can_delete_everyone" => i.positive? }
    end
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
    @chat = @hub.inbox.visible.first
    @items = @hub.history(@chat).items
    @screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    @screen.choice = 0
    @questions = []
    @screen.consent = proc { |prompt| @questions << prompt; true }
  end

  def run_screen(*steps, &block)
    Form.steps = [proc do |form|
      block.call(*form.fields.first(2))
      form.cancel_button.press
    end, *steps]
    @screen.run
    assert_empty Form.steps
  end

  def run_selection(&block)
    run_screen(block) { |list| list.options_menu.choose(/^Wybierz wiadomości$/) }
  end

  def test_selection_delete_uses_only_the_confirmed_subset_and_keeps_markers_in_order
    @screen.choice = 1
    run_screen(proc do |form|
      list, remove, cancel = form.fields
      assert_equal "Usuń zaznaczone", remove.label
      tips = list.instance_variable_get(:@tips).join(" ")
      assert_includes tips, "Tab"
      assert_includes tips, "Delete"
      assert_equal "Anuluj", cancel.label
      assert_equal [2], list.multiselections
      list.selected.fill(true)
      list.options_menu.shortcuts.fetch(:del).call
    end) do |list, edit|
      edit.set_text("Draft")
      list.index = 2
      list.options_menu.choose(/^Wybierz wiadomości$/)
      assert_equal ["Usuń u mnie (3)", "Usuń u wszystkich (2)"], @screen.matches
      assert_match(/u wszystkich.*2 z 3/, @questions.fetch(0))
      assert_match(/2 z 3/, @screen.notice)
      assert_equal %w[id-0 id-1 id-2], list.keys
      assert_includes list.options.first, "Private-0"
      list.options.drop(1).each { |text| assert_includes text, "Wiadomość usunięta." }
      assert_equal "Draft", edit.text
    end
    assert_equal [%w[id-1 everyone], %w[id-2 everyone]], @pipe.writes.map { |r| r.values_at("id", "scope") }
  end

  def test_delete_and_forward_buttons_do_not_silently_drop_unforwardable_messages
    @pipe.messages[1]["forwardable"] = true
    run_selection do |form|
      list, forward, remove, cancel = form.fields
      assert_equal ["Przekaż zaznaczone", "Usuń zaznaczone", "Anuluj"], [forward, remove, cancel].map(&:label)
      list.selected.fill(true)
      forward.press
      assert_match(/Odznacz/, @screen.notice)
      list.selected.fill(false)
      remove.press
      assert_empty @questions
      list.selected[0] = true
      remove.press
    end
    assert_match(/tylko u Ciebie.*1 z 1/, @questions.fetch(0))
    assert_equal ["id-0"], @pipe.writes.map { |r| r["id"] }
  end

  def test_cancel_group_choice_and_confirmation_keep_the_selection
    @screen.consent = proc { |question| @questions << question; false }
    run_selection do |form|
      list, remove = form.fields
      list.selected.fill(true)
      @screen.choice = -1
      remove.press
      assert_empty @questions
      @screen.choice = 0
      remove.press
      assert_equal [0, 1, 2], list.multiselections
      form.cancel_button.press
    end
    assert_equal 1, @questions.size
    assert_empty @pipe.writes
  end

  def test_revoked_permission_on_last_target_aborts_before_first_write
    @screen.choice = 1
    @screen.consent = proc { @pipe.messages.last["can_delete_everyone"] = false; true }
    run_selection do |form|
      form.fields.first.selected.fill(true)
      form.fields[1].press
    end
    assert_empty @pipe.writes
    assert_equal @view.error_text(:denied), @screen.notice
  end

  def test_selection_change_while_confirming_aborts_before_first_write
    run_selection do |form|
      list, remove = form.fields
      list.selected.fill(true)
      @screen.consent = proc { list.selected[0] = false; true }
      remove.press
    end
    assert_empty @pipe.writes
  end

  def test_batch_does_not_delete_a_message_arriving_during_confirmation
    @hub.define_singleton_method(:newest_first?) { true }
    @screen.consent = proc do
      latest = @items.last.with(id: "new", time: @items.last.time + 1, text: "Later")
      @screen.send(:update_history, Page.new(@items + [latest], nil))
      true
    end
    run_screen(proc do |form|
      list, remove = form.fields
      assert_equal %w[id-2 id-1 id-0], list.keys
      list.selected.replace([true, true, false])
      remove.press
    end) do |list|
      list.options_menu.choose(/^Wybierz wiadomości$/)
      assert_equal %w[new id-0], list.keys
    end
    assert_equal %w[id-1 id-2], @pipe.writes.map { |r| r["id"] }
  end

  def test_partial_batch_never_retries_and_leaves_uncertain_rows_intact
    @pipe.define_singleton_method(:call) do |data, token, **options|
      if data["op"] == "delete" && data["id"] == "id-1"
        @requests << data
        raise Communicator::Failure.new(:uncertain)
      end
      super(data, token, **options)
    end
    run_screen(proc do |form|
      form.fields.first.selected.fill(true)
      form.fields[1].press
    end) do |list|
      list.options_menu.choose(/^Wybierz wiadomości$/)
      assert_equal %w[id-1 id-2], list.keys
      assert_match(/1 z 3/, @screen.notice)
      assert_includes @screen.notice, @view.error_text(:uncertain)
    end
    assert_equal %w[id-0 id-1], @pipe.writes.map { |r| r["id"] }
    assert_equal ["me"], @pipe.writes.map { |r| r["scope"] }.uniq
  end

  def test_acknowledged_marker_can_be_removed_only_locally
    row = @pipe.messages.last.merge("deleted" => true, "delete_revision" => "b" * 32)
    @pipe.response = { "ok" => true, "account" => @chat.account.id, "chat" => @chat.id,
      "id" => "id-2", "scope" => "everyone", "message" => row }
    marker = @hub.delete_message(@chat, @items.last, :everyone)
    assert marker.deleted
    assert_equal @items.last.time, marker.time
    assert_equal [:me], marker.deletion.scopes
    @pipe.messages[-1] = row
    @pipe.response = nil
    assert_equal [:me], @hub.delete_message_scopes(@chat, marker)
    assert @hub.delete_message(@chat, marker, :me)
    assert_equal %w[id-0 id-1], @hub.history(@chat).items.map(&:id)
  end

  def test_live_remote_deletion_clears_reply_and_bookmark_without_losing_the_draft
    @hub.inbox.bookmark(@chat.key, "id-0", true)
    run_screen do |list, edit|
      edit.set_text("Draft")
      list.index = 0
      @screen.send(:set_reply_target, "id-0")
      @pipe.messages.first.merge!("deleted" => true, "reply_to" => "id-1", "forwardable" => true,
        "unread" => true, "attachment" => true, "voice_seconds" => 9, "status" => "READ")
      page = @hub.history(@chat)
      @screen.send(:update_history, page)
      marker = page.items.first
      assert marker.deleted
      assert_equal "Wiadomość usunięta.", marker.text
      refute marker.unread || marker.attachment || marker.voice_seconds || marker.actions || marker.reply_to
      refute @hub.forwardable?(@chat, marker)
      refute @hub.inbox.bookmarked?(@chat.key, marker.id)
      assert_nil @screen.instance_variable_get(:@reply_to)
      assert_equal "Draft", edit.text
      assert_equal "id-0", list.keys[list.index]
      refute_includes list.options.first, "Private-0"
      assert_includes list.options.first, marker.text
    end
    assert_empty @pipe.writes
  end

  def test_live_whatsapp_revocation_on_an_earlier_page_keeps_its_position_and_time
    client = @hub.thread_source(@chat.key)
    @pipe.messages.first["deleted"] = true
    states = client.send(:message_states, @pipe.messages)
    @pipe.messages = @pipe.messages.drop(2)
    @pipe.define_singleton_method(:call) do |data, token, **options|
      result = super(data, token, **options)
      result["cursor"] = messages.first["id"] if data["op"] == "history"
      result
    end
    watch = LiveHistory.new(@chat, @items, "older")
    page = watch.fetch(Connections.new(whatsapp: client), Snapshot.new([@chat.with(states: states)], [], false),
      EltenAPI::Tasks::CancellationToken.new)
    assert_equal @items.map(&:id), page.items.map(&:id)
    assert_equal [true, false, false], page.items.map(&:deleted)
    assert_equal @items.first.time, page.items.first.time
    assert_equal [:me], page.items.first.deletion.scopes
    assert_equal "Wiadomość usunięta.", page.items.first.text
  end

  def test_older_page_and_stale_refresh_cannot_restore_revoked_content
    first, original, last = @items
    marker = Message.removed(original.id, original.sender, original.time, original.mine)
    assert_equal [first, marker, last], Page.merge_rows([first, original], [marker, last])
    assert_equal [first, marker, last], Page.merge_rows([first, marker], [original, last])
    run_screen do |list|
      @screen.send(:update_history, Page.new([marker, last], "before"))
      @screen.send(:load_history_page, "before", true, true, false)
      @screen.send(:update_history, Page.new(@items, nil))
      assert_equal @items.map(&:id), list.keys
      assert_includes list.options[1], "Wiadomość usunięta."
      refute_includes list.options[1], original.text
    end
  end

  def test_confirmed_deletion_clears_an_earlier_copy_even_outside_the_visible_page
    @hub.inbox.bookmark(@chat.key, "earlier", true)
    run_screen do |_list, _edit|
      calls = []
      cache = Object.new
      cache.define_singleton_method(:forget_message_ids) { |chat, ids| calls << [chat.key, ids] }
      @hub.instance_variable_set(:@media_cache, cache)
      page = Page.new(@items, nil, nil, { "earlier" => true })
      2.times { @screen.send(:update_history, page) }
      refute @hub.inbox.bookmarked?(@chat.key, "earlier")
      assert_equal [[@chat.key, ["earlier"]]], calls
    end
  end

  def test_explicit_removal_clears_reply_bookmark_and_transcript_but_not_ordinary_paging
    @hub.inbox.bookmark(@chat.key, "id-1", true)
    run_screen do |_list, edit|
      edit.set_text("Draft")
      @screen.send(:set_reply_target, "id-1")
      @screen.send(:clear_removed_content, @items.to_h { |item| [item.id, item] })
      assert @hub.inbox.bookmarked?(@chat.key, "id-1")
      text = +"Private transcript"
      @screen.instance_variable_set(:@transcripts, { ["id-1"] => text })
      @screen.send(:update_history, Page.new(@items, "older", nil, { "id-1" => true }))
      assert_empty text
      refute @hub.inbox.bookmarked?(@chat.key, "id-1")
      assert_nil @screen.instance_variable_get(:@reply_to)
      assert_equal "Draft", edit.text
    end
  end

  def test_delete_on_list_preserves_draft_bookmarks_and_neighbours
    @hub.inbox.bookmark(@chat.key, "id-0", true)
    @hub.inbox.bookmark(@chat.key, "id-1", true)
    run_screen do |list, edit|
      edit.set_text("Draft")
      list.index = 1
      @screen.send(:set_reply_target, "id-1")
      list.options_menu.shortcuts.fetch(:del).call
      assert_equal ["Usuń u mnie", "Usuń u wszystkich"], @screen.matches
      assert_match(/tylko u Ciebie/, @questions.fetch(0))
      assert_equal ["id-0", "id-2"], list.keys
      assert_equal 1, list.index
      assert_nil @screen.instance_variable_get(:@reply_to)
      assert_nil @screen.instance_variable_get(:@watched)
      assert_equal "Draft", edit.text
      assert_includes @screen.notice, "WhatsApp przyjął żądanie usunięcia."
      assert_includes @screen.notice, "Wiadomość usunięto z EGK."
      assert_includes @screen.notice, "Nie potwierdzono usunięcia na pozostałych urządzeniach."
    end
    assert @hub.inbox.bookmarked?(@chat.key, "id-0")
    refute @hub.inbox.bookmarked?(@chat.key, "id-1")
    assert_equal [{ "op" => "delete", "account" => @chat.account.id, "chat" => @chat.id, "id" => "id-1",
      "delete_revision" => "2" * 32, "scope" => "me" }], @pipe.writes
    report = @hub.diagnostics.report
    assert_includes report, "delete_scope=me"
    refute_includes report, "Private-"
    refute_includes report, "2" * 32
    refute_includes report, @chat.account.id
  end

  def test_delete_selects_by_id_in_reverse_order_when_another_message_arrives
    @hub.define_singleton_method(:newest_first?) { true }
    @screen.consent = proc do
      latest = @items.last.with(id: "new", time: @items.last.time + 1, text: "Later")
      @screen.send(:update_history, Page.new(@items + [latest], nil))
      true
    end
    run_screen do |list|
      assert_equal %w[id-2 id-1 id-0], list.keys
      list.index = 0
      list.options_menu.shortcuts.fetch(:del).call
      assert_equal %w[new id-1 id-0], list.keys
    end
    assert_equal ["id-2"], @pipe.writes.map { |r| r["id"] }
  end

  def test_delete_rejects_a_session_change_during_confirmation
    @screen.consent = proc { Session.token = "new session"; true }
    run_screen { |list| list.options_menu.shortcuts.fetch(:del).call }
    assert_empty @pipe.writes
  end

  def test_delete_only_everyone_still_explains_the_consequences
    @pipe.messages.last["can_delete_me"] = false
    @screen.consent = proc { |prompt| @questions << prompt; false }
    run_screen do |list|
      list.index = 2
      list.options_menu.shortcuts.fetch(:del).call
      assert_nil @screen.matches
      assert_match(/u wszystkich/, @questions.fetch(0))
    end
    assert_empty @pipe.writes
  end

  def test_delete_whatsapp_history_anchor_keeps_older_messages_reachable
    @pipe.define_singleton_method(:call) do |data, token, **options|
      result = super(data, token, **options)
      result["cursor"] = messages.first["id"] if data["op"] == "history" && !messages.empty?
      result
    end
    run_screen do |list|
      list.index = 0
      list.options_menu.shortcuts.fetch(:del).call
      assert_equal "id-1", @screen.instance_variable_get(:@cursor)
      assert_includes list.keys, :older
    end
  end

  def test_explicit_everyone_keeps_a_marker_even_without_a_row_in_the_ack
    @pipe.messages = [@pipe.messages.last]
    @screen.choice = 1
    run_screen do |list|
      list.options_menu.choose(/^Usuń wiadomość$/)
      assert_match(/u wszystkich/, @questions.fetch(0))
      assert_equal ["id-2"], list.keys
      assert_includes list.options.first, "Wiadomość usunięta."
      refute_includes list.options.first, "Private"
      refute list.options_menu.shortcuts.key?(:del)
      refute list.options_menu.shortcuts.key?("o")
      refute list.options_menu.shortcuts.key?("c")
    end
    assert_equal ["everyone"], @pipe.writes.map { |r| r["scope"] }
  end

  def test_one_scope_still_confirms_no_scope_means_no_shortcut
    @pipe.messages[1].delete("delete_revision")
    @pipe.messages[2]["status"] = "PENDING"
    @screen.consent = proc { |q| @questions << q; false }
    run_screen do |list|
      list.index = 0
      list.options_menu.shortcuts.fetch(:del).call
      assert_nil @screen.matches
      assert_match(/tylko u Ciebie/, @questions.fetch(0))
      [1, 2].each do |i|
        list.index = i
        refute list.options_menu.shortcuts.key?(:del)
      end
    end
    assert_empty @pipe.writes
  end

  def test_esc_and_change_of_selection_during_confirmation
    run_screen do |list|
      list.index = 1
      @screen.choice = -1
      list.options_menu.shortcuts.fetch(:del).call
      assert_empty @questions
      @screen.choice = 1
      @screen.consent = proc { list.index = 0; true }
      list.options_menu.shortcuts.fetch(:del).call
      assert_equal 3, list.options.size
    end
    assert_empty @pipe.writes
  end

  def test_changed_revision_lost_permission_and_wrong_account_never_fall_back
    item = @items.last
    @pipe.messages.last["can_delete_everyone"] = false
    assert_equal [:me], @hub.delete_message_scopes(@chat, item)
    assert_raises(Failure) { @hub.delete_message(@chat, item, :everyone) }
    assert_raises(Failure) { @hub.delete_message(@chat, item, "me") }
    assert_raises(Failure) { @hub.delete_message(@chat.with(account: @chat.account.with(id: "other")), item, :me) }
    @pipe.messages.last["delete_revision"] = "a" * 32
    assert_raises(Failure) { @hub.delete_message(@chat, item, :me) }
    assert_empty @pipe.writes
  end

  def test_rechecks_after_confirmation_and_rejects_an_edited_message
    @screen.consent = proc { @pipe.messages.last["text"] = "Changed"; true }
    run_screen do |list|
      list.index = 2
      list.options_menu.shortcuts.fetch(:del).call
      assert_equal 3, list.options.size
    end
    assert_empty @pipe.writes
  end

  def test_mismatched_response_neither_retries_nor_removes_the_row
    @pipe.response = { "ok" => true, "id" => @items.last.id, "chat" => @chat.id,
      "account" => @chat.account.id, "scope" => "everyone" }
    run_screen do |list|
      list.index = 2
      list.options_menu.shortcuts.fetch(:del).call
      assert_equal @view.error_text(:uncertain), @screen.notice
      assert_equal 3, list.options.size
    end
    assert_equal ["me"], @pipe.writes.map { |r| r["scope"] }
  end

  def test_incoming_me_on_read_only_and_no_unverified_moderation
    chat = @chat.with(readonly: true)
    @hub.inbox.chats[chat.key] = chat
    @pipe.messages.first["can_delete_everyone"] = true
    item = @hub.history(chat).items.first
    assert_equal [:me], @hub.delete_message_scopes(chat, item)
    assert @hub.delete_message(chat, item, :me)
  end

  def test_delete_group_moderation_is_checked_on_demand_and_never_uses_me_as_a_fallback
    chat = @chat.with(group: true)
    @hub.inbox.chats[chat.key] = chat
    admin = false
    @pipe.define_singleton_method(:call) do |data, token, **options|
      if data["op"] == "delete_scopes"
        @requests << data
        next data.merge("ok" => true, "can_delete_me" => true, "can_delete_everyone" => admin)
      elsif data["op"] == "delete" && !admin && data["scope"] == "everyone"
        raise Communicator::Failure.new(:unsupported)
      end
      super(data, token, **options)
    end
    item = @hub.history(chat).items.first
    assert @hub.can_delete_message?(chat, item)
    refute @pipe.requests.any? { |r| r["op"] == "delete_scopes" }
    assert_equal [:me], @hub.delete_message_scopes(chat, item)
    admin = true
    assert_equal [:me, :everyone], @hub.delete_message_scopes(chat, item)
    admin = false
    assert_raises(Failure) { @hub.delete_message(chat, item, :everyone) }
    assert_empty @pipe.writes
    admin = true
    assert @hub.delete_message(chat, item, :everyone)
    assert_equal ["everyone"], @pipe.writes.map { |r| r["scope"] }
  end

  def test_batch_does_not_cross_profiles_and_cannot_repeat_an_id
    wrong = @chat.with(account: @chat.account.with(id: "other"))
    assert_raises(Failure) { @hub.delete_messages(wrong, @items, :me) }
    assert_raises(Failure) { @hub.delete_messages(@chat, [@items.last] * 2, :me) }
    assert_raises(Failure) { @hub.delete_messages(@chat, [], :me) }
    assert_empty @pipe.writes
  end

  def test_batch_does_not_use_a_disconnected_client
    @hub.disconnect
    @hub.configure(NETWORKS.keys, false, false)
    Communicator::FixtureClient.connect(@hub)
    chat = @hub.inbox.visible.find { |entry| entry.account.network == "whatsapp" }
    items = @hub.history(chat).items
    assert_operator items.size, :>, 1
    assert_equal({ me: items }, @hub.deletion_choices(chat, items))
    result = @hub.delete_messages(chat, items, :me)
    assert_nil result.reason
    assert_equal items.map(&:id), result.changes.keys
    assert_empty @hub.history(chat).items
    assert_empty @pipe.writes
  end
end
