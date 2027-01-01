module EltenAPI::Tasks
  class Busy < StandardError
  end
end

class MessageReadsTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sample"
    MenuSimulation.pages = []
    @host = Host.new(newest_first: false)
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    Communicator::FixtureClient.connect(@hub)
    @chat = @hub.inbox.visible.find { |chat| chat.account.network == "whatsapp" }
  end

  def unread
    @hub.inbox.chats.fetch(@chat.key).unread
  end

  def test_whatsapp_move_waits_for_dwell_before_tab_and_enter_reads_immediately
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list, editor = form.fields
      status = ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa")
      assert_equal "Wiadomość", editor.header
      assert list.item_state?(0, status)
      assert list.item_state?(1, status)
      list.trigger(:focus)
      clock = 2.8
      list.index = 0
      list.trigger(:move)
      12.times { clock += 0.25; form.timer.call }
      assert_equal 2, unread
      clock += 0.25
      form.timer.call
      @hub.tick
      assert_equal 1, unread
      list.trigger(:blur)
      form.index = editor
      clock = 8.0
      form.timer.call
      assert_equal 1, unread
      refute list.item_state?(0, status)
      assert list.item_state?(1, status)
      assert_equal [false, true], @hub.history(@chat).items.map(&:unread)
      form.index = list
      list.index = 1
      list.trigger(:focus)
      list.trigger(:select)
      @hub.tick
      assert_equal 0, unread
      refute list.item_state?(1, status)
      assert_equal "Jan", form.fields.first.header
      form.cancel_button.press
      assert_same list, form.fields.first
      refute list.options_menu.options.keys.any? { |title| title.start_with?("Oznacz") }
      list.options_menu.choose(/^Odpowiedz$/)
      assert_equal "Odpowiedź", editor.header
      assert_equal "", editor.text
      form.fields[-2].press
      assert_equal "Wiadomość", editor.header
      form.cancel_button.press
    end]
    thread.run
    assert_empty Form.steps
  end

  def test_explicit_whatsapp_reply_reads_the_quoted_message_before_the_timer
    thread = ThreadView.new(@hub, @view, @chat)
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      assert_equal 2, unread
      list.options_menu.choose(/^Odpowiedz$/)
      assert_equal [false, false], @hub.history(@chat).items.map(&:unread)
      form.cancel_button.press
    end]
    thread.run
    assert_match(/result=superseded point=read_timer .*trigger=menu_or_shortcut reason=explicit_read/, @hub.diagnostics.report)
  end

  def test_escape_before_dwell_ignores_the_final_form_timer
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      form.fields.first.trigger(:focus)
      clock = 2.9
      form.timer.call
      form.cancel_button.press
      # Elten's Form#update runs timers after processing the cancel button.
      clock = 3.1
      form.timer.call
    end]
    thread.run
    assert_equal 2, unread
    assert_match(/result=cancelled point=read_timer .*reason=thread_closed elapsed_ms=2900 remaining_ms=100/, @hub.diagnostics.report)
    assert_equal [true, true], @hub.history(@chat).items.map(&:unread)
  end

  def test_refresh_keeps_the_original_start_for_the_same_unchanged_message
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      clock = 2.9
      list.options_menu.choose(/^Odśwież wiadomości/)
      clock = 3.0
      form.timer.call
      assert_equal 2, unread
      clock = 3.25
      form.timer.call
      assert_equal [false, false], @hub.history(@chat).items.map(&:unread)
      form.cancel_button.press
    end]
    thread.run
    assert_match(/point=read_selection .*selection_path=preserved .*key_kept=true index_changed=false/, @hub.diagnostics.report)
    assert_match(/result=resumed point=read_timer .*reason=history_reload elapsed_ms=2900/, @hub.diagnostics.report)
    assert_equal 1, @hub.diagnostics.report.scan("result=start point=read_timer").size
  end

  def test_history_rebuild_identifies_the_selected_row_without_logging_its_key
    items = @hub.history(@chat).items
    earlier = items.first.with(id: "private-earlier", time: items.first.time - 1, unread: false)
    album = MediaGroup.from_bridge("attachments" => %w[a b].map { |token| { "kind" => "photo", "token" => token * 32 } })
    part = items.last.with(id: "private-album", attachment: album, text: "private-content")
    log = @hub.diagnostics
    log.mark_fragment
    timed_thread do |_form, list, tick|
      replace = lambda do |rows|
        @hub.instance_variable_set(:@live_page, Page.new(rows, nil))
        tick.call(1)
      end
      replace.call([earlier, *items])
      assert_equal items.last.id, list.keys.fetch(list.index)
      replace.call([earlier, items.first, part])
      assert_equal part.id, list.keys.fetch(list.index)
      # The matching album is no longer at the nearest index.
      later = items.last.with(id: "private-later", time: part.time + 1, mine: true, unread: false)
      replace.call([part.with(id: "private-new"), later])
      assert_equal "private-new", list.keys.fetch(list.index)
      replace.call([])
      assert_empty list.keys
      replace.call(items)
      assert_equal items.last.id, list.keys.fetch(list.index)
      tick.call(4)
      assert_equal 2, unread
    end
    rows = log.fragment.rows
    selections = rows.grep(/point=read_selection /)
    assert_equal %w[preserved nearest album lost latest], selections.map { |line| line[/ selection_path=(\w+)/, 1] }
    assert_includes selections[0], "row_before=message row_after=message key_kept=true index_changed=true"
    assert_includes selections[1], "row_before=message row_after=message key_kept=false index_changed=false"
    assert_includes selections[2], "key_kept=false index_changed=true"
    assert_includes selections[3], "row_before=message row_after=none"
    assert_includes selections[4], "row_before=none row_after=message"
    refute_match(/private-|a{32}|b{32}|reason=move|point=read_apply/, rows.join("\n"))
  end

  def test_moves_between_two_call_rows_are_distinct_but_repeated_timer_checks_are_silent
    message = direct_whatsapp
    now = message.time.to_i
    %w[a b].each_with_index do |token, index|
      @hub.calls.receive("whatsapp", { "id" => token * 32, "name" => "Private", "chat" => @chat.id,
        "event" => "call", "video" => false, "state" => "missed", "time" => now - 2 + index }, now)
    end
    @hub.diagnostics.mark_fragment
    timed_thread do |_form, list, tick|
      assert_equal message.id, list.keys.fetch(list.index)
      [0, 1].each do |index|
        assert_equal :call, list.keys[index].first
        list.index = index
        list.trigger(:move)
        tick.call(16)
      end
      @hub.calls.remove(["whatsapp"])
      tick.call(16)
      assert_equal [message.id], list.keys
      refute @pipe.requests.any? { |request| request["op"] == "read_message" }
    end
    rows = @hub.diagnostics.fragment.rows
    assert_equal 2, rows.grep(/point=read_timer .*reason=call_row .*read_event=move/).size
    assert_empty rows.grep(/point=read_timer .*reason=call_row .*read_event=timer/)
    assert_equal 1, rows.grep(/selection_path=lost row_before=call row_after=none/).size
    refute_match(/Private|a{32}|b{32}/, rows.join("\n"))
  end

  def test_delayed_check_keeps_elapsed_time_on_the_same_foreground_message
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      clock += 6.0
      form.timer.call
      @hub.tick
      assert_equal 0, unread
      form.cancel_button.press
    end]
    thread.run
    report = @hub.diagnostics.report
    assert_match(/result=resumed point=read_timer .*reason=gap .*gap_ms=6000/, report)
    assert_match(/point=read_timer .*reason=threshold elapsed_ms=6000/, report)
  end

  def test_cancelled_search_does_not_lose_the_start_or_send_a_receipt_inside_the_dialog
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    thread.define_singleton_method(:input_text) { |*, **| clock += 8.0; nil }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      clock = 1.0
      list.options_menu.shortcuts.fetch("f").call
      assert_equal 2, unread
      form.timer.call
      @hub.tick
      assert_equal 0, unread
      form.cancel_button.press
    end]
    thread.run
    report = @hub.diagnostics.report
    assert_match(/result=resumed point=read_timer .*action=message_search reason=operation_return elapsed_ms=9000/, report)
    assert_equal 1, report.scan("result=start point=read_timer").size
  end

  def test_sending_clears_only_the_target_and_ctrl_w_clears_a_later_reminder
    other = @hub.inbox.visible.first
    @hub.send_text(@chat, "Próba")
    @hub.refresh
    @chat = @hub.inbox.chats.fetch(@chat.key)
    last = @hub.history(@chat).items.last
    assert last.mine
    @hub.visit_message(@chat, last) { flunk }
    assert_equal 0, unread
    @hub.mark_unread(@chat)
    @chat = @hub.inbox.chats.fetch(@chat.key)
    assert_equal 1, unread
    menu = TestMenu.new
    InboxView.new(@view, @host).context_menu(menu, @chat.key) { |command| @view.chat_action(command) }
    menu.shortcuts.fetch("w").call
    assert_equal 0, unread
    refute @hub.history(@chat).items.any?(&:unread)
    assert_equal other, @hub.inbox.chats[other.key]
  end

  def direct_whatsapp
    @hub.disconnect
    @hub.configure(["whatsapp"], false, true)
    @pipe = WhatsAppTest::Pipe.new
    client = WhatsApp.new(@pipe, @hub.diagnostics)
    @hub.pair_whatsapp("12025550143", client) { true }
    @chat = @hub.inbox.visible.first
    @hub.history(@chat).items.first
  end

  def test_queued_read_uses_only_message_id_once
    message = direct_whatsapp
    results = []
    2.times { @hub.visit_message(@chat, message) { |ok| results << ok } }
    assert_equal 1, unread
    @hub.tick
    assert_equal [true], results
    assert_equal 0, unread
    assert_equal [{ "op" => "read_message", "chat" => @chat.id, "id" => "m1" }],
      @pipe.requests.select { |req| req["op"].start_with?("read") }
    log = @hub.diagnostics
    first = log.report.lines.find { |line| line.include?("result=queued action=message_read") }
    trace = log.operation(first[/ op=(\S+)/, 1]).join
    assert_includes trace, "result=start point=read_queue"
    assert_includes trace, "result=ok point=read_apply"
    refute_includes trace, "result=already_pending"
    assert_includes log.report, "result=already_pending action=message_read"
  end

  def test_queued_receipts_can_decrease_the_same_unread_count_twice
    first = direct_whatsapp
    second = first.with(id: "m2", text: "Next")
    @pipe.preview = "m2"
    @pipe.unread = 2
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read_message"
      @requests << data
      @unread = data["id"] == "m1" ? 1 : 0
      { "unread" => @unread }
    end
    @hub.refresh
    @chat = @hub.inbox.chats.fetch(@chat.key)
    results = []
    [first, second].each { |message| @hub.visit_message(@chat, message) { |ok| results << ok } }
    @hub.tick
    assert_equal 1, unread
    @hub.tick
    assert_equal 0, unread
    assert_equal [true, true], results
  end

  def test_late_receipt_preserves_a_higher_count_even_if_the_preview_has_not_changed
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.inbox.set_unread(@chat.key, 2)
    @hub.tick
    assert_equal 2, unread
  end

  def timed_thread
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    alerts = @alerts = []
    thread.define_singleton_method(:alert) { |text| alerts << text }
    thread.define_singleton_method(:now) { clock }
    @hub.define_singleton_method(:monotonic) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      tick = proc { |n| n.times { clock += 0.25; form.timer.call } }
      yield form, list, tick
      form.cancel_button.press
    end]
    thread.run
  end

  def test_receipt_is_processed_without_the_main_scene_extension_tick
    direct_whatsapp
    timed_thread do |_form, list, tick|
      list.trigger(:move)
      tick.call(14)
      assert_equal 0, unread
      refute list.item_state?(0, ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa"))
    end
    rows = InboxView.new(@view, @host).entries
    refute_match(/Nieprzeczytane/, rows.fetch(@chat.key))
    assert_equal ["m1"], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
  end

  def test_inactive_and_minimised_windows_cancel_reading_and_the_editor_cannot_restart_it
    direct_whatsapp
    timed_thread do |form, list, tick|
      tick.call(10)
      EltenWindow.active = false
      tick.call(18)
      EltenWindow.active = true
      EltenWindow.minimized = true
      tick.call(18)
      EltenWindow.minimized = false
      form.index = form.fields[1]
      tick.call(18)
      form.index = list
      tick.call(13)
      assert_equal 1, unread
      refute @pipe.requests.any? { |r| r["op"] == "read_message" }
      tick.call(3)
      assert_equal 0, unread
    end
    %w[inactive_window minimized editor].each do |cause|
      assert_equal 1, @hub.diagnostics.report.lines.grep(/point=read_timer .*reason=#{cause}\b/).size
    end
  ensure
    EltenWindow.active = true
    EltenWindow.minimized = false
  end

  def test_tab_to_the_reply_field_keeps_the_receipt_on_the_selected_incoming_message
    direct_whatsapp
    timed_thread do |form, list, tick|
      tick.call(10)
      list.trigger(:blur)
      editor = form.fields[1]
      form.index = editor
      editor.set_text("private-draft")
      tick.call(2)
      assert_equal 1, unread
      refute @pipe.requests.any? { |request| request["op"] == "read_message" }
      tick.call(2)
      assert_equal 0, unread
      assert_same editor, form.fields[form.index]
      assert_equal "private-draft", editor.text
      form.index = list
      list.trigger(:focus)
      tick.call(20)
    end
    assert_equal ["m1"], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
    report = @hub.diagnostics.report
    assert_match(/result=pending point=read_timer .*reason=list_blur elapsed_ms=2500/, report)
    assert_match(/reason=threshold elapsed_ms=3250 .*focused=false/, report)
    refute_includes report, "private-draft"
  end

  def test_opening_directly_in_the_composer_does_not_arm_the_default_row
    direct_whatsapp
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list, editor = form.fields
      assert_same editor, form.fields[form.index]
      20.times { clock += 0.25; form.timer.call }
      assert_equal 1, unread
      refute @pipe.requests.any? { |request| request["op"] == "read_message" }
      form.index = list
      list.trigger(:focus)
      12.times { clock += 0.25; form.timer.call }
      assert_equal 1, unread
      2.times { clock += 0.25; form.timer.call }
      assert_equal 0, unread
      form.cancel_button.press
    end]
    thread.run(reply: true)
  end

  def test_changed_text_while_typing_cannot_inherit_the_old_timer
    items = @hub.history(@chat).items
    timed_thread do |form, list, tick|
      tick.call(10)
      list.trigger(:blur)
      form.index = form.fields[1]
      updated = [items.first, items.last.with(text: "private-replacement")]
      @hub.instance_variable_set(:@live_page, Page.new(updated, nil))
      tick.call(20)
      assert_equal 2, unread
      assert_match(/reason=content_changed elapsed_ms=2750/, @hub.diagnostics.report)
      refute_includes @hub.diagnostics.report, "private-replacement"
      form.index = list
      list.trigger(:focus)
      tick.call(12)
      assert_equal 2, unread
      tick.call(1)
      @hub.tick
      assert_equal 0, unread
    end
  end

  def test_own_last_message_is_a_read_boundary_before_dwell
    @hub.send_text(@chat, "Próba")
    @chat = @hub.inbox.chats.fetch(@chat.key)
    timed_thread do |_form, list, tick|
      assert_equal 2, list.index
      tick.call(12)
      assert_equal 0, unread
      tick.call(1)
      assert_equal 0, unread
      refute @hub.history(@chat).items.any?(&:unread)
    end
  end

  def test_status_refresh_and_one_delayed_timer_tick_do_not_erase_reading_time
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      items = @hub.history(@chat).items
      clock = 1.5
      @hub.instance_variable_set(:@live_page, Page.new(items.map { |m| m.with(sender: "Pełna nazwa") }, nil))
      form.timer.call
      clock = 3.0
      form.timer.call
      assert_equal 2, unread
      clock = 3.25
      form.timer.call
      @hub.tick
      assert_equal 0, unread
      form.cancel_button.press
    end]
    thread.run
  end

  def test_direct_whatsapp_uses_own_selected_id_with_a_partial_history
    direct_whatsapp
    @pipe.messages = [{ "id" => "out", "time" => 1720000000, "text" => "Test", "mine" => true }]
    @pipe.summary = { "last_mine" => true }
    @pipe.preview = nil
    @hub.refresh
    @chat = @hub.inbox.chats.fetch(@chat.key)
    timed_thread do |_form, _list, tick|
      tick.call(15)
      assert_equal 0, unread
    end
    assert_equal ["out"], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
  end

  def test_late_receipt_keeps_new_message_in_the_list_and_unread
    first = direct_whatsapp
    timed_thread do |_form, list, tick|
      tick.call(13)
      next_item = first.with(id: "m2", text: "Nowa")
      @pipe.preview = "m2"
      @pipe.unread = 1
      @hub.inbox.replace(Snapshot.new([@chat.with(preview: "m2")], [], false))
      @hub.instance_variable_set(:@live_page, Page.new([first, next_item], nil))
      tick.call(1)
      assert_equal ["m1", "m2"], list.keys
      assert_equal 1, unread
      status = ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa")
      refute list.item_state?(0, status)
      assert list.item_state?(1, status)
    end
  end

  def test_failed_whatsapp_chat_marker_keeps_the_chat_unread_after_a_confirmed_receipt
    direct_whatsapp
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read_message"
      @requests << data
      { "unread" => 0, "sync_failed" => true, "retry_marker" => true }
    end
    timed_thread do |_form, list, tick|
      tick.call(14)
      assert_equal ["Nie udało się zsynchronizować odczytu."], @alerts
      assert_equal 1, unread
      refute list.item_state?(0, ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa"))
      assert_equal [nil, true], @pipe.requests.select { |r| r["op"] == "read_message" }.map { |r| r["value"] }
    end
  end

  def test_failed_background_receipt_is_not_announced_or_retried_on_every_tick
    direct_whatsapp
    timed_thread do |_form, list, tick|
      tick.call(13)
      task = @hub.instance_variable_get(:@read_task)
      task.define_singleton_method(:take) { Struct.new(:error, :value).new(Communicator::Failure.new(:timeout), nil) }
      @pipe.unread = 1
      EltenWindow.active = false
      tick.call(20)
      assert_empty @alerts
      assert list.item_state?(0, ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa"))
      assert_equal 1, unread
      assert_equal 1, @pipe.requests.count { |r| r["op"] == "read_message" }
    end
  ensure
    EltenWindow.active = true
  end

  def read_from_menu
    notices = []
    @view.define_singleton_method(:alert) { |text| notices << text }
    menu = TestMenu.new
    InboxView.new(@view, @host).context_menu(menu, @chat.key) { |command| @view.dispatch(command) }
    menu.shortcuts.fetch("w").call
    assert_equal 1, notices.size
    notices.first
  end

  def test_ctrl_w_keeps_and_announces_remaining_count_reported_by_the_bridge
    direct_whatsapp
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next { "unread" => 2 } if data["op"] == "read"
      super(data, token, **options)
    end
    assert_equal "Nadal nieprzeczytane. 2.", read_from_menu
    assert_equal 2, unread
  end

  def test_ctrl_w_needs_confirmation_for_the_selected_message_and_sync
    direct_whatsapp
    answers = [{}, { "unread" => 0, "sync_failed" => true }, { "unread" => 0, "id" => "other" },
      { "unread" => 0, "id" => "m1" }]
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next answers.shift if data["op"] == "read"
      super(data, token, **options)
    end
    assert_match(/Brak potwierdzenia/, read_from_menu)
    assert_equal 1, unread
    assert_match(/zsynchronizować/, read_from_menu)
    assert_equal 1, unread
    assert_match(/zmieniła się/, read_from_menu)
    assert_equal 1, unread
    assert_equal "Oznaczono jako przeczytaną.", read_from_menu
    assert_equal 0, unread
    assert_empty answers
  end

  def test_failed_sync_does_not_turn_a_reminder_into_a_new_arrival
    direct_whatsapp
    @hub.inbox.set_unread(@chat.key, 1, reminder: true)
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next { "unread" => 1, "sync_failed" => true } if data["op"] == "read"
      super(data, token, **options)
    end
    assert_match(/zsynchronizować/, read_from_menu)
    assert @hub.inbox.chats.fetch(@chat.key).reminder
  end

  def test_ctrl_w_does_not_confirm_a_new_arrival_during_the_request
    direct_whatsapp
    inbox, newer = @hub.inbox, @chat.with(preview: "m2")
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next super(data, token, **options) unless data["op"] == "read"
      inbox.replace(Communicator::Snapshot.new([newer], [], false))
      { "unread" => 0 }
    end
    assert_match(/zmieniła się/, read_from_menu)
    assert_equal newer, inbox.chats[@chat.key]
  end

  def test_whole_inbox_does_not_count_an_unconfirmed_sync_as_read
    direct_whatsapp
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next { "unread" => 0, "sync_failed" => true } if data["op"] == "read"
      super(data, token, **options)
    end
    @view.confirmation = true
    results = []
    @view.define_singleton_method(:alert) { |text| results << text }
    @view.dispatch(:read_all)
    assert_equal 1, unread
    assert_includes results.last, "bez potwierdzenia. 1."
  end

  def test_own_last_message_and_manual_reminders_are_not_new_sounds_or_receipts
    direct_whatsapp
    @hub.configure(["whatsapp"], true, true, unread_sound: true)
    @hub.inbox.filter = :unread
    @pipe.preview = nil
    @pipe.unread = 2
    @pipe.summary = { "last_mine" => true, "last_status" => "DELIVERED" }
    @hub.refresh
    status = ListBox.item_status("listbox_itemnew", "", "")
    widget = InboxWidget.new(@view, @host)
    context = Struct.new(:state, :current_control).new({}, nil)
    list = context.current_control = widget.control(context)
    assert_equal [@chat.key], list.keys
    assert_includes list.options.first, "Nieprzeczytane w rozmowie. 2"
    refute list.item_state?(0, status)
    @pipe.unread = 1
    @pipe.summary["marked_unread"] = true
    @pipe.messages = [{ "id" => "mine", "time" => 1720000000, "text" => "Test", "mine" => true }]
    @hub.refresh
    @chat = @hub.inbox.chats.fetch(@chat.key)
    assert @chat.reminder
    assert_same list, widget.control(context)
    assert_includes list.options.first, "Oznaczona jako nieprzeczytana"
    refute list.item_state?(0, status)
    timed_thread { |_, _, tick| tick.call(18) }
    refute @pipe.requests.any? { |request| request["op"].start_with?("read") }
    assert_equal 1, unread
    @pipe.summary = { "last_mine" => false }
    @pipe.preview = "m2"
    @hub.refresh
    assert_same list, widget.control(context)
    assert list.item_state?(0, status)
    assert_includes list.options.first, "Nieprzeczytane 1"
  end

  def test_answer_does_not_clear_an_explicit_reminder_or_a_count_without_a_boundary
    @hub.mark_read(@chat, @chat.preview)
    @chat = @hub.inbox.chats.fetch(@chat.key)
    @hub.mark_unread(@chat)
    @chat = @hub.inbox.chats.fetch(@chat.key)
    @hub.send_text(@chat, "Test")
    assert_equal 1, unread
    assert @hub.inbox.chats.fetch(@chat.key).reminder
    @hub.refresh
    assert @hub.inbox.chats.fetch(@chat.key).reminder
    assert_equal "Oznaczono jako przeczytaną.", read_from_menu
    assert_equal 0, unread
    unknown = @chat.with(preview: nil, last_mine: true, reminder: false)
    @hub.inbox.replace(Snapshot.new([unknown], [], false))
    @hub.inbox.sent(unknown)
    assert_equal 1, unread
  end

  def test_first_message_after_empty_history_starts_its_own_timer
    direct_whatsapp
    @pipe.messages = []
    timed_thread do |_form, list, tick|
      assert_empty list.keys
      @pipe.messages = nil
      tick.call(2)
      assert_equal ["m1"], list.keys
      tick.call(11)
      assert_equal 1, unread
      tick.call(4)
      assert_equal 0, unread
    end
  end

  def test_receipt_after_leaving_thread_updates_open_inbox_without_extension_tick
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { |ok| assert ok }
    Form.steps = [proc do |form|
      list = form.fields.first
      3.times { form.timer.call }
      assert_equal 0, unread
      refute_match(/Nieprzeczytane/, list.options.first)
      form.cancel_button.press
    end]
    InboxView.new(@view, @host).run
  end

  def test_late_receipt_does_not_clear_a_newer_unread_in_the_same_second
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { |ok| assert ok }
    newer = @chat.with(preview: "m2", unread: 1)
    @hub.inbox.replace(Snapshot.new([newer], [], false))
    @pipe.preview = "m2"
    @pipe.unread = 1
    2.times { @hub.tick }
    assert_equal 1, unread
    assert_equal ["m1"], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
  end

  def test_discarded_task_does_not_disconnect_whatsapp_or_clear_drafts
    message = direct_whatsapp
    @hub.save_draft(@chat.key, "Szkic")
    results = []
    @hub.visit_message(@chat, message) { |ok| results << ok }
    task = @hub.instance_variable_get(:@read_task)
    task.define_singleton_method(:take) { nil }
    @hub.tick
    assert @hub.whatsapp?
    assert_equal "Szkic", @hub.drafts[@chat.key]
    assert_equal [false], results
    assert_equal 1, unread
  end

  def test_worker_limit_defers_only_the_not_yet_started_receipt
    message = direct_whatsapp
    results = []
    tasks = EltenAPI::Tasks
    start = tasks.method(:start)
    begin
      tasks.define_singleton_method(:start) { |**| raise EltenAPI::Tasks::Busy }
      @hub.visit_message(@chat, message) { |ok| results << ok }
      assert_equal 1, unread
      assert_empty results
    ensure
      tasks.define_singleton_method(:start, start)
    end
    3.times { @hub.tick }
    assert_equal [true], results
    assert_equal 0, unread
    assert_equal 1, @pipe.requests.count { |r| r["op"] == "read_message" }
  end

  def two_unread_whatsapp_messages(group: false)
    direct_whatsapp
    @pipe.messages = %w[m1 m2].map.with_index do |id, index|
      { "id" => id, "sender" => "Jan", "time" => 1720000000 + (group ? 0 : index),
        "text" => "Wpis #{index}", "mine" => false, "unread" => true }
    end
    @pipe.preview = "m2"
    @pipe.unread = 2
    @pipe.summary = { "group" => group }
    @pipe.define_singleton_method(:call) do |data, token, **options|
      unless data.fetch("op") == "read_message"
        result = super(data, token, **options)
        result["cursor"] = "page-before" if group && data["op"] == "history"
        next result
      end
      @requests << data
      index = @messages.index { |row| row["id"] == data.fetch("id") }
      @messages.take(index + 1).each { |row| row["unread"] = false }
      @unread = @messages.count { |row| row["unread"] }
      { "unread" => @unread }
    end
    @hub.refresh
    @chat = @hub.inbox.chats.fetch(@chat.key)
  end

  def test_group_auto_read_uses_the_first_form_update_after_three_seconds
    two_unread_whatsapp_messages(group: true)
    @hub.configure(["whatsapp"], true, false, unread_only: ["whatsapp"], hide_empty_widget: true)
    widget = InboxWidgetTest::Extension.new
    @host.define_singleton_method(:registration) { widget }
    InboxWidget.new(@view, @host).register(widget)
    assert widget.visible?
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      assert_equal "m2", list.keys.fetch(list.index)
      assert_includes list.keys, :older
      clock = 3.0
      form.timer.call
      refute @pipe.requests.any? { |r| r["op"] == "read_message" }
      clock = 3.015
      form.frame.call
      form.cancel_button.press
    end]
    thread.run
    widget.timer.call
    assert_equal 1, widget.refreshes
    assert_equal %w[m2], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
    assert_equal 0, unread
    refute widget.visible?
    @hub.refresh
    refute widget.visible?
    assert_match(/reason=threshold elapsed_ms=3015/, @hub.diagnostics.report)
  end

  def test_group_ctrl_w_reads_only_to_the_selected_id_in_both_orders
    [true, false].each do |newest_first|
      two_unread_whatsapp_messages(group: true)
      @hub.configure(["whatsapp"], false, true, newest_first: newest_first)
      timed_thread do |_form, list, tick|
        assert_equal (newest_first ? ["m2", "m1"] : ["m1", "m2"]), list.keys.take(2)
        stale = list.options_menu.shortcuts.fetch("w")
        list.index = list.keys.index(:older)
        list.trigger(:move)
        refute list.options_menu.shortcuts.key?("w")
        list.index = list.keys.index("m1")
        list.trigger(:move)
        stale.call
        refute @pipe.requests.any? { |r| r["op"] == "read_message" }
        menu = list.options_menu
        assert_same menu.options.fetch("Oznacz wiadomości do tej włącznie jako przeczytane"), menu.shortcuts.fetch("w")
        menu.shortcuts.fetch("w").call
        menu.shortcuts.fetch("w").call
        tick.call(1)
        assert_equal 1, unread
        assert_equal [false, true], @pipe.messages.map { |m| m["unread"] }
        refute list.options_menu.shortcuts.key?("w")
        tick.call(15)
        assert_equal 1, unread
      end
      assert_equal %w[m1], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
      refute @pipe.requests.any? { |r| r["op"] == "read" }
      assert_match(/action=message_read .*trigger=menu_or_shortcut .*through=1/, @hub.diagnostics.report)
    end
  end

  def test_lingering_on_last_message_reads_the_entire_prefix_once
    two_unread_whatsapp_messages
    timed_thread do |_form, list, tick|
      tick.call(18)
      assert_equal 0, unread
      assert_equal [false, false], @pipe.messages.map { |m| m["unread"] }
      2.times { |i| refute list.item_state?(i, ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa")) }
      list.index = 0
      list.trigger(:move)
      tick.call(18)
      assert_equal 0, unread
    end
    assert_equal %w[m2], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
    refute @pipe.requests.any? { |r| r["op"] == "read" }
  end

  def test_completed_read_survives_resolution_of_whatsapp_contact_name
    message = direct_whatsapp
    results = []
    @hub.visit_message(@chat, message) { |ok| results << ok }
    renamed = @chat.with(title: "Nowa nazwa kontaktu")
    @hub.inbox.replace(Snapshot.new([renamed], [], false))
    @hub.tick
    assert_equal [true], results
    assert_equal 0, unread
    assert_equal 1, @pipe.requests.count { |req| req["op"] == "read_message" }
  end

  def test_completed_read_cannot_move_to_another_whatsapp_account
    message = direct_whatsapp
    results = []
    @hub.visit_message(@chat, message) { |ok| results << ok }
    account = @chat.account.with(id: "different")
    replacement = @chat.with(account: account)
    @hub.inbox.replace(Snapshot.new([replacement], [], false))
    @hub.tick
    assert_empty results
    assert_equal 1, @hub.inbox.chats.fetch(replacement.key).unread
  end

  def update_while_on_older_row(restart:)
    items = @hub.history(@chat).items
    timed_thread do |_form, list, tick|
      @hub.instance_variable_set(:@live_page, Page.new(items, "private-cursor"))
      tick.call(2)
      list.index = list.keys.index(:older)
      list.trigger(:move)
      tick.call(6)
      updated = yield(items)
      items.zip(updated) do |before, after|
        @hub.thread_source(@chat.key).update_message(@chat, before) { after } if before != after
      end
      @hub.instance_variable_set(:@live_page, Page.new(updated, "private-cursor"))
      tick.call(5)
      assert_equal :older, list.keys.fetch(list.index)
      assert_equal 2, unread
      list.index = list.keys.index(items.last.id)
      list.trigger(:move)
      if restart
        tick.call(12)
        assert_equal 2, unread
      end
      tick.call(1)
      @hub.tick
      assert_equal 0, unread
    end
    @hub.diagnostics.report
  end

  def test_updating_another_row_while_on_older_keeps_the_original_message_timer
    report = update_while_on_older_row(restart: false) { |items| [items.first.with(text: "other edit"), items.last] }
    assert_match(/reason=threshold elapsed_ms=3500/, report)
    assert_equal 1, report.scan("result=start point=read_timer").size
  end

  def test_editing_the_watched_row_while_on_older_requires_a_fresh_selection_and_delay
    report = update_while_on_older_row(restart: true) { |items| [items.first, items.last.with(text: "own edit")] }
    assert_match(/reason=content_changed elapsed_ms=2250/, report)
    assert_match(/reason=threshold elapsed_ms=3250/, report)
    assert_equal 2, report.scan("result=start point=read_timer").size
  end

  def test_changed_text_gets_its_own_reading_time
    clock = 0.0
    thread = ThreadView.new(@hub, @view, @chat)
    thread.define_singleton_method(:now) { clock }
    Form.steps = [proc do |form|
      list = form.fields.first
      list.trigger(:focus)
      11.times { clock += 0.25; form.timer.call }
      items = @hub.history(@chat).items
      items[-1] = items.last.with(text: "Zmieniony tekst")
      @hub.instance_variable_set(:@live_page, Page.new(items, nil))
      clock += 0.25
      form.timer.call
      assert_match(/Zmieniony tekst/, list.options.last)
      assert_equal 2, unread
      13.times { clock += 0.25; form.timer.call }
      @hub.tick
      assert_equal 0, unread
      form.cancel_button.press
    end]
    thread.run
    assert_match(/result=cancelled point=read_timer .*reason=content_changed elapsed_ms=3000/, @hub.diagnostics.report)
    refute_includes @hub.diagnostics.report, "Zmieniony tekst"
  end

  def test_ctrl_w_cannot_mark_an_incoming_message_missing_from_the_inbox
    direct_whatsapp
    @pipe.preview = nil
    @hub.refresh
    chat = @hub.inbox.chats.fetch(@chat.key)
    assert_nil chat.preview
    command = ChatCommand.new(:read, chat, @hub.generation)
    assert_raises(Failure) { @view.chat_action(command) }
    assert_equal 1, unread
    refute @pipe.requests.any? { |request| request["op"] == "read" }
  end

  def test_session_change_discards_pending_results
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { flunk }
    Session.token = "other"
    @hub.tick
    refute @hub.connected?
    assert_empty @hub.inbox.chats
  end

  def test_beeper_needs_explicit_sender_and_unread_state
    api = FixtureAPI.new
    token = EltenAPI::Tasks::CancellationToken.new
    provider = Beeper.new(api)
    path = "chats/%21r%2F1%3Ahost"
    chat = provider.snapshot(["messenger"], 40, token).chats.first
    known = api.message.merge("isUnread" => true)
    unknown = [api.message, known.except("isSender"), known.merge("isSender" => true)]
    unknown.each do |row|
      api.data[path + "/messages"]["items"] = [row]
      refute provider.history(chat, nil, token).items.first.unread
    end
    api.data[path + "/messages"]["items"] = [known]
    marked = provider.history(chat, nil, token).items.first
    assert marked.unread
    unknown.each do |row|
      api.data[path + "/messages/m1"] = row
      assert_raises(Failure) { provider.read_message(chat, marked, token) }
    end
    assert_empty api.requests.filter_map(&:last)
  end

  def test_beeper_rechecks_partial_reads_when_a_message_arrives
    token = EltenAPI::Tasks::CancellationToken.new
    api = FixtureAPI.new
    provider = Beeper.new(api)
    path = "chats/%21r%2F1%3Ahost"
    rows = (1..3).map do |number|
      msg = api.message.merge("id" => "m#{number}", "isUnread" => true,
        "timestamp" => "2026-01-02T18:2#{number}:00.000Z")
      api.data[path + "/messages/m#{number}"] = msg
    end
    show = proc do |count|
      api.data[path] = api.chat.merge("preview" => rows[count - 1], "unreadCount" => count)
      api.data["chats?accountIDs=id&limit=40"]["items"] = [api.data[path]]
      api.data[path + "/messages"]["items"] = rows.take(count)
      provider.snapshot(["messenger"], 40, token).chats.first
    end
    chat = show.call(2)
    assert_equal 1, provider.read_message(chat, provider.history(chat, nil, token).items.first, token)
    chat = show.call(3)
    messages = provider.history(chat, nil, token).items
    assert_equal [false, true, true], messages.map(&:unread)
    assert_equal 1, provider.read_message(chat, messages[1], token)
    assert_equal %w[m1 m2], api.requests.filter_map(&:last).map { |body| body.fetch("messageID") }
    assert_equal 0, provider.read_message(chat, messages.last, token)
    assert_equal %w[m1 m2 m3], api.requests.filter_map(&:last).map { |body| body.fetch("messageID") }
  end

  def test_beeper_does_not_double_count_partial_reads_from_another_device
    token = EltenAPI::Tasks::CancellationToken.new
    api = FixtureAPI.new
    provider = Beeper.new(api)
    path = "chats/%21r%2F1%3Ahost"
    first = api.message.merge("isUnread" => true)
    second = first.merge("id" => "m2", "timestamp" => "2026-01-02T18:21:00.000Z")
    last = first.merge("id" => "m3", "timestamp" => "2026-01-02T18:22:00.000Z")
    api.data[path] = api.chat.merge("preview" => last, "unreadCount" => 3)
    api.data["chats?accountIDs=id&limit=40"]["items"] = [api.data[path]]
    api.data[path + "/messages"]["items"] = [last, second, first]
    api.data[path + "/messages/m2"] = second
    chat = provider.snapshot(["messenger"], 40, token).chats.first
    target = provider.history(chat, nil, token).items[1]
    api.data[path]["unreadCount"] = 2
    assert_equal 1, provider.read_message(chat, target, token, through: %w[m1 m2])
    assert_equal 1, provider.snapshot(["messenger"], 40, token).chats.first.unread
    assert_equal [[path + "/read", { "messageID" => "m2" }]], api.requests.select(&:last)
  end

  def test_beeper_visiting_the_last_message_reads_the_whole_conversation
    token = EltenAPI::Tasks::CancellationToken.new
    api = FixtureAPI.new
    provider = Beeper.new(api)
    path = "chats/%21r%2F1%3Ahost"
    first = api.message.merge("isUnread" => true)
    last = first.merge("id" => "m2", "timestamp" => "2026-01-02T18:21:00.000Z")
    api.data[path] = api.chat.merge("preview" => last, "unreadCount" => 2)
    api.data["chats?accountIDs=id&limit=40"]["items"] = [api.data[path]]
    api.data[path + "/messages"]["items"] = [last, first]
    api.data[path + "/messages/m1"] = first
    api.data[path + "/messages/m2"] = last
    chat = provider.snapshot(["messenger"], 40, token).chats.first
    messages = provider.history(chat, nil, token).items
    assert_equal [true, true], messages.map(&:unread)
    assert_equal 0, provider.read_message(chat, messages.last, token)
    assert_equal 0, provider.snapshot(["messenger"], 40, token).chats.first.unread
    refute provider.history(chat, nil, token).items.any?(&:unread)
    assert_equal [[path + "/read", { "messageID" => "m2" }]], api.requests.select(&:last)
  end

  def test_beeper_read_before_own_reply_survives_a_stale_list_but_not_a_new_preview
    token = EltenAPI::Tasks::CancellationToken.new
    path = "chats/%21r%2F1%3Ahost"
    [false, true].each do |with_count|
      api = FixtureAPI.new
      provider = Beeper.new(api)
      incoming = api.message.merge("isUnread" => true)
      reply = incoming.merge("id" => "out", "isSender" => true, "isUnread" => false,
        "timestamp" => "2026-01-02T18:21:00.000Z")
      row = api.data[path] = api.chat.merge("preview" => reply)
      api.data["chats?accountIDs=id&limit=40"]["items"] = [row]
      api.data[path + "/messages"]["items"] = [reply, incoming]
      api.data[path + "/messages/m1"] = incoming
      api.data["POST " + path + "/read"] = row.merge("unreadCount" => 0) if with_count
      latest = -> { provider.snapshot(["messenger"], 40, token).chats.first }
      chat = latest.call
      assert chat.last_mine
      assert_equal 1, chat.unread
      message = provider.history(chat, nil, token).items.first
      assert message.unread
      assert_empty api.requests.select(&:last)
      assert_equal 0, provider.read_message(chat, message, token)
      assert_equal 0, latest.call.unread
      refute provider.history(chat, nil, token).items.any?(&:unread)
      assert_equal 0, provider.read_message(chat, message, token)
      assert_equal [[path + "/read", { "messageID" => "m1" }]], api.requests.select(&:last)

      # Timestamps can be equal, and Chat#preview only holds incoming IDs.
      row["preview"] = reply.merge("id" => "another-reply")
      assert_equal 1, latest.call.unread
      row["preview"] = incoming.merge("id" => "m2", "timestamp" => reply["timestamp"])
      assert_equal 1, latest.call.unread
    end
  end

  def test_beeper_remote_read_or_manual_reminder_retires_the_local_receipt
    token = EltenAPI::Tasks::CancellationToken.new
    path = "chats/%21r%2F1%3Ahost"
    [false, true].each do |reminder|
      api = FixtureAPI.new
      provider = Beeper.new(api)
      incoming = api.message.merge("isUnread" => true)
      row = api.data[path] = api.chat.merge("preview" => incoming)
      api.data["chats?accountIDs=id&limit=40"]["items"] = [row]
      api.data[path + "/messages"]["items"] = [incoming]
      api.data[path + "/messages/m1"] = incoming
      latest = -> { provider.snapshot(["messenger"], 40, token).chats.first }
      chat = latest.call
      message = provider.history(chat, nil, token).items.first
      assert_equal 0, provider.read_message(chat, message, token)
      assert_equal 0, latest.call.unread
      row.merge!("unreadCount" => 0, "isMarkedUnread" => reminder)
      expected = reminder ? 1 : 0
      assert_equal expected, latest.call.unread
      assert_equal expected, provider.read_message(chat, message, token)
      row.merge!("unreadCount" => 1, "isMarkedUnread" => false)
      assert_equal 1, latest.call.unread
      assert_equal [[path + "/read", { "messageID" => "m1" }]], api.requests.select(&:last)
    end
  end

  def test_beeper_remote_zero_applies_to_older_rows_but_not_to_concurrent_arrivals
    token = EltenAPI::Tasks::CancellationToken.new
    path = "chats/%21r%2F1%3Ahost"
    api = FixtureAPI.new
    provider = Beeper.new(api)
    older = api.message.merge("isUnread" => true)
    last = older.merge("id" => "m2", "timestamp" => "2026-01-02T18:21:00.000Z", "isUnread" => false)
    row = api.data[path] = api.chat.merge("unreadCount" => 0, "preview" => last)
    api.data["chats?accountIDs=id&limit=40"]["items"] = [row]
    messages = api.data[path + "/messages"]["items"] = [last, older]
    chat = provider.snapshot(["messenger"], 40, token).chats.first
    page = provider.history(chat, nil, token)
    assert_equal :all, page.read_through
    refute page.items.any?(&:unread)
    row.delete("unreadCount")
    assert_nil provider.history(chat, nil, token).read_through
    row.merge!("unreadCount" => 0, "preview" => last.merge("isUnread" => true))
    assert_nil provider.history(chat, nil, token).read_through
    row["preview"] = last
    messages.unshift(last.merge("id" => "m3", "isUnread" => true))
    page = provider.history(chat, nil, token)
    assert_nil page.read_through
    assert page.items.find { |message| message.id == "m3" }.unread
    assert_empty api.requests.select(&:last)
  end

  def test_beeper_only_infers_a_local_read_from_a_verified_sent_reply_and_complete_prefix
    token = EltenAPI::Tasks::CancellationToken.new
    path = "chats/%21r%2F1%3Ahost"
    api = FixtureAPI.new
    provider = Beeper.new(api)
    incoming = api.message.merge("isUnread" => true)
    reply = incoming.merge("id" => "out", "timestamp" => "2026-01-02T18:21:00.000Z",
      "isSender" => true, "isUnread" => false, "sendStatus" => { "status" => "SUCCESS" })
    row = api.data[path] = api.chat.merge("preview" => reply)
    api.data["chats?accountIDs=id&limit=40"]["items"] = [row]
    messages = api.data[path + "/messages"]["items"] = [reply, incoming]
    latest = -> { provider.snapshot(["messenger"], 40, token).chats.first }
    chat = latest.call
    page = provider.history(chat, nil, token)
    assert_nil page.read_through
    refute page.items.any?(&:unread)
    assert_equal 0, latest.call.unread
    row["isMarkedUnread"] = true
    assert_equal 1, latest.call.unread
    assert provider.history(chat, nil, token).items.first.unread
    row["isMarkedUnread"] = false
    [nil, "PENDING", "FAIL_RETRIABLE", "FAIL_PERMANENT"].each do |status|
      messages[0] = reply.merge("sendStatus" => status && { "status" => status })
      assert provider.history(chat, nil, token).items.first.unread
      assert_equal 1, latest.call.unread
    end
    messages[0] = reply
    row["unreadCount"] = 2
    assert provider.history(chat, nil, token).items.first.unread
    assert_equal 2, latest.call.unread
    row["unreadCount"] = 1
    messages[1] = incoming.merge("timestamp" => reply["timestamp"])
    assert provider.history(chat, nil, token).items.any?(&:unread)
    assert_equal 1, latest.call.unread
    assert_empty api.requests.select(&:last)
  end
end
