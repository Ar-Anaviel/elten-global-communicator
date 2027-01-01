class NewConversationTest < Minitest::Test
  include Communicator

  class Probe < WhatsAppTest::Pipe
    attr_accessor :different, :uncertain, :more, :existing
    attr_reader :sent

    def call(data, token, **options)
      token.raise_if_cancelled!
      case data["op"]
      when "snapshot"
        return super if @sent || (existing && (!more || data["limit"] == Communicator::Inbox::MAX_LIMIT))
        @requests << data
        { "account" => account, "items" => [], "more" => more }
      when "probe_phone"
        @requests << data
        result = { "recipient" => "a" * 64, "phone" => different ? "12025550144" : data.fetch("phone"), "title" => "Ala" }
        result["chat"] = existing if existing
        result
      when "start_chat"
        @requests << data
        @sent = data["text"]
        raise Communicator::Failure.new(:uncertain) if uncertain
        { "id" => "m1", "chat" => "test-thread" }
      else super
      end
    end
  end

  class Meta < MessengerProbeTest::Pipe
    attr_accessor :items, :group, :error, :encryption
    def call(data, token, **options)
      case data["op"]
      when "snapshot"
        result = super
        result["items"].first["group"] = !!group
        result["items"].first["e2ee"] = encryption
        result
      when "contacts", "start_chat"
        raise "wrong owner" unless data["account"] == account
        @requests << data
        return { "items" => items } if data["op"] == "contacts"
        raise Communicator::Failure.new(error) if error
        raise "wrong person" unless data["recipient"] == items.first["recipient"]
        { "chat" => "chat" }
      else super
      end
    end
  end

  class Dialog < Communicator::NewConversationView
    attr_accessor :query, :choices, :approve
    attr_reader :prompts, :feedback, :questions, :lists
    def input_text(header, **options)
      (@questions ||= []) << [header, options]
      return @query.shift if @query.is_a?(Array)
      result, @query = @query, nil
      result
    end
    def choose_index(items, **options)
      (@lists ||= []) << [items, options]
      @choices&.shift || -1
    end
    def confirm(text)
      (@prompts ||= []) << text
      approve
    end
    def alert(text) = @feedback = text
    def display_text(text, **) = nil
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @dialog = Dialog.new(@hub, @view)
    @dialog.query = "+1 202 555 0143"
    @hub.configure(["whatsapp"], false, false)
  end

  def connect
    @pipe = Probe.new
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
    assert_empty @hub.inbox.visible
  end

  def connect_meta(both: false, group: false)
    @hub.configure(both ? %w[whatsapp messenger] : ["messenger"], false, false, routes: { "messenger" => "direct" })
    connect if both
    @hub.define_singleton_method(:saved_messenger?) { true }
    @meta = Meta.new({ Messenger.profile => "test-owner" })
    @meta.group = group
    @meta.encryption = true
    @meta.items = [{ "title" => "Łucja", "detail" => "LucjaTest", "recipient" => "b" * 64 }]
    assert @hub.connect_messenger(Messenger.new(@meta, @hub.diagnostics))
  end

  def test_mixed_inbox_starts_on_selected_service_and_never_uses_phone_for_messenger
    connect_meta(both: true)
    assert_equal %w[whatsapp messenger], @hub.new_chat_networks
    @hub.inbox.selection = @hub.inbox.visible.first.key
    @dialog.query = "Łucja"
    @dialog.choices = [1, 0]
    @dialog.approve = true
    Form.steps = [proc do |form|
      assert_includes form.fields.first.header, "Łucja, LucjaTest, Messenger"
      form.fields.first.set_text("Pierwsza na Messengerze")
      form.fields.first.enter(0x11)
    end, proc { |form| form.cancel_button.press }]
    @dialog.run
    assert_empty Form.steps
    assert_equal %w[WhatsApp Messenger], @dialog.lists.first.first
    assert_equal 1, @dialog.lists.first.last[:start_index]
    assert_match(/Messenger.*Meta/, @dialog.questions.first.first)
    assert_includes @dialog.prompts.last, "Łucja, LucjaTest, Messenger"
    assert_equal ["Łucja"], @meta.requests.filter_map { |r| r["query"] }
    assert_equal 1, @meta.ops.count("start_chat")
    assert_equal "messenger", @hub.inbox.selection.first
    assert @hub.inbox.preview_for(@hub.inbox.visible.first).last_mine
    refute @pipe.requests.any? { |r| %w[probe_phone start_chat].include?(r["op"]) }
    refute_match(/Łucja|LucjaTest|Pierwsza na Messengerze|bbbbbb/, @hub.diagnostics.report + @host.state.inspect)
  end

  def test_existing_messenger_recipient_opens_history_and_keeps_draft_with_no_send
    connect_meta
    chat = @hub.inbox.visible.first
    @meta.items.first["chat"] = chat.id
    @hub.save_draft(chat.key, "Niewysłana")
    @hub.inbox.filter = :groups
    @dialog.query = "Łucja"
    @dialog.choices = [0, 0]
    Form.steps = [proc do |form|
      assert_includes form.fields.first.options.first, "Próba"
      assert_equal "Niewysłana", form.fields.fetch(form.index).text
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    assert_equal chat.key, @hub.inbox.selection
    assert_equal "Niewysłana", @hub.drafts[chat.key]
    assert_equal :groups, @hub.inbox.filter
    assert_nil @dialog.prompts
    refute @meta.ops.intersect?(%w[start_chat send])
  end

  def test_existing_whatsapp_contact_beyond_the_first_page_opens_history
    connect
    @pipe.existing = "test-thread"
    @pipe.more = true
    @hub.refresh
    @dialog.choices = [0]
    Form.steps = [proc do |form|
      assert_includes form.fields.first.options.first, "Cześć"
      assert_equal "Wiadomość", form.fields.fetch(form.index).header
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    assert_equal ["whatsapp", @pipe.account, "test-thread"], @hub.inbox.selection
    assert_equal Inbox::MAX_LIMIT, @hub.inbox.limit
    assert @pipe.requests.any? { |request| request["op"] == "snapshot" && request["chat"] == "test-thread" }
    refute @pipe.requests.any? { |request| %w[start_chat send].include?(request["op"]) }
  end

  def test_existing_messenger_contact_outside_the_normal_page_stays_open_during_refresh
    connect_meta
    @meta.items.first["chat"] = "chat"
    @meta.define_singleton_method(:call) do |data, token, **options|
      result = super(data, token, **options)
      next result unless data["op"] == "snapshot"
      rows = Array.new(data["limit"]) { |i| { "id" => "recent#{i}", "title" => "Osoba #{i}",
        "time" => 1_720_001_000 + i, "unread" => 0 } }
      include_chat = data["chat"] == "chat" && data["account"] == account
      rows.concat(result["items"]) if include_chat
      result.merge("items" => rows, "more" => !include_chat)
    end
    @hub.refresh
    key = ["messenger", @meta.account, "chat"]
    refute @hub.inbox.chats.key?(key)
    @dialog.choices = [0, 0]
    @dialog.query = "Łucja"
    Form.steps = [proc do |form|
      editor = form.fields.fetch(form.index)
      editor.set_text("Szkic")
      assert_equal 201, @hub.inbox.chats.size
      assert_includes form.fields.first.options.last, "Próba"
      3.times { form.timer.call }
      assert @hub.inbox.chats.key?(key)
      assert_equal "Szkic", editor.text
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    2.times { @hub.refresh }
    refute @hub.inbox.chats.key?(key)
    assert_equal "Szkic", @hub.drafts[key]
    recipient = @hub.search_contacts("messenger", "Łucja").first
    assert_equal key, @hub.existing_conversation(recipient).key
    assert_equal "Szkic", @hub.drafts[key]
    refute @meta.ops.intersect?(%w[start_chat send read])
    @hub.refresh
    renamed = @hub.inbox.known_chats.fetch(key).with(title: "Inna osoba")
    @hub.send(:apply, Snapshot.new([renamed], [], false))
    refute @hub.drafts.key?(key)
  end

  def test_missing_ambiguous_or_hidden_chat_never_falls_back_to_first_message
    connect_meta
    chat = @hub.inbox.visible.first
    @meta.items.first["title"] = chat.title
    Form.steps = []
    @meta.items.first["chat"] = "different"
    @dialog.query = ""
    @dialog.choices = [0]
    @dialog.run
    assert_match(/wczytać rozmowy/, @dialog.feedback)
    @meta.items.first["chat"] = chat.id
    @meta.items.first["chat_unavailable"] = true
    @dialog.query = ""
    @dialog.choices = [0]
    @dialog.run
    assert_match(/wczytać rozmowy/, @dialog.feedback)
    @hub.inbox.hide(chat.key, true)
    @meta.items.first.delete("chat_unavailable")
    @dialog.query = ""
    @dialog.choices = [0]
    @dialog.run
    assert_match(/ukryta/, @dialog.feedback)
    assert @hub.inbox.hidden?(chat.key)
    refute @meta.ops.intersect?(%w[history start_chat send])
  end

  def test_recipient_lookup_is_bound_to_the_selection_session_and_private_chat
    connect_meta(group: true)
    @meta.items.first["chat"] = "chat"
    recipient = @hub.search_contacts("messenger", "").first
    assert_equal :unavailable, assert_raises(Failure) { @hub.existing_conversation(recipient.dup) }.reason
    assert_equal :history_unavailable, assert_raises(Failure) { @hub.existing_conversation(recipient) }.reason
    assert_raises(Failure) { @hub.start_chat(recipient, "X") }
    Session.token = "changed"
    assert_raises(Failure) { @hub.existing_conversation(recipient) }
    refute @meta.ops.intersect?(%w[history start_chat send])
  end

  def test_history_failure_does_not_replace_a_draft_with_a_blank_composer
    connect_meta
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "Szkic")
    @meta.items.first["chat"] = chat.id
    def @meta.call(data, token, **options)
      raise Communicator::Failure.new(:timeout) if data["op"] == "history"
      super
    end
    @dialog.query = "Łucja"
    @dialog.choices = [0]
    Form.steps = []
    @dialog.run
    assert_equal @view.error_text(:timeout), @dialog.feedback
    assert_equal "Łucja", @dialog.questions.last.last[:text]
    assert_equal "Szkic", @hub.drafts[chat.key]
    refute @meta.ops.intersect?(%w[start_chat send])
  end

  def test_session_change_during_refresh_does_not_open_history_or_composer
    connect
    @pipe.existing = "test-thread"
    def @hub.refresh(**)
      Session.token = "another-session"
      check_session
    end
    Form.steps = []
    @dialog.run
    refute @hub.ready?
    refute @pipe.requests.any? { |request| %w[history start_chat send].include?(request["op"]) }
  end

  def test_recipient_choice_keeps_ampersands_and_blocks_only_indistinguishable_labels
    names = %w[A&B AB Ala ALA]
    people = names.each_with_index.map { |name, i| Recipient.new("messenger", i.to_s, name, "") }
    @dialog.choices = [0, 1, 2, 3]
    assert_same people[0], @dialog.send(:choose_recipient, people)
    assert_same people[1], @dialog.send(:choose_recipient, people)
    assert_nil @dialog.send(:choose_recipient, people)
    assert_nil @dialog.send(:choose_recipient, people)
    assert_match(/identyczną/, @dialog.feedback)
    people[2] = people[2].with(detail: "Dom")
    people[3] = people[3].with(detail: "Praca")
    @dialog.choices = [3]
    assert_same people[3], @dialog.send(:choose_recipient, people)
    assert_equal ["A&B", "AB", "Ala, Dom", "ALA, Praca"], @dialog.lists.last.first
  end

  def test_choice_form_keeps_index_custom_back_button_and_unmodified_labels
    dialog = NewConversationView.new(@hub, @view)
    options = ["A&B", "AB", "Ala", "Ala"]
    Form.steps = [
      proc do |form|
        list, back = form.fields
        assert_equal 3, list.index
        assert_equal "Test", list.header
        assert_equal "Wróć do kontaktów", back.header
        assert_same back, form.cancel_button
        assert_equal options, options.each_index.map { |i| list.option_plain_text(i) }
        refute list.handles?(:expand)
        refute list.handles?(:collapse)
        form.enter
      end,
      proc { |form| form.cancel_button.press }
    ]
    assert_equal 3, dialog.choose_index(options, header: "Test", start_index: 3, back_label: "Wróć do kontaktów")
    assert_equal(-1, dialog.choose_index(options, header: "Test", start_index: 2))
  ensure
    Form.steps = []
  end

  def test_beeper_account_choice_rejects_case_only_and_placeholder_collisions
    api = FixtureAPI.new
    rows = api.data["accounts"]
    rows.first["user"] = { "fullName" => "Ala" }
    rows << rows.first.merge("accountID" => "second", "user" => { "fullName" => "ALA" })
    api.data["chats?accountIDs=second&limit=40"] = { "items" => [] }
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    @dialog.choices = [1, -1]
    @dialog.run
    assert_equal Language.text("Give each account a different name in Beeper."), @dialog.feedback
    rows.first["user"] = {}
    rows.last["user"] = { "fullName" => Language.text("Unnamed account") }
    @hub.refresh
    dialog = Dialog.new(@hub, @view)
    dialog.choices = [1, -1]
    dialog.run
    assert_equal Language.text("Give each account a different name in Beeper."), dialog.feedback
    refute api.requests.any? { |path, _| path.include?("/contacts") }
  end

  def test_empty_and_ambiguous_search_preserve_query_without_selecting_anyone
    connect_meta
    @meta.items = []
    @dialog.query = "Nikt"
    @dialog.run
    assert_equal "Nikt", @dialog.questions.last.last[:text]
    assert_match(/Nie znaleziono/, @dialog.feedback)
    @meta.items = %w[b c].map { |token| { "title" => "Jan", "recipient" => token * 64 } }
    @dialog.query = ""
    @dialog.choices = [0]
    @dialog.run
    assert_match(/identyczną/, @dialog.feedback)
    assert_equal 0, @meta.ops.count("start_chat")
    assert_raises(Failure) { @hub.search_contacts("messenger", "Jan", account: Account.new("messenger", "x", "X")) }
    @meta.items.last["recipient"] = "b" * 64
    assert_equal :format, assert_raises(Failure) { @hub.search_contacts("messenger", "") }.reason
  end

  def test_no_retry_or_downgrade_on_encryption_error_or_timeout
    connect_meta
    { encryption: /szyfrowanej/, timeout: /potwierdzić wyniku/ }.each do |reason, message|
      @meta.error = reason
      @dialog.query = ""
      @dialog.choices = [0]
      @dialog.approve = true
      Form.steps = [proc do |form|
        form.fields.first.set_text("Próba")
        form.fields.first.enter(0x11)
        assert_equal "Próba", form.fields.first.message_text
        refute form.instance_variable_get(:@resumed)
        form.cancel_button.press
      end]
      @dialog.run
      assert_match message, @dialog.feedback
    end
    assert_equal 2, @meta.ops.count("start_chat")
    refute_includes @meta.ops, "send"
  end

  def test_existing_messenger_group_opens_editor_with_draft_without_a_contact_search
    connect_meta(group: true)
    group = @hub.inbox.visible.first
    @hub.save_draft(group.key, "Szkic")
    @hub.inbox.filter = :private
    @dialog.query = ["inne", "ROZ"]
    @dialog.choices = [1, 0]
    Form.steps = [proc do |form|
      assert_equal "Szkic", form.fields.fetch(form.index).text
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    assert_equal group.key, @hub.inbox.selection
    assert_includes @dialog.lists.last.first.first, "Szyfrowanie end-to-end"
    assert_equal :private, @hub.inbox.filter
    assert_equal "Szkic", @hub.drafts[group.key]
    refute @meta.ops.intersect?(%w[contacts start_chat send])
    assert_empty @hub.conversation_groups("whatsapp")
    @hub.inbox.hide(group.key, true)
    assert_empty @hub.conversation_groups("messenger")
  end

  def test_encryption_indicator_uses_current_thread_status_and_handles_missing_data
    connect_meta(group: true)
    group = @hub.inbox.visible.first
    details = []
    @view.define_singleton_method(:display_text) { |text, **| details << text }
    @view.chat_details(group)
    assert_includes details.last, "Szyfrowanie end-to-end"
    @meta.encryption = false
    @hub.refresh
    @view.chat_details(group)
    assert_includes details.last, "Bez szyfrowania end-to-end"
    @meta.encryption = nil
    @hub.refresh
    @view.chat_details(group)
    assert_includes details.last, "Brak informacji o szyfrowaniu"
  end

  def test_confirmation_survives_post_send_refresh_failure
    connect_meta
    @dialog.approve = true
    @dialog.choices = [0]
    @dialog.query = "Łucja"
    @hub.define_singleton_method(:refresh) do |**|
      disconnect(:offline)
      raise Communicator::Failure.new(:offline)
    end
    Form.steps = [proc do |form|
      form.fields.first.set_text("Pierwsza")
      form.fields.first.enter(0x11)
    end]
    @dialog.run
    refute @hub.ready?
    assert_match(/Przyjęto wiadomość/, @dialog.feedback)
    assert_equal 1, @meta.ops.count("start_chat")
  end

  def test_beeper_whatsapp_selects_named_account_and_accepts_contact_names
    api = FixtureAPI.new
    accounts = api.data["accounts"]
    accounts[0].merge!("network" => "WhatsApp", "bridge" => { "provider" => "local", "type" => "whatsapp" })
    accounts << accounts.first.merge("accountID" => "office", "user" => { "fullName" => "Praca" })
    api.data["chats?accountIDs=office&limit=40"] = { "items" => [] }
    api.data["chats?accountIDs=office&limit=200"] = { "items" => [] }
    api.data["accounts/office/contacts?query=Ewa"] = { "items" => [{ "id" => "ewa", "fullName" => "Ewa" }] }
    @hub.configure(["whatsapp"], false, false, routes: { "whatsapp" => "beeper" })
    @hub.connect(Beeper.new(api))
    home, office = @hub.new_chat_accounts("whatsapp")
    assert_equal 1, @hub.conversation_groups("whatsapp", account: home).size
    assert_empty @hub.conversation_groups("whatsapp", account: office)
    assert_empty @hub.conversation_groups("whatsapp")
    @dialog.query = "Ewa"
    @dialog.choices = [1, 0, 0]
    Form.steps = [proc do |form|
      assert_match(/Ewa, WhatsApp.*Praca/, form.fields.first.header)
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    assert_equal %w[Test Praca], @dialog.lists.first.first
    refute_match(/Numer/, @dialog.questions.first.first)
    refute api.requests.any? { |_, body| body }
    assert_raises(Failure) { @hub.search_contacts("whatsapp", "Ewa") }
  end

  def test_beeper_opens_an_older_private_conversation_by_participant_not_name
    api = FixtureAPI.new
    contact = { "id" => "wanted", "fullName" => "Ewa" }
    other = contact.merge("id" => "other")
    members = { "hasMore" => false, "items" => [contact], "total" => 1 }
    target = api.chat.merge("type" => "single", "participants" => members)
    latest = target.merge("id" => "latest", "title" => "Ewa", "participants" => members.merge("items" => [other]))
    api.data["accounts/id/contacts?query=Ewa"] = { "items" => [contact] }
    api.data["chats?accountIDs=id&limit=40"] = { "items" => [latest], "hasMore" => true }
    api.data["chats?accountIDs=id&limit=200"] = { "items" => [latest, target] }
    api.data["chats/%21r%2F1%3Ahost"] = target
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    other_key = @hub.inbox.visible.first.key
    @hub.save_draft(other_key, "Inny szkic")
    @dialog.query = "Ewa"
    @dialog.choices = [0, 0]
    Form.steps = [proc do |form|
      assert_includes form.fields.first.options.first, "Żółć"
      assert_equal "", form.fields.fetch(form.index).text
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    assert_equal ["messenger", "id", "!r/1:host"], @hub.inbox.selection
    assert_equal "Inny szkic", @hub.drafts[other_key]
    refute api.requests.any? { |_, body| body }
  end

  def test_incomplete_beeper_results_offer_a_composer_only_after_explicit_consent
    api = FixtureAPI.new
    api.data["accounts/id/contacts?query=Ewa"] = { "items" => [{ "id" => "ewa", "fullName" => "Ewa" }] }
    api.data["chats?accountIDs=id&limit=200"] = { "items" => [], "hasMore" => true }
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    [false, true].each do |approved|
      @dialog.query = "Ewa"
      @dialog.choices = [0, 0]
      @dialog.approve = approved
      Form.steps = []
      Form.steps << proc do |form|
        assert_includes form.fields.first.header, "Nowa wiadomość"
        form.cancel_button.press
      end if approved
      @dialog.run
      assert_match(/bez historii/, @dialog.prompts.last)
      assert_empty Form.steps
    end
    refute api.requests.any? { |_, body| body }
  end

  def test_older_groups_are_found_immediately_and_only_opened_after_selection
    api = FixtureAPI.new
    api.data["chats?accountIDs=id&limit=40"] = { "items" => [], "hasMore" => true }
    api.data["chats?accountIDs=id&limit=200"] = { "items" => [api.chat.merge("type" => "group")] }
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    @dialog.query = "małgo"
    @dialog.choices = [1, 0]
    Form.steps = [proc { |form| form.cancel_button.press }]
    @dialog.run
    assert_empty Form.steps
    assert_equal 1, @dialog.questions.size
    assert_equal 1, @dialog.lists[1].first.size
    assert_match(/Małgorzata/, @dialog.lists[1].first.first)
    assert_equal ["messenger", "id", "!r/1:host"], @hub.inbox.selection
    refute api.requests.any? { |path, _| path == "chats/start" }
  end

  def test_another_network_with_more_private_chats_cannot_add_a_group_action
    connect_meta(both: true, group: true)
    @pipe.more = true
    @hub.refresh
    assert @hub.inbox.more?
    requests = @pipe.requests.size
    @dialog.query = ""
    @dialog.choices = [1, 1, -1]
    @dialog.run
    groups = @dialog.lists[2].first
    assert_equal 1, groups.size
    assert_match(/Rozmowa, Szyfrowanie end-to-end/, groups.first)
    assert_equal requests, @pipe.requests.size
    assert_equal 40, @hub.inbox.limit
    assert @hub.inbox.more?
  end

  def test_older_rows_must_match_account_name_visibility_and_group_type
    api = FixtureAPI.new
    api.data["accounts"] << api.data["accounts"].first.merge("accountID" => "other", "user" => { "fullName" => "Inne" })
    api.data["chats?accountIDs=other&limit=40"] = { "items" => [], "hasMore" => true }
    api.data["chats?accountIDs=id&limit=200"] = { "items" => [
      api.chat.merge("type" => "single"), api.chat.merge("id" => "x", "type" => "group", "title" => "Inna"),
      api.chat.merge("id" => "y", "type" => "group", "isReadOnly" => true),
      api.chat.merge("id" => "hidden", "type" => "group")
    ], "hasMore" => true }
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    @hub.inbox.hide(["messenger", "id", "hidden"], true)
    @hub.inbox.filter = :private
    @hub.inbox.search = "Filtr"
    @dialog.query = "małgo"
    @dialog.choices = [0, 1]
    @dialog.run
    assert_match(/Nie znaleziono grupy/, @dialog.feedback)
    refute @dialog.lists.any? { |_, options| options[:header].start_with?("Grupy.") }
    assert_equal ["chats?accountIDs=id&limit=200"], api.requests.map(&:first).grep(/limit=200/)
    assert_equal :private, @hub.inbox.filter
    assert_equal "Filtr", @hub.inbox.search
    assert_equal 40, @hub.inbox.limit
  end

  def test_older_group_failure_does_not_remove_local_groups
    api = FixtureAPI.new
    api.data["chats?accountIDs=id&limit=200"] = Failure.new(:timeout)
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    @dialog.query = ""
    @dialog.choices = [1, 0]
    Form.steps = [proc { |form| form.cancel_button.press }]
    @dialog.run
    assert_empty Form.steps
    assert_match(/wczytane grupy/, @dialog.feedback)
    assert_equal 1, @dialog.lists[1].first.size
    assert_equal ["messenger", "id", "!r/1:host"], @hub.inbox.selection
    assert_equal 40, @hub.inbox.limit
  end

  def test_interrupted_group_lookup_returns_to_query_without_opening_a_chat
    api = FixtureAPI.new
    api.data["chats?accountIDs=id&limit=200"] = Failure.new(:interrupted)
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    @dialog.query = "małgo"
    @dialog.choices = [1]
    @dialog.run
    assert_equal "małgo", @dialog.questions.last.last[:text]
    refute @dialog.lists.any? { |_, options| options[:header].start_with?("Grupy.") }
    refute api.requests.any? { |path, _| path.end_with?("/messages") }
    assert_equal 40, @hub.inbox.limit
  end

  def test_older_group_that_became_private_must_not_open
    api = FixtureAPI.new
    api.data["chats?accountIDs=id&limit=40"] = { "items" => [], "hasMore" => true }
    path = "chats?accountIDs=id&limit=200"
    api.data[path] = { "items" => [api.chat.merge("type" => "group")] }
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    @dialog.query = ""
    @dialog.choices = [1, 0]
    @dialog.define_singleton_method(:choose_index) do |items, **options|
      result = super(items, **options)
      api.data[path]["items"].first["type"] = "single" if options[:header].start_with?("Grupy.")
      result
    end
    @dialog.run
    assert_equal 2, api.requests.count { |requested, _| requested == path }
    refute api.requests.any? { |requested, _| requested.end_with?("/messages") }
    assert_nil @hub.inbox.selection
  end

  def test_blank_inbox_menu_and_explicit_confirmation
    connect
    @hub.inbox.selection = :refresh
    inbox = InboxView.new(@view, @host)
    menu = TestMenu.new
    command = nil
    inbox.context_menu(menu, :refresh) { |action| command = action }
    menu.shortcuts.fetch("n").call
    assert_equal :new_chat, command
    Form.steps = [
      proc do |form|
        editor = form.fields.first
        assert_includes editor.header, "Ala, +12025550143"
        assert_nil @pipe.sent
        editor.set_text("Pierwsza")
        editor.index = editor.check = editor.text_len
        editor.enter(0x10)
        assert_equal "Pierwsza\n", editor.text
        editor.einsert("druga")
        editor.enter
        assert_equal "Pierwsza\ndruga\n", editor.text
        assert_nil @dialog.prompts
        assert_nil @pipe.sent
        editor.einsert("trzecia")
        @dialog.approve = false
        editor.enter(0x11)
        assert_equal 1, @dialog.prompts.length
        assert_nil @pipe.sent
        assert_equal "Pierwsza\ndruga\ntrzecia", editor.text
        @dialog.approve = true
        form.fields[1].press
        assert_equal "Pierwsza\ndruga\ntrzecia", @pipe.sent
        assert_includes @dialog.prompts.last, "+12025550143"
      end,
      proc { |form| form.cancel_button.press }
    ]
    @dialog.run
    assert_empty Form.steps
    assert_equal "test-thread", @hub.inbox.visible.first.id
    assert_equal 1, @pipe.requests.count { |r| r["op"] == "start_chat" }
    refute_match(/12025550143|Pierwsza|aaaaaa/, @hub.diagnostics.report + @host.state.inspect)
  end

  def test_expired_or_replaced_choice_and_replayed_recipient_never_send
    connect
    first = @hub.search_contacts("whatsapp", @dialog.query).first
    next_choice = @hub.search_contacts("whatsapp", @dialog.query).first
    assert_raises(Failure) { @hub.start_chat(first, "X") }
    assert_raises(Failure) { @hub.start_chat(next_choice.dup, "X") }
    assert_nil @pipe.sent
    @pipe.uncertain = true
    assert_equal :uncertain, assert_raises(Failure) { @hub.start_chat(next_choice, "X") }.reason
    assert_raises(Failure) { @hub.start_chat(next_choice, "X") }
    assert_equal 1, @pipe.requests.count { |r| r["op"] == "start_chat" }
  end

  def test_rejects_number_change_and_session_change
    connect
    @pipe.different = true
    assert_raises(Failure) { @hub.search_contacts("whatsapp", @dialog.query) }
    @pipe.different = false
    recipient = @hub.search_contacts("whatsapp", @dialog.query).first
    Session.token = "different"
    assert_raises(Failure) { @hub.start_chat(recipient, "X") }
    assert_nil @pipe.sent
  end

  def test_whatsapp_international_phone_prefix_is_normalised_before_the_probe
    connect
    @dialog.query = "00 1 (202) 555-0100"
    Form.steps = [proc do |form|
      assert_includes form.fields.first.header, "+12025550100"
      form.cancel_button.press
    end]
    @dialog.run
    assert_empty Form.steps
    probes = @pipe.requests.select { |r| r["op"] == "probe_phone" }
    assert_equal ["12025550100"], probes.map { |r| r["phone"] }
    assert_nil @pipe.sent
  end

  def test_bad_number_or_cancel_never_probes_and_esc_does_not_send
    connect
    [nil, "111", "ABC", "+0012025550100", "00+12025550100", "00012025550100"].each do |bad|
      @dialog.query = bad
      @dialog.run
    end
    refute @pipe.requests.any? { |r| r["op"] == "probe_phone" }
    @dialog.query = "+12025550143"
    Form.steps = [proc { |form| form.cancel_button.press }]
    @dialog.run
    assert_nil @pipe.sent
    assert_empty @hub.inbox.visible
  end

end
