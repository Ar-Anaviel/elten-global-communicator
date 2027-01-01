# frozen_string_literal: true

module AttachmentDialog
  def self.add(form)
    list = form.fields.first
    raise "Missing add row" unless list.options.first == "Dodaj nowy plik"
    form.index = list
    list.index = 0
    form.enter
  end

  def self.submit(form)
    form.fields.find { |field| field.header == "Wyślij" }.press
  end

  def self.one_file
    proc do |form|
      add(form)
      submit(form)
    end
  end
end

class AlbumSelectionTest < Minitest::Test
  include Communicator

  class Tree < Communicator::TestControl
    attr_accessor :selected, :closed
    def close_preview = self.closed = true
  end

  def test_picker_does_not_override_native_space_or_enter
    picker = DocumentPicker.new
    tree = Tree.new("Files")
    picker.define_singleton_method(:file_tree) { |_| tree }
    Dir.mktmpdir do |dir|
      tree.selected = File.join(dir, "film.mp4")
      File.binwrite(tree.selected, "synthetic")
      Form.steps = [proc do |form|
        refute tree.handles?(:key_space)
        refute tree.handles?(:key_enter)
        assert_equal [tree, form.accept_button, form.cancel_button], form.fields
        form.enter
      end]
      file = picker.pick(media_kind: :video)
      assert_equal "film.mp4", file.name
      assert_instance_of SelectedFile, file.bytes
      assert tree.closed
    end
  ensure
    Form.steps = []
  end
end

module AlbumFixture
  def album_files
    %w[PrivateA.jpg PrivateB.png].each_with_index.map do |name, index|
      Communicator::Document.new(name, "synthetic-#{index}").as_media(:image)
    end
  end

  def capture_album(pipe, &reply)
    frames = @album_frames = []
    paths = @album_paths = []
    contents = @album_contents = []
    pipe.define_singleton_method(:call) do |frame, token, **options|
      next super(frame, token, **options) unless frame["op"] == "album"
      token.raise_if_cancelled!
      frames << frame
      frame.fetch("items").each do |item|
        paths << File.join(Dir.tmpdir, "egk-transfer-#{item.fetch("transfer")}")
        contents << File.binread(File.join(paths.last, "payload"))
      end
      reply.call
    end
  end

  def assert_private_album(chat, files)
    assert_equal 1, @album_frames.size
    frame = @album_frames.first
    assert_equal chat.id, frame["chat"]
    assert_equal files.map(&:name), frame["items"].map { |item| item["name"] }
    assert_equal files.map { |file| file.media_kind.to_s }, frame["items"].map { |item| item["media_kind"] }
    assert_equal files.size, @album_paths.uniq.size
    frame["items"].each do |item|
      assert_equal %w[media_kind name transfer], item.keys.sort
      refute_includes @hub.diagnostics.report, item["transfer"]
    end
    @album_paths.each { |path| refute File.exist?(path) }
    refute_match(/Private[AB]|synthetic-|egk-transfer-|Draft/, @hub.diagnostics.report)
  end
end

