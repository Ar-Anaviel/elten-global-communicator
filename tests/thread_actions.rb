class ThreadActionsTest < Minitest::Test
  include Communicator

  class Screen < Communicator::ThreadView
    attr_accessor :query, :choice
    attr_accessor :media_registry, :consent
    attr_reader :copied, :notice, :matches, :display

    def input_text(*, **) = @query
    def confirm(prompt) = @consent&.call(prompt)
    def alert(text) = @notice = text
    def write_clipboard(text) = @copied = text
    def opened_links = @opened_links ||= []
    def platform_open_url(url) = opened_links << url
    def display_text(text, **) = @display = text
    def display_list(options, **) = @display = options

    def choose_index(options, **)
      @matches = options
      @choice
    end
  end

  class Registry
    attr_reader :requests, :plays
    attr_accessor :missing, :broken

    def initialize
      @requests = []
      @plays = 0
    end

    def get_media(link)
      @requests << link
      missing ? [] : [self]
    end

    def title = "Media"

    def proceed
      raise "Sensitive details" if broken
      @plays += 1
    end
  end

  def setup
    Session.token = "sample"
    @host = Host.new(newest_first: false)
    @hub = @host.hub = Hub.new(@host)
    Communicator::FixtureClient.connect(@hub)
    @chat = @hub.inbox.visible.find { |item| item.account.network == "whatsapp" }
    @screen = Screen.new(@hub, View.new(@host), @chat)
  end

  def open_thread
    Form.steps = [proc do |form|
      yield(*form.fields.first(2), form)
      form.cancel_button.press
    end]
    @screen.run
    assert_empty Form.steps
  end

  def test_search_moves_by_id_and_preserves_reply_and_draft
    open_thread do |list, editor|
      editor.set_text("Draft")
      list.options_menu.choose(/^Odpowiedz$/)
      @screen.query = "  DWORCU  "
      @screen.choice = 0
      list.options_menu.choose(/^Szukaj/)
      assert_equal 0, list.index
      assert_match(/Marta.*dworcu.*\d\d:\d\d\z/, @screen.matches.first)
      assert_match(/Odpowiadasz/, list.options.last)
      assert_equal "Draft", editor.text
      list.options_menu.choose(/^Wróć do poprzedniego/)
      assert_equal 1, list.index
    end
    assert_equal "Draft", @hub.drafts[@chat.key]
  end

  def test_search_cancel_no_results_and_sender
    open_thread do |list, _|
      [nil, " ", "xyz"].each do |query|
        @screen.query = query
        list.options_menu.choose(/^Szukaj/)
        assert_equal 1, list.index
      end
      assert_match(/Nie znaleziono/, @screen.notice)
      @screen.query = "marta"
      @screen.choice = -1
      list.options_menu.choose(/^Szukaj/)
      assert_equal 1, list.index
      assert_equal 1, @screen.matches.size
      @screen.choice = 0
      list.options_menu.choose(/^Szukaj/)
      assert_equal 0, list.index
    end
  end

  def test_unread_and_latest_jumps_do_not_mark_messages_by_themselves
    open_thread do |list, _|
      list.options_menu.choose(/^Przejdź do pierwszej/)
      assert_equal 0, list.index
      list.options_menu.choose(/^Przejdź do najnowszej/)
      assert_equal 1, list.index
      assert_equal 2, @hub.inbox.chats.fetch(@chat.key).unread
    end
  end

  def test_newest_first_keeps_the_current_message_on_refresh_and_jumps_by_id
    @hub.define_singleton_method(:newest_first?) { true }
    items = @hub.history(@chat).items
    open_thread do |list, editor|
      assert_equal 0, list.index
      assert_equal items.reverse.map(&:id), list.keys
      editor.set_text("Szkic")
      list.options_menu.shortcuts.fetch("u").call
      assert_equal items.first.id, list.keys.fetch(list.index)
      fresh = items.last.with(id: "fresh", text: "Nowa", time: items.last.time + 1, unread: true)
      @screen.send(:update_history, Page.new(items + [fresh], nil))
      assert_equal items.first.id, list.keys.fetch(list.index)
      assert_equal "Szkic", editor.text
      list.options_menu.choose(/^Przejdź do najnowszej/)
      assert_equal 0, list.index
      assert_equal "fresh", list.keys.first
      assert_includes list.options.first, "Nowa"
    end
  end

  def test_preview_notifies_only_at_actual_truncation_and_preserves_original
    boundary = "A&B" + "ł" * 4997
    assert_equal boundary, @screen.send(:message_preview, boundary)
    original = boundary + "!"
    message = @hub.history(@chat).items.first.with(text: original)
    @screen.instance_variable_set(:@messages, [message])
    assert_includes @screen.send(:labels).first, boundary + "… Otwórz wiadomość"
    assert_includes @screen.send(:message_text, message), original
    refute_includes @screen.send(:message_text, message), "Otwórz wiadomość"
  end

  def test_short_list_rows_separate_the_clock_from_unpunctuated_messages
    today = Date.today
    incoming = @hub.history(@chat).items.first.with(sender: "Justyna", text: "Wpadnę",
      time: Time.local(today.year, today.month, today.day, 15, 15), actions: nil, status: "READ")
    outgoing = incoming.with(mine: true, text: "Dobry pomysł! ;)", status: "SUCCESS",
      time: Time.local(today.year, today.month, today.day, 9, 44))
    messages = [outgoing, incoming, incoming.with(text: "Wpadnę o 17:00"), incoming.with(text: "Wpadnę?"),
      incoming.with(text: "Wpadnę."), incoming.with(time: nil), outgoing.with(status: "PENDING"),
      outgoing.with(status: "FAIL_PERMANENT")]
    @screen.instance_variable_set(:@messages, messages)
    labels = @screen.send(:labels)
    assert labels.all? { |label| label.is_a?(String) }
    assert_equal ["Ty Dobry pomysł! ;)\r\n\r\n09:44", "Justyna Wpadnę\r\n\r\n15:15",
      "Justyna Wpadnę o 17:00\r\n\r\n15:15", "Justyna Wpadnę?\r\n\r\n15:15",
      "Justyna Wpadnę.\r\n\r\n15:15", "Justyna Wpadnę", "Ty Dobry pomysł! ;)\r\n\r\n09:44 Trwa wysyłanie",
      "Ty Dobry pomysł! ;)\r\n\r\n09:44 Nie udało się wysłać wiadomości"], labels
    assert_equal "Wpadnę", incoming.text
  end

  def test_list_reactions_and_status_follow_the_message_in_the_same_metadata_paragraph
    today = Date.today
    actions = MessageActionsState.new(false, true, true, nil, [Reaction.new("❤️", "Ola", false, 1)])
    message = @hub.history(@chat).items.first.with(mine: true, text: "Tak! :)", status: "READ",
      time: Time.local(today.year, today.month, today.day, 9, 44), actions: actions)
    @screen.instance_variable_set(:@messages, [message])
    assert_equal ["Ty Tak! :)\r\n\r\nEdytowano. Reakcje. Serce. 09:44 Wyświetlono przez co najmniej jedną osobę"],
      @screen.send(:labels)
  end

  def test_list_paragraph_break_is_not_part_of_the_message_or_clipboard
    @hub.send_text(@chat, "Wpadnę o 17:00")
    open_thread do |list, _, form|
      assert_match(/\ATy Wpadnę o 17:00\r\n\r\n\d\d:\d\d\z/, list.options.last)
      list.options_menu.shortcuts.fetch("c").call
      assert_equal "Wpadnę o 17:00", @screen.copied
      list.trigger(:select)
      assert_equal "Wpadnę o 17:00", form.fields.first.text.lines.first.chomp
      form.cancel_button.press
    end
  end

  def test_copy_only_message_text_without_reference_or_metadata
    open_thread do |list, editor|
      editor.set_text("Unsent")
      menu = list.options_menu
      assert_same menu.options.fetch("Kopiuj tekst wiadomości"), menu.shortcuts.fetch("c")
      menu.shortcuts.fetch("c").call
      assert_equal "Tak, przy wejściu od strony parku.", @screen.copied
      assert_equal "Skopiowano.", @screen.notice
      assert_equal 1, list.index
      assert_equal "Unsent", editor.text
    end
  end

  def test_copy_preserves_newlines_and_hides_shortcut_for_an_attachment_without_text
    @hub.send_text(@chat, "Żółć\r\n東京\n😀")
    @hub.send_document(@chat, Document.new("Plik.pdf", "abc"))
    open_thread do |list, _|
      refute list.options_menu.shortcuts.key?("c")
      list.index -= 1
      list.options_menu.shortcuts.fetch("c").call
      assert_equal ["Żółć", "東京", "😀"].join(Communicator.mac? ? "\n" : "\r\n"), @screen.copied
    end
  end

  def test_copy_skips_a_message_when_selection_changes_during_the_check
    open_thread do |list, _|
      message = @hub.history(@chat).items.last
      @hub.define_singleton_method(:copyable_message) do |*|
        list.index = 0
        message
      end
      list.options_menu.shortcuts.fetch("c").call
      assert_nil @screen.copied
      refute_equal "Skopiowano.", @screen.notice
    end
  end

  def test_copy_revalidates_before_writing
    open_thread do |list, _|
      menu = list.options_menu
      source = @hub.thread_source(@chat.key)
      def source.message_info(*)
        raise Communicator::Failure.new(:unavailable)
      end
      menu.choose(/^Kopiuj tekst/)
      assert_nil @screen.copied
      refute_empty @screen.notice
    end
  end

  def beeper_thread(network, text: nil)
    @hub.disconnect
    api = FixtureAPI.new
    api.data["accounts"].first["bridge"]["type"] = network
    path = "chats/%21r%2F1%3Ahost"
    message = api.data[path + "/messages/m1"] = api.message
    if text
      message["text"] = text
      api.data[path + "/messages"]["items"].first["text"] = text
    end
    @hub.configure([network], false, false, routes: { network => "beeper" })
    @hub.connect(Beeper.new(api))
    @chat = @hub.inbox.visible.fetch(0)
    @screen = Screen.new(@hub, View.new(@host), @chat)
    open_thread { |list, _, form| yield list, api.data.fetch(path), message, form }
    refute api.requests.any? { |_, body| body }
  end

  def test_copy_shortcut_works_on_every_beeper_network_without_enabling_forwarding
    BEEPER_NETWORKS.each do |network|
      beeper_thread(network) do |list, _, _|
        menu = list.options_menu
        tips = list.instance_variable_get(:@tips).join(" ")
        assert_includes tips, "CTRL+C"
        refute_match(/Shift\+[NTR]\b/, tips)
        assert_empty menu.options.keys.grep(/^Wstaw tekst/)
        menu.shortcuts.fetch("c").call
        assert_equal "Żółć", @screen.copied
        assert_raises(Failure) { @hub.copyable_message(@chat, "m1", forwarding: true) }
      end
    end
  end

  def test_copy_rechecks_beeper_restrictions_and_message_content
    beeper_thread("telegram") do |list, details, message|
      copy = list.options_menu.shortcuts.fetch("c")
      [[details, "isProtected", true], [message, "isEphemeral", true],
        [message, "attachments", [{ "viewOnce" => true }]], [message, "isHidden", true],
        [message, "isDeleted", true], [message, "text", "Edited"]].each do |target, key, value|
        before = target[key]
        target[key] = value
        copy.call
        assert_nil @screen.copied, key
        refute_equal "Skopiowano.", @screen.notice
        target[key] = before
      end
      copy.call
      assert_equal "Żółć", @screen.copied
    end
  end

  def test_muted_updates_still_refresh_without_automatic_speech
    @hub.configure(NETWORKS.keys, false, ["whatsapp"])
    items = @hub.history(@chat).items
    fresh = items.last.with(id: "fresh", mine: false, unread: true, text: "Hello", time: items.last.time + 1)
    @hub.define_singleton_method(:typing?) { |_| true }
    EltenAPI::UI.muted = true
    open_thread do |list, _|
      @screen.send(:check_typing)
      @screen.send(:update_history, Page.new(items + [fresh], nil))
      assert_includes list.options.last, "Hello"
      assert_nil @screen.notice
      EltenAPI::UI.muted = false
      EltenAPI::UI.calls_muted = true
      @screen.send(:check_typing)
      assert_nil @screen.notice
      second = fresh.with(id: "another", time: fresh.time + 1)
      @screen.send(:update_history, Page.new(items + [fresh, second], nil))
      assert_equal "Rodzinny czat, Nieprzeczytane wiadomości. 2.", @screen.notice
      refute_includes @screen.notice, "Hello"
    end
  ensure
    EltenAPI::UI.muted = EltenAPI::UI.calls_muted = false
  end

  def with_youtube(text)
    item = @hub.history(@chat).items.first.with(text: text)
    page = Page.new([item], nil)
    @hub.define_singleton_method(:history) { |*| page }
    @screen.media_registry = Registry.new
    open_thread { |list, _, form| yield list, form.fields.grep(Composer).first, @screen.media_registry, form }
  end

  class LinkedMedia < Registry
    attr_reader :checks, :opened
    attr_accessor :empty

    def initialize
      super
      @checks = []
    end

    def possible_media?(text)
      text.include?("example.org/track") || text.include?("youtube.com/watch") || text.include?("youtu.be/")
    end

    def button(links, fallback: 0)
      @checks << links
      return unless possible_media?(links)
      button = Communicator::Button.new("Show attached media")
      button.on(:press) do
        form = yield
        index = form.fields.index(button)
        next unless index
        @opened = links
        form.fields[index] = Communicator::ListBox.new(["Media"], header: "Media", index: 0) unless empty
        form.fields[index] = nil if empty
      end
      button
    end
  end

  def test_unrecognised_link_is_available_without_a_second_action_or_prompt
    items = @hub.history(@chat).items.dup
    text = "Prywatne\nhttps://example.org/article?auth=secret#fragment"
    items[-1] = items.last.with(text: text)
    @hub.define_singleton_method(:history) { |*| Page.new(items, nil) }
    registry = @screen.media_registry = LinkedMedia.new
    @screen.consent = proc { flunk "Unexpected prompt" }
    open_thread do |list, links, form|
      editor = form.fields[2]
      editor.set_text("Szkic")
      assert_equal [text], registry.checks
      assert_equal "Linki", links.header
      assert_equal ["https://example.org/article?auth=secret#fragment"], links.options
      assert_empty list.options_menu.options.keys.grep(/Rozpoznaj/)
      form.index = links
      form.enter
      assert_equal links.options, @screen.opened_links
      assert_same links, form.fields[form.index]
      assert_empty registry.requests
      form.index = list
      list.index = 0
      list.trigger(:move)
      assert_same editor, form.fields[1]
      assert_equal "Szkic", editor.text
      links.trigger(:select)
      assert_equal 1, @screen.opened_links.size
      assert_match(/result=ok action=message_link .*trigger=enter/, @hub.diagnostics.report)
      refute_match(/example\.org|auth=secret|Prywatne|Szkic/, @hub.diagnostics.report)
    end
  end

  def test_link_separators_redirects_and_formatted_video
    links = %w[https://one.test/a https://two.test/b https://three.test/c?next=https://four.test/#anchor]
    assert_equal links, @screen.send(:message_links, "#{links[0]},#{links[1]};#{links[2]}")
    assert_equal ["https://www.youtube.com/watch?v=abcd1234XYZ&t=91"],
      @screen.send(:youtube_links, "*https://youtu.be/abcd1234XYZ?title=żółw&t=91*")
  end

  def test_links_work_without_finders_and_only_enter_opens_the_selected_address
    urls = ["https://example.org/żółć?q=1&b=2#tu", "https://www.example.org/wiki/Elten_(program)", "http://example.org:8080/a"]
    text = "„#{urls.first}” (www.example.org/wiki/Elten_(program)).\n#{urls.last}, #{urls.first}"
    item = @hub.history(@chat).items.first.with(text: text)
    @hub.define_singleton_method(:history) { |*| Page.new([item], nil) }
    open_thread do |list, links, form|
      assert_equal "Linki", links.header
      assert_equal urls, links.options
      editor = form.fields[2]
      editor.set_text("Unsent draft")
      form.index = links
      links.index = 1
      @screen.send(:update_history, Page.new([item.with(unread: false)], nil))
      assert_same links, form.fields[form.index]
      assert_empty @screen.opened_links
      form.enter
      assert_equal [urls[1]], @screen.opened_links
      @screen.send(:update_history, Page.new([item.with(text: "https://example.org/new")], nil))
      assert_same list, form.fields[form.index]
      assert_equal ["https://example.org/new"], form.fields[1].options
      links.trigger(:select)
      assert_equal [urls[1]], @screen.opened_links
      assert_same editor, form.fields[2]
      assert_equal "Unsent draft", editor.text
    end
  end

  def test_non_web_targets_credentials_and_bad_addresses_do_not_create_a_link_control
    text = "a@www.example.org file:///tmp/a javascript:alert(1) ftp://www.example.org " \
      "https://bad@host.example https://user:pass@example.org/ http:// https://.org https://a.example:77777/x"
    with_youtube(text) do |_, editor, registry, form|
      assert_same editor, form.fields[1]
      assert_empty @screen.opened_links
      assert_empty registry.requests
    end
  end

  def test_link_browser_failure_keeps_the_message_and_redacts_the_exception
    with_youtube("https://example.org/private-value") do |_, _, registry, form|
      links = form.fields[1]
      form.index = links
      @screen.define_singleton_method(:platform_open_url) { |_| false }
      form.enter
      assert_match(/przeglądarki/, @screen.notice)
      @screen.define_singleton_method(:platform_open_url) { |url| raise url }
      form.enter
      assert_match(/otworzyć linku/, @screen.notice)
      assert_same links, form.fields[form.index]
      assert_empty registry.requests
      report = @hub.diagnostics.report
      assert_match(/result=browser action=message_link/, report)
      assert_match(/result=error action=message_link .*exception=RuntimeError/, report)
      refute_match(/example\.org|private-value/, report)
    end
  end

  def test_youtube_in_the_link_list_uses_only_the_chosen_video_when_requested
    with_youtube("https://example.org/ https://youtu.be/K4w2J-bV9_I?si=secret&t=12 https://youtu.be/SApIeBA5_on") do |_, _, registry, form|
      links = form.fields[1]
      assert_equal 3, links.options.size
      assert_empty links.options_menu.options.keys.grep(/YouTube/)
      links.index = 1
      links.trigger(:select)
      assert_equal ["https://youtu.be/K4w2J-bV9_I?si=secret&t=12"], @screen.opened_links
      assert_empty registry.requests
      links.options_menu.choose(/YouTube/)
      assert_equal ["https://www.youtube.com/watch?v=K4w2J-bV9_I&t=12"], registry.requests
      assert_equal 1, registry.plays
    end
  end

  def test_beeper_link_checks_fresh_permissions_and_text_before_opening
    url = "https://example.org/beeper"
    beeper_thread("telegram", text: url) do |_, details, message, form|
      links = form.fields[1]
      assert_equal [url], links.options
      details["isProtected"] = true
      links.trigger(:select)
      details.delete("isProtected")
      message["text"] = "https://example.org/edited"
      links.trigger(:select)
      assert_empty @screen.opened_links
      message["text"] = url
      links.trigger(:select)
      assert_equal [url], @screen.opened_links
    end
  end

  def test_native_finder_handles_text_without_a_url_and_no_confirmation
    text = "Podcast α\nCzęść 3 / znak ☃"
    item = @hub.history(@chat).items.first.with(text: text)
    @hub.define_singleton_method(:history) { |*| Page.new([item], nil) }
    registry = @screen.media_registry = LinkedMedia.new
    def registry.possible_media?(text) = text.start_with?("Podcast")
    @screen.consent = proc { flunk "Unexpected prompt" }
    open_thread do |_, button, form|
      assert_equal [text], registry.checks
      assert_equal "Show attached media", button.header
      assert_instance_of Composer, form.fields[2]
      button.press
      assert_equal text, registry.opened
      assert_equal "Media", form.fields[1].header
      refute_match(/Podcast|Część/, @hub.diagnostics.report)
    end
  end

  def test_finder_failure_preserves_the_plain_link_without_logging_private_values
    text = "Private https://example.org/a"
    item = @hub.history(@chat).items.first.with(text: text)
    @hub.define_singleton_method(:history) { |*| Page.new([item], nil) }
    registry = @screen.media_registry = LinkedMedia.new
    def registry.button(text, **) = raise(LoadError, text)
    open_thread do |_, links, form|
      assert_equal ["https://example.org/a"], links.options
      assert_instance_of Composer, form.fields[2]
      assert_match(/result=error point=media_recognise .*exception=LoadError/, @hub.diagnostics.report)
      refute_match(/Private|example\.org/, @hub.diagnostics.report)
    end
  end

  def test_beeper_media_checks_rights_before_sharing_text
    text = "Zdjęcie https://example.org/track/1"
    beeper_thread("telegram", text: text) do |list, details, message, form|
      registry = @screen.media_registry = LinkedMedia.new
      list.index = list.keys.index(:older)
      list.trigger(:move)
      details["isProtected"] = true
      list.index = list.keys.index("m1")
      list.trigger(:move)
      form.timer.call
      assert_empty registry.checks
      details.delete("isProtected")
      list.index = list.keys.index(:older)
      list.trigger(:move)
      list.index = list.keys.index("m1")
      list.trigger(:move)
      2.times { form.timer.call }
      assert_equal [text], registry.checks
      assert_equal "Show attached media", form.fields[1].header
    end
  end

  def test_delayed_media_check_does_not_replace_a_focused_ordinary_link
    text = "https://example.org/article"
    beeper_thread("telegram", text: text) do |list, _, _, form|
      registry = @screen.media_registry = LinkedMedia.new
      list.index = list.keys.index(:older)
      list.trigger(:move)
      list.index = list.keys.index("m1")
      list.trigger(:move)
      links = form.fields[1]
      form.index = links
      3.times { form.timer.call }
      assert_equal [text], registry.checks
      assert_same links, form.fields[form.index]
      form.enter
      assert_equal [text], @screen.opened_links
    end
  end

  def test_delayed_media_button_preserves_the_selected_address_in_a_mixed_message
    url = "https://example.org/plain"
    text = "https://example.org/track/1 #{url}"
    beeper_thread("telegram", text: text) do |list, _, _, form|
      registry = @screen.media_registry = LinkedMedia.new
      list.index = list.keys.index(:older)
      list.trigger(:move)
      list.index = list.keys.index("m1")
      list.trigger(:move)
      links = form.fields[1]
      form.index = links
      links.index = 1
      2.times { form.timer.call }
      assert_equal [text], registry.checks
      assert_equal "Show attached media", form.fields[1].header
      assert_same links, form.fields[form.index]
      assert_equal [url], links.options
      assert_equal 0, links.index
      form.enter
      assert_equal [url], @screen.opened_links
    end
  end

  def test_losing_focus_during_recognition_removes_the_previous_button_and_retries_on_return
    items = @hub.history(@chat).items.dup
    items[0] = items.first.with(text: "https://example.org/track/1")
    items[-1] = items.last.with(text: "https://example.org/track/2")
    @hub.define_singleton_method(:history) { |*| Page.new(items, nil) }
    registry = @screen.media_registry = LinkedMedia.new
    def registry.button(...)
      result = super
      EltenWindow.active = false if checks.size == 2
      result
    end
    open_thread do |list, old_button, form|
      list.index = 0
      list.trigger(:move)
      refute_includes form.fields, old_button
      assert_equal [items.first.text], form.fields[1].options
      old_button.press
      assert_nil registry.opened
      EltenWindow.active = true
      form.timer.call
      assert_equal [items.last.text, items.first.text, items.first.text], registry.checks
      form.fields[1].press
      assert_equal items.first.text, registry.opened
    end
  ensure
    EltenWindow.active = true
  end

  def test_changing_selection_cancels_the_pending_media_check
    beeper_thread("telegram", text: "https://example.org/track/1") do |list, _, _, form|
      registry = @screen.media_registry = LinkedMedia.new
      state = []
      job = Object.new
      job.define_singleton_method(:done?) { false }
      job.define_singleton_method(:cancel) { state << :cancel }
      job.define_singleton_method(:close) { state << :close }
      list.index = list.keys.index(:older)
      list.trigger(:move)
      list.index = list.keys.index("m1")
      list.trigger(:move)
      original = DiagnosticWorker.method(:start)
      DiagnosticWorker.define_singleton_method(:start) do |kind, **options, &work|
        kind == :media_permissions ? job : original.call(kind, **options, &work)
      end
      begin
        form.timer.call
        list.index = list.keys.index(:older)
        list.trigger(:move)
        form.timer.call
      ensure
        DiagnosticWorker.define_singleton_method(:start, original)
      end
      assert_equal [:cancel, :close], state
      assert_empty registry.checks
      assert_instance_of Composer, form.fields[1]
    end
  end

  def test_native_media_uses_full_text_and_preserves_expanded_list_until_selection_changes
    items = @hub.history(@chat).items.dup
    items[-1] = items.last.with(text: "Prywatne! https://youtu.be/K4w2J-bV9_I?si=secret&t=12 " \
      "https://example.org/track/1?auth=secret#fragment https://example.org/track/1 " \
      "https://u:password@example.org/track/2 http://127.0.0.1/track/3")
    @hub.define_singleton_method(:history) { |*| Page.new(items, nil) }
    registry = @screen.media_registry = LinkedMedia.new
    open_thread do |list, button, form|
      links, editor = form.fields[2..3]
      assert_equal ["http://127.0.0.1/track/3"], links.options
      editor.set_text("Szkic")
      assert_equal [items.last.text], registry.checks
      assert_nil registry.opened
      list.trigger(:select)
      assert_same button, form.fields[1]
      assert_same links, form.fields[2]
      button.press
      assert_equal registry.checks.first, registry.opened
      media = form.fields[1]
      assert_instance_of Communicator::ListBox, media
      form.cancel_button.press
      @screen.send(:update_history, Page.new([items.first, items.last.with(unread: false)], nil))
      assert_same media, form.fields[1]
      assert_same links, form.fields[2]
      assert_equal 1, registry.checks.size
      list.index = 0
      list.trigger(:move)
      assert_same editor, form.fields[1]
      assert_equal "Szkic", editor.text
      button.press
      assert_same editor, form.fields[1]
    end
  end

  def test_empty_media_result_and_edited_url_never_remove_the_composer
    items = @hub.history(@chat).items.dup
    items[-1] = items.last.with(text: "https://example.org/track/123")
    @hub.define_singleton_method(:history) { |*| Page.new(items, nil) }
    registry = @screen.media_registry = LinkedMedia.new
    registry.empty = true
    open_thread do |list, button, form|
      editor = form.fields[2]
      button.press
      assert_nil form.fields[1]
      form.timer.call
      links = form.fields[1]
      assert_equal "Linki", links.header
      links.trigger(:select)
      assert_equal [items.last.text], @screen.opened_links
      @screen.send(:update_history, Page.new([items.first, items.last.with(text: "Zmiana")], nil))
      assert_same editor, form.fields[1]
      assert_equal [items.last.text, "Zmiana"], registry.checks
    end
  end

  def test_media_follows_the_attachment_and_does_not_replace_the_draft
    items = @hub.history(@chat).items.dup
    photo = DownloadableMedia.build("photo", "photo.jpg", 31, nil)
    items[-1] = items.last.with(attachment: photo, text: "https://example.org/track/1")
    @hub.define_singleton_method(:history) { |*| Page.new(items, nil) }
    @screen.define_singleton_method(:file_attachment?) { |item| item&.attachment == photo }
    @screen.media_registry = LinkedMedia.new
    open_thread do |list, attachments, form|
      assert_equal "Załączniki", attachments.header
      media, editor = form.fields[2..3]
      assert_instance_of Composer, editor
      assert_equal "Show attached media", media.header
      editor.set_text("Szkic")
      media.press
      assert_equal "Media", form.fields[2].header
      list.index = 0
      list.trigger(:move)
      assert_same editor, form.fields[1]
      assert_equal "Szkic", editor.text
    end
  end

  def test_youtube_action_sends_only_one_sanitised_link_after_selection
    with_youtube("Prywatne. (https://youtu.be/K4w2J-bV9_I?si=secret&t=1m5s). https://example.net/private") do |list, editor, registry, form|
      editor.set_text("Szkic")
      list.trigger(:select)
      assert_includes form.fields.first.text, "https://example.net/private"
      form.cancel_button.press
      menu = list.options_menu
      assert_empty registry.requests
      menu.choose(/^Odtwórz w YouTube$/)
      assert_equal ["https://www.youtube.com/watch?v=K4w2J-bV9_I&t=1m5s"], registry.requests
      assert_equal 1, registry.plays
      assert_equal "Szkic", editor.text
      assert_equal 0, list.index
    end
  end

  def test_youtube_choose_video_deduplicate_and_cancel
    with_youtube("www.youtube.com/watch?v=K4w2J-bV9_I https://m.youtube.com/shorts/K4w2J-bV9_I " \
      "https://www.youtube-nocookie.com/embed/SApIeBA5_on?start=19") do |list, _, registry|
      @screen.choice = -1
      list.options_menu.choose(/YouTube/)
      assert_empty registry.requests
      assert_equal ["https://www.youtube.com/watch?v=K4w2J-bV9_I",
        "https://www.youtube.com/watch?v=SApIeBA5_on&t=19"], @screen.matches
      @screen.choice = 1
      list.options_menu.choose(/YouTube/)
      assert_equal [@screen.matches.last], registry.requests
      assert_equal 1, registry.plays
    end
  end

  def test_youtube_ignores_lookalikes_ordinary_links_and_non_video_targets
    with_youtube("https://youtube.com.evil.test/watch?v=K4w2J-bV9_I https://evil.test/youtu.be/K4w2J-bV9_I " \
      "https://youtube.com/@channel https://youtu.be/invalid https://example.org/ https://bad@youtu.be/K4w2J-bV9_I " \
      "https://example.org/?next=https://youtu.be/K4w2J-bV9_I") do |list, _, registry|
      assert_empty list.options_menu.options.keys.grep(/YouTube/)
      assert_empty registry.requests
    end
  end

  def test_youtube_disabled_failed_and_stale_message
    with_youtube("https://music.youtube.com/watch?v=K4w2J-bV9_I") do |list, _, registry|
      registry.missing = true
      list.options_menu.choose(/YouTube/)
      assert_match(/Centrum programów/, @screen.notice)
      registry.missing = false
      registry.broken = true
      menu = list.options_menu
      menu.choose(/YouTube/)
      assert_match(/Nie udało/, @screen.notice)
      refute_match(/Sensitive/, @screen.notice)
      @screen.instance_variable_get(:@by_id).clear
      menu.choose(/YouTube/)
      assert_equal 2, registry.requests.size
      assert_equal 0, registry.plays
    end
  end

  def test_youtube_missing_dependency_keeps_the_thread_open
    with_youtube("https://youtu.be/K4w2J-bV9_I") do |list, editor, registry|
      editor.set_text("Szkic")
      def registry.proceed
        raise LoadError, "Missing dependency"
      end
      list.options_menu.choose(/YouTube/)
      assert_equal "Nie udało się otworzyć filmu w YouTube.", @screen.notice
      assert_match(/result=open_failed point=media_open .*exception=LoadError/, @hub.diagnostics.report)
      assert_match(/result=open_failed action=youtube/, @hub.diagnostics.report)
      refute_match(/Missing dependency|K4w2J-bV9_I/, @hub.diagnostics.report)
      assert_equal "Szkic", editor.text
      assert_equal 0, list.index
    end
  end
end

class TelegramTest
  def test_media_rechecks_telegram_permissions_before_sharing_text_or_video
    Session.token = "simulated"
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, newest_first: false)
    def @api.start(token) = :td_ready
    text = "Prywatne https://youtu.be/K4w2J-bV9_I?si=test#t=9"
    item = @api.messages[2].first
    item["content"]["text"]["text"] = text
    assert hub.connect_telegram(@api)
    screen = ThreadActionsTest::Screen.new(hub, View.new(host), hub.inbox.visible.first)
    registry = screen.media_registry = ThreadActionsTest::LinkedMedia.new
    screen.choice = 0
    Form.steps = [proc do |form|
      list, links = form.fields
      menu = list.options_menu
      assert_empty registry.checks
      assert_empty registry.requests
      links.trigger(:select)
      form.timer.call
      assert_empty registry.checks
      menu.choose(/YouTube/)
      assert_empty registry.requests
      assert_empty screen.opened_links
      @api.properties["can_be_copied"] = true
      item["can_be_saved"] = false
      links.trigger(:select)
      assert_empty registry.requests
      assert_empty screen.opened_links
      item["can_be_saved"] = true
      links.trigger(:select)
      assert_equal ["https://youtu.be/K4w2J-bV9_I?si=test#t=9"], screen.opened_links
      menu.choose(/YouTube/)
      assert_equal ["https://www.youtube.com/watch?v=K4w2J-bV9_I&t=9"], registry.requests
      assert_equal 1, registry.plays
      list.index = 0
      list.trigger(:move)
      list.index = list.keys.index("63")
      list.trigger(:move)
      2.times { form.timer.call }
      assert_equal [text], registry.checks
      assert_equal "Show attached media", form.fields[1].header
      form.fields[1].press
      assert_equal text, registry.opened
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
    refute_includes hub.diagnostics.report, text
  end
end
