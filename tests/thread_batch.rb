class WhatsAppTest
  def thread_batch_screen
    @destination = connect
    @screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), @destination)
    docs = @docs = %w[Pierwszy Drugi Trzeci Czwarty].map { |name| Document.new("#{name}.txt", name) }
    prompts = @prompts = []
    @screen.define_singleton_method(:choose_index) do |options, **|
      raise "Missing media types" unless options == %w[Dokument/Ankieta Zdjęcie Film]
      0
    end
    @screen.define_singleton_method(:pick_document) { |media_kind:| docs.shift.as_media(media_kind) }
    @screen.define_singleton_method(:confirm) { |prompt| prompts << prompt; true }
    @pipe.define_singleton_method(:call) do |data, token, **options|
      if data["op"] == "send_poll"
        requests << data
        { "ok" => true, "id" => "m4" }
      else
        super(data, token, **options)
      end
    end
    Form.steps = [proc do |thread|
      list, editor = thread.fields
      editor.set_text("Szkic do pozostawienia")
      assert_empty list.options_menu.options.keys.grep(/Pliki i ankiety|Wyślij kilka plików/)
      batch_button(thread, "Załącz").press
      assert_equal "Szkic do pozostawienia", editor.text
      thread.cancel_button.press
    end]
  end

  def batch_button(form, label)
    form.fields.find { |field| field.header == label } || flunk("Missing #{label}")
  end

  def batch_requests
    @pipe.requests.select { |frame| %w[document send_poll send].include?(frame["op"]) }
  end

  def test_document_new_file_shortcut_works_from_any_row_and_checks_current_limit_and_focus
    thread_batch_screen
    shortcut = nil
    Form.steps << proc do |form|
      list, caption = form.fields
      assert_includes list.instance_variable_get(:@tips), Communicator.add_file_tip
      assert_includes Communicator.add_file_tip, "CTRL+N"
      menu = list.options_menu
      shortcut = menu.shortcuts.fetch("n")
      assert_same shortcut, menu.options.fetch("Dodaj nowy plik")
      shortcut.call
      list.index = 1
      caption.set_text("Szkic podpisu")
      form.index = caption
      shortcut.call
      assert_equal 2, list.options.size
      form.index = list
      list.options_menu.shortcuts.fetch("n").call
      assert_equal ["Dodaj nowy plik", "Pierwszy.txt", "Drugi.txt"], list.options
      list.index = 2
      shortcut.call
      assert_equal %w[Pierwszy.txt Drugi.txt Trzeci.txt], list.options
      refute list.options_menu.shortcuts.key?("n")
      shortcut.call
      assert_equal 1, @docs.length
      list.index = 0
      batch_button(form, "Usuń z kolejki").press
      list.options_menu.shortcuts.fetch("n").call
      assert_equal %w[Drugi.txt Trzeci.txt Czwarty.txt], list.options
      assert_equal "Szkic podpisu", caption.message_text
      form.cancel_button.press
    end
    @screen.run
    shortcut.call
    assert_empty batch_requests
    assert_match(/point=file_selection.*trigger=menu_or_shortcut/, @hub.diagnostics.report)
  end

  def test_document_poll_menu_accepts_several_documents_without_another_type_prompt
    thread_batch_screen
    calls = []
    names = %w[file.jpg clip.mp4]
    @screen.define_singleton_method(:pick_document) do |media_kind:|
      calls << media_kind
      Document.new(names.shift, "synthetic").as_media(media_kind)
    end
    Form.steps << proc do |form|
      2.times { AttachmentDialog.add(form) }
      assert_equal ["Dodaj nowy plik", "file.jpg", "clip.mp4"], form.fields.first.options
      form.fields[1].set_text("Podpis dokumentu")
      AttachmentDialog.submit(form)
    end
    @screen.run
    assert_equal %i[document document], calls
    assert_equal ["Podpis dokumentu", nil], batch_requests.map { |frame| frame["text"] }
    assert_equal %w[file.jpg clip.mp4], batch_requests.map { |frame| frame["name"] }
    assert batch_requests.none? { |frame| frame.key?("media_kind") }
    assert_match(/file.jpg.*clip.mp4/, @prompts.first)
  end

  def test_document_poll_menu_accepts_a_single_file
    thread_batch_screen
    Form.steps << proc do |form|
      AttachmentDialog.add(form)
      AttachmentDialog.submit(form)
    end
    @screen.run
    assert_equal ["Pierwszy.txt"], batch_requests.map { |frame| frame["name"] }
  end

  def test_thread_batch_files_and_poll_use_separate_messages_without_the_draft
    thread_batch_screen
    Form.steps << proc do |form|
      list = form.fields.first
      AttachmentDialog.add(form)
      batch_button(form, "Dodaj ankietę").press
      2.times { AttachmentDialog.add(form) }
      refute_includes list.options, "Dodaj nowy plik"
      assert_equal 4, list.options.size
      list.index = 2
      form.index = batch_button(form, "Usuń z kolejki")
      form.enter
      assert_nil form.accept_button
      assert_empty @prompts
      assert_includes list.options, "Dodaj nowy plik"
      assert_empty batch_requests
      AttachmentDialog.submit(form)
    end
    Form.steps << proc do |form|
      question, choices, multiple = form.fields
      assert_equal 255, question.max_length
      question.set_text("Kiedy?")
      choices.set_text("Wtorek\nwtorek")
      form.accept_button.press
      assert_match(/różnych odpowiedzi/, @screen.notice)
      choices.set_text("Wtorek\r\nŚroda\n")
      multiple.toggle
      form.accept_button.press
    end
    @screen.run
    assert_equal %w[document send_poll document], batch_requests.map { |frame| frame["op"] }
    assert_equal %w[Pierwszy.txt Trzeci.txt], batch_requests.filter_map { |frame| frame["name"] }
    poll = batch_requests[1]
    assert poll["value"]
    assert_equal ["Wtorek", "Środa"], poll["options"]
    assert_equal "Kiedy?", poll["text"]
    assert_equal 1, @prompts.size
    assert_includes @prompts.first, @destination.title
    assert_includes @prompts.first, "metadanymi"
    refute_includes @prompts.first, "Drugi.txt"
    refute_includes @prompts.first, "Szkic do pozostawienia"
    assert_equal "Szkic do pozostawienia", @hub.drafts[@destination.key]
    refute_match(/Pierwszy|Wtorek|Kiedy/, @hub.diagnostics.report)
  end

  def test_context_menu_keeps_polls_without_any_way_to_attach_a_file
    thread_batch_screen
    Form.steps = [proc do |form|
      menu = form.fields.first.options_menu
      assert_empty menu.options.keys.grep(/Wyślij plik|Pliki i ankiety|Wyślij kilka plików/)
      menu.choose(/^Ankiety/)
      form.cancel_button.press
    end, proc do |queue|
      assert batch_button(queue, "Dodaj ankietę")
      refute_includes queue.fields.first.options, "Dodaj nowy plik"
      refute queue.fields.first.options_menu.shortcuts.key?("n")
      refute_includes Array(queue.fields.first.instance_variable_get(:@tips)), Communicator.add_file_tip
      refute_includes queue.fields.map(&:header), "Podpis lub tekst wiadomości"
      queue.cancel_button.press
    end]
    @screen.run
    assert_empty batch_requests
  end

  def test_thread_batch_stops_on_rejection_and_does_not_repeat_successful_entries
    thread_batch_screen
    skipped = false
    @hub.define_singleton_method(:send_document) do |chat, doc, caption:|
      if !skipped && doc.name == "Drugi.txt"
        skipped = true
        raise Communicator::Failure.new(:denied)
      end
      super(chat, doc, caption: caption)
    end
    Form.steps << proc do |form|
      3.times { AttachmentDialog.add(form) }
      form.fields[1].set_text("Jednorazowy podpis")
      AttachmentDialog.submit(form)
      assert_empty form.fields[1].text
      assert_equal ["Pierwszy.txt"], batch_requests.map { |frame| frame["name"] }
      assert_equal 3, form.fields.first.options.size
      assert_includes @screen.notice, "1 z 3"
      AttachmentDialog.submit(form)
    end
    @screen.run
    assert_equal %w[Pierwszy.txt Drugi.txt Trzeci.txt], batch_requests.map { |frame| frame["name"] }
    assert_equal ["Jednorazowy podpis", nil, nil], batch_requests.map { |frame| frame["text"] }
    assert_equal 2, @prompts.size
    refute_includes @prompts.last, "Pierwszy.txt"
  end

  def batch_refreshes
    reads = []
    @screen.define_singleton_method(:load_page) do |*args, **options|
      reads << options unless options[:opening]
      super(*args, **options)
    end
    reads
  end

  def test_thread_batch_refreshes_after_a_last_uncertain_document_without_repeating_it
    thread_batch_screen
    reads = batch_refreshes
    @hub.define_singleton_method(:send_document) do |chat, doc, caption:|
      super(chat, doc, caption: caption)
      raise Communicator::Failure.new(:uncertain) if doc.name == "Drugi.txt"
    end
    Form.steps << proc do |form|
      2.times { AttachmentDialog.add(form) }
      AttachmentDialog.submit(form)
    end
    @screen.run
    assert_equal %w[Pierwszy.txt Drugi.txt], batch_requests.map { |frame| frame["name"] }
    assert_equal [{ quiet: true }], reads
    assert_match(/Sprawdź rozmowę/, @screen.notice)
    assert_includes @hub.diagnostics.report, "result=uncertain action=document_send"
  end

  def test_thread_batch_refreshes_on_escape_after_the_first_accepted_document
    thread_batch_screen
    reads = batch_refreshes
    @hub.define_singleton_method(:send_document) do |chat, doc, caption:|
      raise Communicator::Failure.new(:denied) if doc.name == "Drugi.txt"
      super(chat, doc, caption: caption)
    end
    Form.steps << proc do |form|
      2.times { AttachmentDialog.add(form) }
      AttachmentDialog.submit(form)
      assert_empty reads
      form.cancel_button.press
    end
    @screen.run
    assert_equal ["Pierwszy.txt"], batch_requests.map { |frame| frame["name"] }
    assert_equal [{ quiet: true }], reads
    assert_includes @screen.notice, "1 z 2"
  end

  def test_thread_batch_does_not_refresh_when_closed_before_sending
    thread_batch_screen
    reads = batch_refreshes
    Form.steps << proc do |form|
      AttachmentDialog.add(form)
      form.cancel_button.press
    end
    @screen.run
    assert_empty batch_requests
    assert_empty reads
  end

  def test_thread_batch_does_not_report_success_for_last_uncertain_document
    thread_batch_screen
    @hub.define_singleton_method(:send_document) do |chat, doc, caption:|
      super(chat, doc, caption: caption)
      raise Communicator::Failure.new(:uncertain)
    end
    Form.steps << AttachmentDialog.one_file
    @screen.run
    assert_equal 1, batch_requests.length
    assert_includes @hub.diagnostics.report, "result=uncertain action=document_send"
    refute_includes @hub.diagnostics.report, "result=ok action=document_send"
  end

  def test_thread_batch_does_not_resend_uncertain_entry
    thread_batch_screen
    @hub.define_singleton_method(:send_document) do |chat, doc, caption:|
      super(chat, doc, caption: caption)
      raise Communicator::Failure.new(:uncertain) if doc.name == "Drugi.txt"
    end
    Form.steps << proc do |form|
      3.times { AttachmentDialog.add(form) }
      AttachmentDialog.submit(form)
      assert_equal 2, batch_requests.length
      assert_match(/Sprawdź rozmowę/, @screen.notice)
      assert_equal 2, form.fields.first.options.length
      AttachmentDialog.submit(form)
    end
    @screen.run
    assert_equal %w[Pierwszy.txt Drugi.txt Trzeci.txt], batch_requests.map { |frame| frame["name"] }
    refute_includes @prompts.last, "Drugi.txt"
    assert_match(/result=uncertain point=batch_send completed=1 total=3 remaining=1 unconfirmed=true/, @hub.diagnostics.report)
    refute_match(/Pierwszy\.txt|Drugi\.txt|Trzeci\.txt/, @hub.diagnostics.report)
  end

  def test_thread_batch_cancellation_and_changed_recipient
    thread_batch_screen
    inbox, destination = @hub.inbox, @destination
    attempts = 0
    @screen.define_singleton_method(:confirm) do |_prompt|
      attempts += 1
      next false if attempts == 1
      inbox.replace(Communicator::Snapshot.new([destination.with(title: "Nowy tytuł")], [], false))
      true
    end
    Form.steps << proc do |form|
      batch_button(form, "Dodaj ankietę").press
      assert_equal ["Dodaj nowy plik"], form.fields.first.options
      AttachmentDialog.add(form)
      2.times { AttachmentDialog.submit(form) }
      assert_equal 2, form.fields.first.options.size
      form.cancel_button.press
    end
    Form.steps << proc { |form| form.cancel_button.press }
    @screen.run
    assert_equal 2, attempts
    assert_empty batch_requests
  end

  def test_thread_batch_session_replaced_between_messages
    thread_batch_screen
    reads = batch_refreshes
    @hub.define_singleton_method(:send_document) do |chat, doc, caption:|
      super(chat, doc, caption: caption)
      define_singleton_method(:thread_source) { |_key| nil }
    end
    Form.steps << proc do |form|
      2.times { AttachmentDialog.add(form) }
      AttachmentDialog.submit(form)
      assert_includes @screen.notice, "1 z 2"
      form.cancel_button.press
    end
    @screen.run
    assert_equal ["Pierwszy.txt"], batch_requests.map { |frame| frame["name"] }
    assert_empty reads
  end

  def test_thread_batch_poll_limit_and_messenger_multiple_choice
    thread_batch_screen
    Form.steps << proc do |form|
      3.times { batch_button(form, "Dodaj ankietę").press }
      refute form.fields.any? { |button| button.header == "Dodaj ankietę" }
      assert_equal 4, form.fields.first.options.size
      form.cancel_button.press
    end
    3.times do |index|
      Form.steps << proc do |form|
        form.fields.first.set_text("Ankieta numer #{index + 1}")
        form.fields[1].set_text("Tak\nNie")
        form.accept_button.press
      end
    end
    @screen.run
    assert_empty batch_requests
    Form.steps = [proc do |form|
      assert_equal 200, form.fields.first.max_length
      assert_instance_of Static, form.fields[2]
      form.fields.first.set_text("Wybierz")
      form.fields[1].set_text("Jeden\nDwa")
      form.accept_button.press
    end]
    assert @screen.send(:compose_poll, "messenger").multiple
  end
end