class WhatsAppTest
  include AlbumFixture

  def test_album_add_cancel_remove_and_changed_file_keep_caption_until_submission
    chat = connect
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.choice = 2
    screen.consent = proc { true }
    Dir.mktmpdir do |dir|
      paths = ["first", "second"].map do |folder|
        Dir.mkdir(File.join(dir, folder))
        path = File.join(dir, folder, "PrivateA.mp4")
        File.binwrite(path, folder)
        path
      end
      pending = [paths.first, nil, paths.last]
      screen.define_singleton_method(:pick_document) do |media_kind:|
        path = pending.shift
        Document.read(path, defer: true).as_media(media_kind) if path
      end
      Form.steps = [proc do |thread|
        thread.fields[3].press
        thread.cancel_button.press
      end, proc do |form|
        list, caption = form.fields
        caption.set_text("Testowy podpis")
        3.times { AttachmentDialog.add(form) }
        assert_equal 3, list.options.size
        assert_includes list.options[1], "Pozycja 1. Rozmiar mniej niż 1 kB"
        assert_includes list.options[2], "Pozycja 2. Rozmiar mniej niż 1 kB"
        File.binwrite(paths.first, "replaced")
        AttachmentDialog.submit(form)
        assert_match(/Pozycja 1.*zmienił się/, screen.notice)
        list.index = 1
        form.fields.find { |field| field.header == "Usuń plik" }.press
        assert_equal ["Dodaj nowy plik", "PrivateA.mp4"], list.options
        assert_equal "Testowy podpis", caption.message_text
        refute @pipe.requests.any? { |request| %w[album document].include?(request["op"]) }
        caption.enter(0x11)
      end]
      screen.run
      sent = @pipe.requests.select { |request| %w[album document send].include?(request["op"]) }
      assert_equal ["document"], sent.map { |request| request["op"] }
      assert_equal ["video", "Testowy podpis"], sent.first.values_at("media_kind", "text")
      refute_match(/Testowy podpis|PrivateA/, @hub.diagnostics.report)
    end
  ensure
    Form.steps = []
  end

  def test_caption_rejected_before_upload_without_cutting_or_repeating_it
    chat = connect
    files = album_files
    assert_raises(MessageLimits::TooLong) { @hub.send_document(chat, files.first, caption: "a" * 1025) }
    assert_raises(MessageLimits::TooLong) { @hub.send_album(chat, files, caption: "a" * 1025) }
    refute @pipe.requests.any? { |frame| %w[document album send].include?(frame["op"]) }
    @hub.send_document(chat, files.first, caption: "Zimowy spacer")
    frame = @pipe.requests.find { |request| request["op"] == "document" }
    assert_equal "Zimowy spacer", frame["text"]
    assert_equal "image", frame["media_kind"]
    refute_includes @hub.diagnostics.report, "Zimowy spacer"
  end

  def test_caption_and_files_survive_correctable_errors_without_an_automatic_retry
    chat = connect
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.choice = 1
    screen.consent = proc { true }
    files = album_files
    screen.define_singleton_method(:pick_document) { |**| files.shift }
    attempts = 0
    capture_album(@pipe) do
      attempts += 1
      raise Failure.new(:format) if attempts == 1
      { "ok" => true, "ids" => %w[a b] }
    end
    Form.steps = [proc do |thread|
      thread.fields[3].press
      thread.cancel_button.press
    end, proc do |form|
      2.times { AttachmentDialog.add(form) }
      list, caption = form.fields
      caption.set_text("z" * 1025)
      AttachmentDialog.submit(form)
      assert_equal 0, attempts
      assert_same caption, form.fields[form.index]
      assert_equal 1025, caption.text.size
      assert_includes screen.notice, "1024"
      caption.set_text("krótszy podpis")
      AttachmentDialog.submit(form)
      assert_equal 1, attempts
      assert_equal 3, list.options.size
      assert_equal "krótszy podpis", caption.message_text
      AttachmentDialog.submit(form)
    end]
    screen.run
    assert_equal 2, attempts
    assert_equal ["krótszy podpis"] * 2, @album_frames.map { |frame| frame["text"] }
    @album_paths.each { |path| refute File.exist?(path) }
  ensure
    Form.steps = []
  end

  def test_album_button_waits_for_acceptance_and_keeps_draft
    chat = connect
    capture_album(@pipe) { { "ok" => true, "ids" => %w[sent1 sent2] } }
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.choice = 1
    files = album_files
    prompts = []
    screen.consent = proc { |prompt| prompts << prompt; prompts.length > 1 }
    pending = files.dup
    screen.define_singleton_method(:pick_document) do |media_kind:|
      raise unless media_kind == :image
      pending.shift
    end
    Form.steps = [proc do |form|
      _, editor, _, attach = form.fields
      editor.set_text("Draft")
      attach.press
      assert_equal "Draft", editor.text
      assert_equal %w[Dokument/Ankieta Zdjęcie Film], screen.matches
      form.cancel_button.press
    end]
    Form.steps << proc do |form|
      list, caption = form.fields
      assert_equal ["Dodaj nowy plik"], list.options
      assert_equal "Podpis lub tekst wiadomości", caption.header
      caption.set_text("Private caption\r\nDwa")
      AttachmentDialog.add(form)
      assert_equal ["Dodaj nowy plik", "PrivateA.jpg"], list.options
      list.index = 1
      list.options_menu.shortcuts.fetch("n").call
      assert_equal ["Dodaj nowy plik", "PrivateA.jpg", "PrivateB.png"], list.options
      AttachmentDialog.submit(form)
      assert_empty @album_frames
      assert_equal "Private caption\nDwa", caption.message_text
      AttachmentDialog.submit(form)
    end
    screen.run
    assert_equal "Private caption\nDwa", @album_frames.first["text"]
    refute_includes @hub.diagnostics.report, "Private caption"
    assert_match(/album.*PrivateA.jpg.*PrivateB.png/, prompts.last)
    assert_includes prompts.last, "Łączny rozmiar mniej niż 1 kB"
    assert_equal %w[synthetic-0 synthetic-1], @album_contents
    assert_private_album(chat, files)
    assert_includes @hub.diagnostics.report, "point=album_send"
    assert_includes @hub.diagnostics.report, "album_index=2"
  ensure
    Form.steps = []
  end

  def test_attachment_sizes_in_prompts_use_the_exact_total_before_formatting
    chat = connect
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    files = [600, 900].map { |size| Document.new("Photo.jpg", "x" * size).as_media(:image) }
    doc = Document.new("Text.txt", "a" * 2500)
    Language.select("pl")
    assert_includes screen.send(:album_prompt, chat, files), "Łączny rozmiar 1,5 kB"
    assert_includes screen.send(:single_file_prompt, chat, doc), "Rozmiar 2,5 kB"
    assert_includes screen.send(:batch_label, doc), "Rozmiar 2,5 kB"
    Language.select("en")
    summary = screen.send(:album_prompt, chat, files)
    assert_includes summary, "Total size 1.5 kB"
    assert_includes summary, "Position 2. Size less than 1 kB"
    assert_includes screen.send(:single_file_prompt, chat, doc), "Size 2.5 kB"
    assert_includes screen.send(:batch_label, doc), "Size 2.5 kB"
    assert_equal [600, 900], files.map(&:size)
  ensure
    Language.select("auto")
  end

  def test_album_partial_confirmation_is_reported_once_and_releases_video_copies
    chat = connect
    capture_album(@pipe) { raise AlbumFailure.new(1, 2) }
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.choice = 2
    screen.consent = proc { true }
    Dir.mktmpdir do |dir|
      files = %w[PrivateA.mp4 PrivateB.mp4].map do |name|
        path = File.join(dir, name)
        File.binwrite(path, "synthetic-#{name}")
        Document.read(path, defer: true).as_media(:video)
      end
      pending = files.dup
      screen.define_singleton_method(:pick_document) { |**| pending.shift }
      Form.steps = [proc do |form|
        form.fields.find { |field| field.header == "Załącz" }.press
        assert_match(/1 z 2.*Sprawdź rozmowę/, screen.notice)
        form.cancel_button.press
      end]
      Form.steps << proc do |form|
        2.times { form.fields.first.options_menu.shortcuts.fetch("n").call }
        AttachmentDialog.submit(form)
      end
      screen.run
      assert_private_album(chat, files)
      assert files.all?(&:valid?)
      assert_match(/album_partial.*completed=1.*total=2.*retry=false/, @hub.diagnostics.report)
    end
  ensure
    Form.steps = []
  end

  def test_album_rejects_mixed_files_wrong_accounts_and_unsupported_counts
    chat = connect
    files = album_files
    video = Document.new("movie.mp4", "test").as_media(:video)
    [[files.first], [files.first, video], [video, video.as_media(:document)]].each do |invalid|
      assert_equal :format, assert_raises(Failure) { @hub.send_album(chat, invalid) }.reason
    end
    assert_equal :album_limit, assert_raises(Failure) { @hub.send_album(chat, [files.first] * 101) }.reason
    assert_equal :readonly, assert_raises(Failure) { @hub.send_album(chat.with(readonly: true), files) }.reason
    other = chat.with(account: chat.account.with(id: "other"))
    assert_equal :unavailable, assert_raises(Failure) { @client.send_album(other, files, nil) }.reason
    unsupported = chat.with(account: chat.account.with(network: "beeper"))
    assert_equal :unsupported, assert_raises(Failure) { @hub.send_album(unsupported, files) }.reason
    refute @pipe.requests.any? { |frame| frame["op"] == "album" }
  end

  def test_album_duplicate_message_ids_fail_without_a_retry
    chat = connect
    capture_album(@pipe) { { "ok" => true, "ids" => %w[same same] } }
    assert_equal :uncertain, assert_raises(Failure) { @hub.send_album(chat, album_files) }.reason
    assert_private_album(chat, album_files)
  end
