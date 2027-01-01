class WhatsAppHistoryTest < Minitest::Test
  include Communicator

  class Pipe < WhatsAppTest::Pipe
    attr_accessor :fields, :reject, :cursor, :pages, :recovered
    attr_reader :timeout

    def call(data, token, **options)
      case data.fetch("op")
      when "snapshot" then super.merge(fields || {})
      when "history"
        result = super
        pages ? pages.fetch(data["cursor"]) : result.merge("cursor" => cursor)
      when "older", "recover_unread"
        token.raise_if_cancelled!
        @requests << data
        @timeout = options.fetch(:timeout)
        raise Communicator::Failure.new(reject) if reject
        self.messages = [recovered] if data["op"] == "recover_unread" && recovered
        { "ok" => true }
      else super
      end
    end
  end

  def setup
    Session.token = "sample"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["whatsapp"], false, true, newest_first: false)
    @pipe = Pipe.new
    @pipe.unread = 0
    @pipe.preview = nil
    @view = View.new(@host)
    @inbox = InboxView.new(@view, @host)
    @client = WhatsApp.new(@pipe, @hub.diagnostics)
  end

  def resume
    @hub.pair_whatsapp(nil, @client, restore: true)
    @chat = @hub.inbox.visible.first
  end

  def stages(name)
    @hub.diagnostics.entries.select { |e| e.stage == name }.map(&:result)
  end

  def requests
    @pipe.requests.select { |data| data["op"] == "older" }
  end

  def test_empty_recovery_states_and_repeated_cache_failure
    @pipe.fields = { "items" => [], "recovery" => "pending", "cache_error" => true }
    resume
    assert_match(/Trwa odtwarzanie/, @inbox.entries.fetch(:refresh))
    @pipe.fields["recovery"] = "failed"
    3.times { @hub.refresh }
    assert_match(/Nie udało się odtworzyć/, @inbox.entries.fetch(:refresh))
    assert_equal [:start, :service], stages(:wa_recovery)
    assert_equal [:cache_error], stages(:wa_cache)
    assert @hub.whatsapp?
    @hub.inbox.search = "szukaj"
    assert @inbox.entries.key?(:search)
    @hub.inbox.search = ""
    @hub.inbox.filter = :unread
    assert @inbox.entries.key?(:filter)
    @hub.inbox.filter = nil
    @pipe.fields = { "items" => [], "recovery" => "empty" }
    @hub.refresh
    assert_match(/nie zwrócił/, @inbox.entries.fetch(:wa_history_help))
    help = []
    @view.define_singleton_method(:display_text) { |text, header:| help << [text, header] }
    @view.dispatch(:wa_history_help)
    assert_match(/CTRL\+N.*Pobierz wcześniejsze.*Odłączenie/m, help.fetch(0).first)
    assert_empty requests
    assert_equal [:cache_error, :ok], stages(:wa_cache)
    @pipe.fields = { "recovery" => "partial" }
    @hub.refresh
    assert_equal [:start, :service, :empty, :partial], stages(:wa_recovery)
    assert_match(/Próba/, @inbox.entries.values.first)
    @view.dispatch(:wa_history_help)
    assert_equal 1, help.length
    refute @inbox.entries.key?(:refresh)
    refute_match(/trial-account|test-thread|szukaj/, @hub.diagnostics.report)
    @hub.disconnect
    assert_nil @hub.whatsapp_recovery
  end

  def test_unrelated_empty_inboxes_and_untrusted_fields
    @pipe.fields = { "recovery" => "unexpected-private-text", "cache_error" => "yes", "items" => [] }
    resume
    assert_equal "Brak rozmów. Odśwież", @inbox.entries.fetch(:refresh)
    assert_empty stages(:wa_recovery)
    assert_empty stages(:wa_cache)
    refute_includes @hub.diagnostics.report, "unexpected-private-text"
  end

  def open_thread(&block)
    @screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    @screen.define_singleton_method(:confirm) { |_| true }
    Form.steps = [proc do |form|
      block.call(form, *form.fields.first(2))
      form.cancel_button.press
    end]
    @screen.run
  ensure
    Form.steps = []
  end

  def local_history
    rows = (1..96).map do |n|
      { "id" => "id#{n}", "sender" => "Ala", "time" => 1720000000 + n,
        "text" => "Treść #{n}", "mine" => false, "unread" => false }
    end
    rows[0].merge!("text" => "Spotkanie we wtorek", "sender" => "Zosia")
    rows[3].merge!("text" => "", "voice" => true, "duration" => 19)
    rows[25].merge!("text" => "", "attachment" => true, "downloadable" => true,
      "media" => { "kind" => "document", "name" => "Spotkanie.pdf" })
    @pipe.pages = {
      nil => { "items" => rows.last(40), "cursor" => "id57" },
      "id57" => { "items" => rows[16, 40], "cursor" => "id17" },
      "id17" => { "items" => rows.first(16) }
    }
    resume
  end

  def test_ctrl_u_includes_older_unread_local_messages_without_accessing_the_phone
    local_history
    @pipe.pages["id17"]["items"][3]["unread"] = true
    @pipe.pages[nil]["items"][4]["unread"] = true
    open_thread do |_, list, editor|
      editor.set_text("Szkic")
      list.options_menu.shortcuts.fetch("u").call
      assert_equal "id4", list.keys.fetch(list.index)
      assert_equal "Szkic", editor.text
      assert_empty requests
    end
  end

  def test_history_row_loads_older_messages_without_sending_or_contacting_phone
    local_history
    open_thread do |_, list, editor|
      editor.set_text("Szkic")
      assert_equal "id96", list.keys.fetch(list.index)
      [:select, :expand].each_with_index do |event, n|
        assert_equal :older, list.keys.last
        assert_equal "Pokaż starsze", list.options.last
        list.index = list.keys.length - 1
        list.trigger(:move)
        list.trigger(event)
        assert_equal ["id56", "id16"][n], list.keys.fetch(list.index)
      end
      assert_equal 96, list.options.size
      refute_includes list.keys, :older
      assert_equal "Szkic", editor.text
      assert_empty requests
    end
  end

  def test_newest_first_continues_at_the_nearest_older_message_across_pages
    @hub.configure(["whatsapp"], false, true, newest_first: true)
    local_history
    open_thread do |_, list, editor|
      editor.set_text("Szkic")
      assert_equal 0, list.index
      assert_equal "id96", list.keys.first
      %w[id56 id16].each do |id|
        assert_equal :older, list.keys.last
        list.index = list.keys.length - 1
        list.trigger(:move)
        list.trigger(:select)
        assert_equal id, list.keys.fetch(list.index)
      end
      assert_equal (1..96).map { |n| "id#{n}" }.reverse, list.keys
      assert_equal "Szkic", editor.text
      assert_empty requests
    end
  end

  %i[newest oldest].each do |order|
    define_method("test_earlier_messages_menu_preserves_message_or_follows_older_row_#{order}_first") do
      @hub.configure(["whatsapp"], false, true, newest_first: order == :newest)
      local_history
      open_thread do |form, list, editor|
        editor.set_text("Szkic")
        list.index = list.keys.index("id75")
        list.trigger(:move)
        list.options_menu.choose(/^Wczytaj wcześniejsze/)
        assert_equal "id75", list.keys.fetch(list.index)
        list.index = list.keys.index(:older)
        list.trigger(:move)
        list.options_menu.choose(/^Wczytaj wcześniejsze/)
        refute_includes list.keys, :older
        assert_equal "id16", list.keys.fetch(list.index)
        list.trigger(:select)
        refute_same list, form.fields.first
        assert_includes form.fields.first.text, "Treść 16"
        form.cancel_button.press
        assert_equal "Szkic", editor.text
        assert_empty requests
      end
    end
  end

  def test_search_all_local_pages_by_text_name_and_file_without_requesting_the_phone
    local_history
    open_thread do |form, list, editor|
      editor.set_text("Szkic")
      list.options_menu.shortcuts.fetch("o").call
      assert_equal 41, list.options.size
      assert_equal :older, list.keys.last
      @screen.query, @screen.choice = "sPOTKANIE", 0
      list.options_menu.shortcuts.fetch("f").call
      assert_equal 2, @screen.matches.size
      assert_match(/Spotkanie.pdf/, @screen.matches.first)
      assert_match(/Zosia.*wtorek/, @screen.matches.last)
      assert_equal 96, list.options.size
      assert_equal "id26", list.keys.fetch(list.index)
      assert_match(/Spotkanie.pdf/, form.fields.grep(ListBox).last.options.first)
      assert_equal "Szkic", editor.text
      assert_match(/Odpowiadasz/, list.options.last)
      list.options_menu.choose(/^Wróć do poprzedniego/)
      assert_equal "id96", list.keys.fetch(list.index)
      @screen.query = "zoSia"
      list.options_menu.shortcuts.fetch("f").call
      assert_equal "id1", list.keys.fetch(list.index)
    end
    assert_equal [nil, "id57", "id17"], @pipe.requests.select { |q| q["op"] == "history" }.map { |q| q["cursor"] }
    assert_empty requests
    refute @pipe.requests.any? { |q| %w[download read read_message].include?(q["op"]) }
    refute_match(/spotkanie|zosia|szkic/i, @hub.diagnostics.report)
  end

  def test_cancelled_and_unsuccessful_search_preserve_the_original_window
    local_history
    open_thread do |_form, list, _editor|
      list.index = 9
      keys = list.keys.dup
      @screen.query = ""
      list.options_menu.shortcuts.fetch("f").call
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "history" }
      @screen.query, @screen.choice = "wtorek", -1
      list.options_menu.shortcuts.fetch("f").call
      assert_match(/wtorek/, @screen.matches.first)
      @screen.query = "brakujący tekst"
      list.options_menu.shortcuts.fetch("f").call
      assert_match(/Nie znaleziono.*lokalnej historii/, @screen.notice)
      assert_equal keys, list.keys
      assert_equal 9, list.index
    end
    assert_empty requests
  end

  def test_filter_finds_older_voice_note_without_downloading_it
    local_history
    open_thread do |_, list, _|
      answers = [3, 0]
      @screen.define_singleton_method(:choose_index) { |*, **| answers.shift }
      list.options_menu.shortcuts.fetch("F").call
      assert_equal "id4", list.keys.fetch(list.index)
      assert_match(/głosowa/, list.options.fetch(list.index))
      assert_empty answers
    end
    assert_empty requests
    refute @pipe.requests.any? { |q| %w[download voice].include?(q["op"]) }
  end

  def test_local_search_does_not_restore_a_stale_page_after_a_chat_refresh
    local_history
    open_thread do |_, list, _|
      @screen.query = "wtorek"
      @screen.define_singleton_method(:choose_index) do |*, **|
        update_history(Communicator::Page.new(@messages.drop(1), "id58"))
        0
      end
      list.options_menu.shortcuts.fetch("f").call
      assert_equal 40, list.options.size
      assert_equal :older, list.keys.last
      assert_match(/Wyszukaj ponownie/, @screen.notice)
      assert_equal "id58", list.keys.first
      assert_equal "id96", list.keys.fetch(list.index)
      assert_empty requests
    end
  end

  def test_local_search_detects_a_cursor_cycle_without_changing_the_chat
    local_history
    @pipe.pages["id17"]["cursor"] = "id57"
    open_thread do |_, list, _|
      @screen.query, @screen.choice = "wtorek", 0
      list.options_menu.shortcuts.fetch("f").call
      assert @screen.notice
      assert_nil @screen.matches
      assert_equal 41, list.options.size
      assert_equal :older, list.keys.last
      assert_equal "id96", list.keys.fetch(list.index)
      assert @hub.whatsapp?
    end
    assert_empty requests
  end

  def test_empty_whatsapp_history_points_to_explicit_read_without_sending_on_refresh
    @pipe.summary = { "can_request_older" => false, "empty_read_token" => "A" * 26, "revision" => 1 }
    @pipe.unread = 1
    @pipe.messages = []
    resume
    open_thread do |_, list, _|
      assert_includes list.empty_label, "Na liście rozmów możesz użyć CTRL+W"
      list.options_menu.shortcuts.fetch("r").call
      assert_equal list.empty_label, @screen.notice
      refute @pipe.requests.any? { |r| %w[read read_empty read_message older].include?(r["op"]) }
    end
  end

  def test_unread_group_without_local_content_or_history_anchor
    @pipe.summary = { "group" => true, "can_request_older" => false }
    @pipe.unread = 1
    @pipe.messages = []
    resume
    open_thread do |form, list, editor|
      assert_empty list.keys
      assert_match(/WhatsApp zgłasza.*Sprawdź rozmowę na telefonie/, list.empty_label)
      assert_empty list.options_menu.options.keys.grep(/^Pobierz wcześniejsze/)
      assert_empty list.options_menu.options.keys.grep(/^Pobierz nieprzeczytaną/)
      editor.set_text("Szkic")
      list.options_menu.shortcuts.fetch("r").call
      assert_equal list.empty_label, @screen.notice
      3.times { form.timer.call }
      assert_equal "Szkic", editor.text
      assert_equal 1, @hub.inbox.chats.fetch(@chat.key).unread
      refute @pipe.requests.any? { |r| %w[read read_message older].include?(r["op"]) }
      assert_includes stages(:wa_cache), :unread_missing
    end
  end

  def test_unread_group_recovers_only_a_confirmed_phone_copy_on_request
    @pipe.summary = { "group" => true, "can_request_older" => false, "can_recover_unread" => true }
    @pipe.messages = []
    @pipe.unread = 1
    resume
    @pipe.recovered = { "id" => "returned", "time" => @chat.time.to_i, "text" => "Treść",
      "mine" => false, "unread" => true }
    open_thread do |form, list, editor|
      assert_match(/Pobierz nieprzeczytaną/, list.empty_label)
      editor.set_text("Mój szkic")
      approvals = [false, true]
      @screen.define_singleton_method(:confirm) { |_| approvals.shift }
      @hub.diagnostics.mark_fragment
      list.options_menu.choose(/^Pobierz nieprzeczytaną/)
      refute @pipe.requests.any? { |r| r["op"] == "recover_unread" }
      list.options_menu.choose(/^Pobierz nieprzeczytaną/)
      assert_equal ["returned"], list.keys
      assert_equal "Mój szkic", editor.text
      assert_equal [{ "op" => "recover_unread", "chat" => @chat.id }], @pipe.requests.select { |r| r["op"] == "recover_unread" }
      assert_operator @pipe.timeout, :>=, 22
      assert_equal [:start, :ok], stages(:wa_recover_unread)
      results = @hub.diagnostics.fragment.rows.filter_map { |row| row[/result=(\w+) action=recover_unread surface=messages trigger=menu /, 1] }
      assert_equal %w[start declined start ok], results
      assert_empty list.options_menu.options.keys.grep(/^Pobierz nieprzeczytaną/)
      clock = 0.0
      @screen.define_singleton_method(:now) { clock }
      20.times { clock += 0.25; form.timer.call }
      list.trigger(:focus)
      16.times { clock += 0.25; form.timer.call }
      refute @pipe.requests.any? { |r| %w[read read_message older].include?(r["op"]) }
      assert_equal 1, @hub.inbox.chats.fetch(@chat.key).unread
      list.trigger(:select)
      2.times { clock += 0.25; form.timer.call }
      assert_equal ["returned"], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
      form.cancel_button.press
    end
  end

  def test_unread_group_phone_copy_failure_keeps_the_draft_and_counter
    @pipe.summary = { "group" => true, "can_recover_unread" => true }
    @pipe.messages = []
    @pipe.unread = 1
    resume
    open_thread do |_, list, editor|
      editor.set_text("Szkic")
      %i[busy media_phone media_request media_mismatch unavailable].each do |reason|
        @pipe.reject = reason
        @hub.diagnostics.mark_fragment
        list.options_menu.choose(/^Pobierz nieprzeczytaną/)
        assert_equal reason, stages(:wa_recover_unread).last
        results = @hub.diagnostics.fragment.rows.filter_map { |row| row[/result=(\w+) action=recover_unread /, 1] }
        assert_equal ["start", reason.to_s], results
        refute_match(/Pobrano wiadomość|plik z telefonu/, @screen.notice)
        assert_empty list.keys
        assert_equal "Szkic", editor.text
        assert_equal 1, @hub.inbox.chats.fetch(@chat.key).unread
      end
    end
  end

  def test_recovery_acknowledged_without_a_message_remains_unconfirmed
    @pipe.summary = { "group" => true, "can_recover_unread" => true }
    @pipe.messages = []
    @pipe.unread = 1
    resume
    open_thread do |_, list, _|
      @hub.diagnostics.mark_fragment
      list.options_menu.choose(/^Pobierz nieprzeczytaną/)
      assert_empty list.keys
      assert_equal 1, @hub.inbox.chats.fetch(@chat.key).unread
      rows = @hub.diagnostics.fragment.rows
      assert rows.any? { |row| row.include?("stage=wa_recover_unread result=ok") }
      assert rows.any? { |row| row.include?("result=unconfirmed action=recover_unread") }
    end
  end

  def test_unread_group_with_anchor_recovers_without_sending_a_read_receipt
    @pipe.summary = { "group" => true, "can_request_older" => true }
    @pipe.unread = 1
    @pipe.messages = []
    resume
    open_thread do |form, list, _|
      assert_match(/WhatsApp zgłasza.*Pobierz wcześniejsze/, list.empty_label)
      assert_empty requests
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      assert_equal 1, requests.length
      @pipe.messages = [{ "id" => "returned", "time" => @chat.time.to_i - 20, "text" => "Treść",
        "mine" => false, "unread" => true }]
      @pipe.summary.delete("can_request_older")
      2.times { form.timer.call }
      assert_equal ["returned"], list.keys
      refute @pipe.requests.any? { |r| %w[read read_message].include?(r["op"]) }
    end
  end

  def test_manual_unread_without_messages_is_a_reminder
    @pipe.summary = { "group" => true, "can_request_older" => false, "marked_unread" => true, "can_recover_unread" => true }
    @pipe.unread = 1
    @pipe.messages = []
    resume
    open_thread do |_, list, _|
      assert_match(/oznaczono jako nieprzeczytaną/, list.empty_label)
      assert_empty list.options_menu.options.keys.grep(/^Pobierz nieprzeczytaną/)
      refute_includes stages(:wa_cache), :unread_missing
      assert_empty requests
    end
  end

  def test_empty_thread_requests_history_only_after_consent
    @pipe.fields = { "recovery" => "partial" }
    @pipe.messages = []
    resume
    open_thread do |form, list, editor|
      assert_empty list.keys
      editor.set_text("Szkic")
      approvals = [false, true]
      @screen.define_singleton_method(:confirm) { |_| approvals.shift }
      @hub.diagnostics.mark_fragment
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      assert_empty requests
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      assert_equal [{ "op" => "older", "chat" => @chat.id }], requests
      assert_equal 18, @pipe.timeout
      assert_match(/Wysłano prośbę/, @screen.notice)
      results = @hub.diagnostics.fragment.rows.filter_map { |row| row[/result=(\w+) action=older surface=messages trigger=menu /, 1] }
      assert_equal %w[start declined start queued], results
      @pipe.messages = [{ "id" => "earlier", "time" => @chat.time.to_i - 60, "text" => "Wczoraj", "mine" => false }]
      2.times { form.timer.call }
      assert_equal ["earlier"], list.keys
      assert_match(/Wczytano wcześniejsze/, @screen.notice)
      assert_equal "Szkic", editor.text
      assert_equal [:start, :ok], stages(:wa_older)
      refute @pipe.requests.any? { |r| %w[read read_message send].include?(r["op"]) }
    end
  end

  def test_unavailable_busy_and_session_change
    resume
    open_thread do |_, list, _|
      @pipe.reject = :unavailable
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      assert_match(/niedostępna/, @screen.notice)
      assert @hub.diagnostics.report.include?("result=unavailable action=older surface=messages trigger=menu")
      @pipe.reject = :busy
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      assert_match(/zajęta/, @screen.notice)
      assert @hub.whatsapp?
      @screen.define_singleton_method(:confirm) { |_| Session.token = "other"; true }
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      assert_equal 2, requests.size
      refute @hub.whatsapp?
    end
  end

  def test_local_history_first_without_phone_action
    @pipe.cursor = "previous"
    resume
    open_thread do |_, list, _|
      assert_empty list.options_menu.options.keys.grep(/^Pobierz wcześniejsze/)
      assert_equal 1, list.options_menu.options.keys.grep(/^Wczytaj wcześniejsze/).size
    end
  end

  def test_new_phone_history_remains_accessible_after_multiple_local_pages
    resume
    rows = (1..91).map { |n| { "id" => "r#{n}", "time" => 1720000000 + n, "text" => "T#{n}", "mine" => false } }
    @pipe.messages = rows.last(80)
    visible = @hub.history(@chat).items
    watch = LiveHistory.new(@chat, visible, nil)
    @pipe.messages = rows.last(40)
    @pipe.cursor = rows[-40]["id"]
    states = rows.to_h { |r| [r["id"], [false, "Jan", nil]] }
    connections = Connections.new(whatsapp: @client)
    token = EltenAPI::Tasks::CancellationToken.new
    [states, states.drop(11).to_h].each do |known|
      snapshot = Snapshot.new([@chat.with(states: known)], [], false)
      page = watch.fetch(connections, snapshot, token)
      assert_equal visible.map(&:id), page.items.map(&:id)
      if known.size > visible.size
        assert_equal visible.first.id, page.cursor
      else
        assert_nil page.cursor
      end
    end
  end

  def test_old_pages_reflect_phone_reads_without_resetting_unknown_states
    resume
    rows = (1..4).map do |n|
      { "id" => "r#{n}", "time" => 1720000000 + n, "text" => "T#{n}", "mine" => false, "unread" => true }
    end
    @pipe.messages = rows
    watch = LiveHistory.new(@chat, @hub.history(@chat).items, nil)
    @pipe.messages = rows.last(1)
    @pipe.cursor = "r4"
    @pipe.summary = { "states" => [rows[0].merge("unread" => false), rows[1].except("unread"), *rows.last(2)] }
    token = EltenAPI::Tasks::CancellationToken.new
    snapshot = @client.snapshot(["whatsapp"], 40, token, active: @chat.key)
    page = watch.fetch(Connections.new(whatsapp: @client), snapshot, token)
    assert_equal [false, true, true, true], page.items.map(&:unread)
  end

  def test_whatsapp_unloaded_prefix_can_be_read_up_to_an_earlier_own_message
    @pipe.unread = 1
    @pipe.messages = %w[one two].map.with_index do |id, n|
      { "id" => id, "time" => 1720000000 + n, "text" => "Test", "mine" => true }
    end
    @pipe.summary = { "last_mine" => true }
    @pipe.cursor = "earlier"
    resume
    open_thread do |form, list, _|
      list.index = 0
      list.trigger(:move)
      list.trigger(:select)
      form.timer.call
      assert_equal ["one"], @pipe.requests.filter_map { |r| r["id"] if r["op"] == "read_message" }
      form.cancel_button.press
    end
  end

  def test_beeper_whatsapp_does_not_contact_phone
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "beeper" })
    api = FixtureAPI.new
    account = api.data["accounts"].first
    account["network"] = "WhatsApp"
    account["bridge"] = { "id" => "local-whatsapp", "type" => "whatsapp", "provider" => "local" }
    api.data["chats/%21r%2F1%3Ahost/messages"]["hasMore"] = false
    @hub.connect(Beeper.new(api))
    @chat = @hub.inbox.visible.first
    assert_equal "whatsapp", @chat.account.network
    open_thread do |_, list, _|
      assert_empty list.options_menu.options.keys.grep(/^Pobierz wcześniejsze/)
    end
    assert_equal :unsupported, assert_raises(Failure) { @hub.request_older(@chat) }.reason
    assert_empty requests
  end

  def test_arrival_of_a_full_page_does_not_announce_a_new_message
    @pipe.messages = []
    resume
    open_thread do |form, list, _|
      list.options_menu.choose(/^Pobierz wcześniejsze/)
      @pipe.messages = (1..40).map do |n|
        { "id" => "old#{n}", "time" => @chat.time.to_i - 60 + n, "text" => "M#{n}", "mine" => false }
      end
      @pipe.cursor = "old1"
      2.times { form.timer.call }
      assert_equal 41, list.keys.size
      assert_equal :older, list.keys.last
      assert_match(/Wczytano wcześniejsze/, @screen.notice)
      assert_equal 1, list.options_menu.options.keys.grep(/^Wczytaj wcześniejsze/).size
    end
  end
end