end

class MessengerProbeTest
  include AlbumFixture

  def test_caption_is_hidden_for_encrypted_documents_but_available_for_media
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    client = @hub.thread_source(chat.key)
    client.define_singleton_method(:end_to_end) { |_| true }
    refute @hub.caption_supported?(chat, :document)
    assert @hub.caption_supported?(chat, :image)
    assert @hub.caption_supported?(chat, :video)
    doc = album_files.first.as_media(:document)
    assert_equal :caption_unsupported, assert_raises(Failure) { @hub.send_document(chat, doc, caption: "private") }.reason
    refute_includes pipe.ops, "document"
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.choice = 0
    Form.steps = [proc do |form|
      form.fields.find { |field| field.header == "Załącz" }.press
      form.cancel_button.press
    end, proc do |form|
      assert_equal ["Dodaj nowy plik"], form.fields.first.options
      refute form.fields.any? { |field| field.is_a?(EditBox) }
      form.cancel_button.press
    end]
    screen.run
  ensure
    Form.steps = []
  end

  def test_unconfirmed_caption_does_not_repeat_the_album_or_send_a_separate_message
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    capture_album(pipe) { { "ok" => true, "id" => "album", "caption_status" => "unconfirmed" } }
    files = album_files
    assert_equal :caption_unconfirmed, @hub.send_album(chat, files, caption: "Private caption")
    assert_private_album(chat, files)
    assert_equal "Private caption", @album_frames.first["text"]
    refute_includes pipe.ops, "send"
    refute_includes @hub.diagnostics.report, "Private caption"
    assert_includes @hub.diagnostics.report, "result=caption_unconfirmed"
  end

  def test_messenger_reports_confirmed_document_without_caption_once
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    @hub.thread_source(chat.key).define_singleton_method(:end_to_end) { |_| false }
    pipe.define_singleton_method(:call) do |frame, token, **options|
      next super(frame, token, **options) unless frame["op"] == "document"
      @requests << frame
      { "ok" => true, "id" => "sent", "caption_status" => "omitted" }
    end
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.choice = 0
    screen.consent = proc { true }
    doc = album_files.first.as_media(:document)
    screen.define_singleton_method(:pick_document) { |**| doc }
    Form.steps = [proc do |form|
      form.fields.find { |field| field.header == "Załącz" }.press
      assert_match(/bez podpisu/, screen.notice)
      form.cancel_button.press
    end, proc do |form|
      AttachmentDialog.add(form)
      form.fields[1].set_text("Private caption")
      AttachmentDialog.submit(form)
    end]
    screen.run
    assert_equal 1, pipe.ops.count("document")
    assert_equal "Private caption", pipe.requests.find { |request| request["op"] == "document" }["text"]
    refute_includes pipe.ops, "send"
    refute_includes @hub.diagnostics.report, "Private caption"
  ensure
    Form.steps = []
  end

  def test_album_uses_the_current_account_and_checks_frame_size_before_copying
    pipe = login_with("device")
    chat = @hub.inbox.visible.fetch(0)
    capture_album(pipe) { { "ok" => true, "id" => "album-message" } }
    files = album_files
    assert_equal :album_limit, assert_raises(Failure) { @hub.send_album(chat, files * 500) }.reason
    assert_empty @album_frames
    @hub.send_album(chat, files)
    assert_private_album(chat, files)
    assert_equal chat.account.id, @album_frames.first["account"]
  end
end

class WhatsAppPipeTest
  def test_album_pipe_counts_only_partial_acknowledgements_of_this_request
    log = Diagnostics.new
    frame = { "op" => "album", "items" => [{}, {}] }
    assert @pipe.send(:sensitive?, frame)
    assert TelegramPipe.new(nil).send(:sensitive?, { "op" => "send", "query" => { "@type" => "sendMessageAlbum" } })
    count = 1
    @bridge.handler = proc { @bridge.reply("ok" => false, "error" => "uncertain", "confirmed_count" => count) }
    result = assert_raises(AlbumFailure) do
      log.track(:album, network: "whatsapp") { @pipe.call(frame, nil, timeout: 5) }
    end
    assert_equal [1, 2], [result.completed, result.total]
    %w[ipc_action=album ipc_sending=true ipc_transfer=true].each { |field| assert_includes log.report, field }
    assert_equal :uncertain, assert_raises(Failure) { request("document", timeout: 5) }.reason
    [0, "1", 2, 3].each do |invalid|
      count = invalid
      assert_equal :uncertain, assert_raises(Failure) { @pipe.call(frame, nil, timeout: 5) }.reason
    end
  end
end
