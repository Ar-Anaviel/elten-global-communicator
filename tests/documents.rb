class DocumentsTest < Minitest::Test
  include Communicator

  def test_picker_filters_by_requested_media_kind_and_closes_on_accept_and_cancel
    tree = AlbumSelectionTest::Tree.new("Wybierz plik")
    picker = DocumentPicker.new
    filters = []
    picker.define_singleton_method(:file_tree) { |extensions| filters << extensions; tree }
    Dir.mktmpdir do |dir|
      { document: "test.JPG", image: "test.JPG", video: "film.mp4" }.each do |kind, name|
        tree.selected = File.join(dir, name)
        File.binwrite(tree.selected, "sample")
        tree.closed = false
        Form.steps = [proc do |form|
          assert_equal "Wybierz plik", form.fields[1].header
          form.enter
        end]
        picked = picker.pick(media_kind: kind)
        assert_equal name, picked.name
        assert_equal kind, picked.media_kind
        assert tree.closed
      end
      assert_equal [Document::EXTENSIONS, %w[.jpg .jpeg .png], %w[.mp4]], filters
    end
    tree.selected = nil
    tree.closed = false
    Form.steps = [proc do |form|
      assert_equal [tree, form.fields[1], form.cancel_button], form.fields
      form.cancel_button.press
    end]
    assert_nil picker.pick(media_kind: :document)
    assert tree.closed
  ensure
    Form.steps = []
  end

  def test_preview_requires_bounded_plain_utf8_and_rejects_disguised_files
    limit = DownloadedFile::PREVIEW_BYTES
    assert_equal 2 * 1024 * 1024, limit
    assert_equal :text, DownloadedFile.preview_kind("Tabela.CSV", limit)
    assert_equal :audio, DownloadedFile.preview_kind(nil, limit, "audio")
    assert_nil DownloadedFile.preview_kind("Lista.txt", 1, "photo")
    [0, -1, nil, limit + 1, "9"].each do |size|
      assert_nil DownloadedFile.preview_kind("Lista.txt", size)
      assert_nil DownloadedFile.preview_kind(nil, size, "audio")
    end
    text = "Zażółć\tgęślą\r\njaźń"
    assert_equal text, DownloadedFile.new("Lista.txt", ("\uFEFF" + text).b).preview_text
    ["Zdjęcie.jpg", "Dokument.pdf", "Lista.txt.exe", "../Lista.txt"].each do |name|
      assert_nil DownloadedFile.new(name, text).preview_text
    end
    ["", "\uFEFF", "a\x00b", "abc\x1b", "\xffabc".b, "abc\u202Etxt", "a" * (limit + 1)].each do |data|
      assert_nil DownloadedFile.new("Lista.txt", data).preview_text
    end
  end

  def test_audio_preview_requires_compatible_signatures_and_does_not_weaken_voice_checks
    mp3 = "\xff\xfb\x90\x64".b + "1" * 413
    player = VoicePlayer.new
    { "Dźwięk.mp3" => mp3, "Dźwięk.ogg" => "OggS".b + "\0" * 22 + "\x01\x07\x01vorbis" }.each do |name, data|
      stream = player.open_attachment(DownloadedFile.new(name, data))
      assert_equal data, stream.stream
      assert stream.paused?
      stream.close
      assert_equal :audio, assert_raises(Failure) { player.open(data) }.reason
    end
    ["Dźwięk.wav", "Dźwięk.txt", "Dźwięk.m4a", "Dźwięk.ogg", "Dźwięk.flac"].each do |name|
      assert_equal :audio, assert_raises(Failure) { player.open_attachment(DownloadedFile.new(name, mp3)) }.reason
    end
    ["https://example.invalid/track.mp3", "MZ" + "\x00" * 50, mp3 + "a" * DownloadedFile::PREVIEW_BYTES].each do |data|
      assert_equal :audio, assert_raises(Failure) { player.open_attachment(DownloadedFile.new("Plik.mp3", data)) }.reason
    end
  end

  def test_private_transfer_buffers_are_zeroed_before_release
    samples = [+"Żółć 🦉", (0..255).to_a.pack("C*") * 40, "\xff\x01".b.force_encoding("UTF-8")]
    samples.each do |data|
      size, encoding = data.bytesize, data.encoding
      wiped = nil
      data.define_singleton_method(:clear) { wiped = bytes; super() }
      Secrets.erase(data)
      assert_equal Array.new(size, 0), wiped
      assert_empty data
      assert_equal encoding, data.encoding
    end
    frozen = "other owner".freeze
    Secrets.erase(frozen)
    assert_equal "other owner", frozen
  end

  def test_attachments_are_saved_exclusively_and_privately
    Dir.mktmpdir do |dir|
      file = DownloadedFile.new("Raport.pdf", "synthetic")
      original = File.join(dir, file.name)
      File.binwrite(original, "untouched")
      path = file.save_in(dir)
      assert_equal File.join(dir, "Raport (1).pdf"), path
      assert_equal "untouched", File.binread(original)
      assert_equal "synthetic", File.binread(path)
      assert_equal 0, File.stat(path).mode & 0o077 unless File::ALT_SEPARATOR
    end
  end

  def test_download_cleanup_after_a_failed_final_flush
    Dir.mktmpdir do |dir|
      doc = DownloadedFile.new("Report.pdf", "synthetic")
      path = File.join(dir, doc.name)
      log = Diagnostics.new
      [false, true].each do |replace|
        file = File.open(path, "wbx", 0o600)
        file.define_singleton_method(:close) do
          super()
          if replace
            File.rename(path, path + ".original")
            File.binwrite(path, "replacement")
          end
          raise Errno::ENOSPC
        end
        log.action(:attachment_save, network: :messenger) do
          assert_raises(Errno::ENOSPC) { LocalExport.send(:write_new_file, file, path) { |io| io.write(doc.bytes) } }
        end
        assert file.closed?
        if replace
          assert_equal "replacement", File.binread(path)
        else
          refute File.exist?(path)
        end
      end
      rows = log.report.lines.grep(/point=file_io /)
      assert_equal 2, rows.grep(/file_step=save .*exception=Errno::ENOSPC/).size
      assert_equal 1, rows.grep(/result=skipped .*file_step=cleanup reason=target_changed/).size
      refute_includes log.report, doc.name
    end
  end

  def test_selection_and_decoding_diagnostics_hide_paths_sizes_and_contents
    log = Diagnostics.new
    Dir.mktmpdir do |dir|
      path = File.join(dir, "private-report.pdf")
      log.action(:document_send, network: :whatsapp, trigger: :button) do
        assert_nil Document.read(path)
        assert_nil LocalFile.read(path, 8)
        File.binwrite(path, "")
        assert_nil Document.read(path)
        File.binwrite(path, "private-body")
        selected = SelectedFile.new(path, File.lstat(path))
        File.binwrite(path, "changed")
        refute selected.valid?
      end
      log.action(:attachment_save, network: :telegram) do
        assert_equal :format, assert_raises(Failure) { DownloadedFile.decode_bytes("private-data!") }.reason
        assert_equal :format, assert_raises(Failure) { DownloadedFile.decode_sized_bytes("YWJj", 2) }.reason
        assert_equal :format, assert_raises(Failure) { DownloadedFile.decode_sized_bytes("YWJj", 9876543) }.reason
      end
      report = log.report
      rows = report.lines.grep(/point=file_io /).reverse
      assert_equal 7, rows.length
      assert_match(/file_step=select reason=unreadable .*exception=Errno::ENOENT errno=\d+/, rows[0])
      assert_match(/file_step=read reason=unreadable .*exception=Errno::ENOENT/, rows[1])
      assert_includes rows[2], "result=empty point=file_io file_step=select"
      assert_includes rows[3], "file_step=snapshot reason=source_changed"
      assert_includes rows[4], "exception=ArgumentError"
      assert_includes rows[5], "file_step=verify reason=size_mismatch"
      assert_includes rows[6], "file_step=decode reason=size_mismatch"
      assert_equal 2, rows.map { |row| row[/ trace=\S+/] }.uniq.size
      assert_equal 4, rows.grep(/module=whatsapp/).size
      assert_equal 3, rows.grep(/module=telegram/).size
      refute_includes report, dir
      refute_match(/private-|9876543|YWJj/, report)
    end
  end

  def test_input_and_output_failures_keep_their_origin_when_wrapped_as_media_storage
    source_type = Class.new(SelectedFile) do
      def read_source(source, remaining)
        source.define_singleton_method(:read) { |_| raise Errno::EIO, "private-input" }
        super
      end
    end
    log = Diagnostics.new
    Dir.mktmpdir do |dir|
      path = File.join(dir, "private-source.pdf")
      File.binwrite(path, "synthetic")
      source = source_type.new(path, File.lstat(path))
      log.action(:document_send, network: :messenger) do
        error = assert_raises(Failure) { source.snapshot(EltenAPI::Tasks::CancellationToken.new) }
        assert_equal :media_storage, error.reason
        assert_nil error.cause
        transfer = AttachmentTransfer.new
        error = assert_raises(Failure) { transfer.write { raise Errno::ENOSPC, "private-output" } }
        assert_equal :media_storage, error.reason
        assert_nil error.cause
      ensure
        transfer&.close
      end
      rows = log.report.lines.grep(/result=media_storage point=file_io /).reverse
      assert_equal 2, rows.size
      assert_match(/result=media_storage point=media_copy file_step=snapshot progress=0 .*read_ms=\d+ write_ms=0/, log.report)
      assert_match(/file_step=snapshot reason=unreadable .*exception=Errno::EIO/, rows.first)
      assert_match(/file_step=write reason=exception .*exception=Errno::ENOSPC/, rows.last)
      refute_match(/private-|egk-transfer-/, log.report)
    end
  end

  def test_transfer_integrity_and_deferred_cleanup_are_distinct_from_cancellation
    token = EltenAPI::Tasks::CancellationToken.new
    log = Diagnostics.new
    log.action(:video, network: :whatsapp) do
      error = assert_raises(Failure) do
        AttachmentTransfer.receive(nil, 9876543, token) { |t| { "transfer" => t.id, "size" => 1 } }
      end
      assert_equal :media_mismatch, error.reason
      transfer = AttachmentTransfer.new
      path = transfer.write do |out|
        out.write("test")
        out.path
      end
      error = assert_raises(Failure) { transfer.finish(9876543) }
      assert_equal :media_mismatch, error.reason
      transfer.finish(4)
      File.binwrite(path, "changed")
      refute transfer.valid?
      extra = File.join(File.dirname(path), "private-extra")
      marker = File.join(File.dirname(path), "cancel")
      File.binwrite(extra, "held")
      MediaTrace.cleanup(transfer, :video)
      assert_includes log.report, "result=cleanup_failed point=media_cleanup"
      assert File.file?(marker)
      assert_equal "held", File.binread(extra)
      File.delete(marker, extra)
      MediaTrace.cleanup(transfer, :video)
      assert_includes log.report, "result=ok point=media_cleanup"
      transfer.close
      refute File.exist?(File.dirname(path))
      rows = log.report.lines.grep(/point=file_io /).reverse
      assert_equal 4, rows.size
      assert_includes rows[0], "file_step=receive reason=size_mismatch"
      assert_includes rows[1], "file_step=finish reason=size_mismatch"
      assert_includes rows[2], "file_step=verify reason=source_changed"
      assert_match(/result=cleanup_failed .*file_step=cleanup .*exception=Errno::/, rows[3])
      refute_includes log.report, transfer.id
      refute_match(/private-|egk-transfer-|9876543/, log.report)
    ensure
      [marker, extra].compact.each { |file| File.delete(file) if File.file?(file) }
      transfer&.close
    end
  end

  def test_download_cleanup_after_a_short_write
    Dir.mktmpdir do |dir|
      doc = DownloadedFile.new("Report.pdf", "synthetic")
      path = File.join(dir, doc.name)
      file = File.open(path, "wbx", 0o600)
      file.define_singleton_method(:write) { |data| super(data.byteslice(0, 1)) }
      assert_raises(IOError) do
        LocalExport.send(:write_new_file, file, path) { |io| LocalExport.write(io, doc.bytes) }
      end
      assert file.closed?
      refute File.exist?(path)
    end
  end

  def test_selection_creates_immutable_snapshot_in_memory
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Plan Łódź.PDF")
      File.binwrite(path, "\xff\x00".b)
      doc = Document.read(path)
      refute_nil doc
      File.binwrite(path, "changed")
      assert_equal "Plan Łódź.PDF", doc.name
      assert_equal "\xff\x00".b, doc.bytes
      assert doc.bytes.frozen?
      assert doc.name.frozen?
      refute_includes doc.inspect, doc.name
      File.binwrite(path, "")
      assert_nil Document.read(path)
      File.binwrite(path, "a" * Document::MAX_BYTES)
      assert Document.read(path).valid?
      File.open(path, "ab") { |f| f.write("z") }
      large = Document.read(path)
      assert large.valid?
      assert_equal Document::MAX_BYTES + 1, large.size
      assert_instance_of SelectedFile, large.bytes
      File.binwrite(path, "another file")
      refute large.valid?
      assert_nil Document.read(dir)
    end
  end

  def test_local_file_reader_respects_each_limit_and_rejects_non_files
    Dir.mktmpdir do |dir|
      path = File.join(dir, "test.ogg")
      data = "OggS\x00\xff".b
      File.binwrite(path, data)
      assert_equal data, LocalFile.read(path, data.bytesize)
      assert_nil LocalFile.read(path, data.bytesize - 1)
      assert_nil LocalFile.read(dir, 100)
      assert_nil LocalFile.read("test.ogg", 100)
      assert_nil LocalFile.read("https://example.invalid/test.ogg", 100)
    end
  end

  def test_no_paths_commands_invalid_names_or_empty_files
    ["CON.txt", "a\uFE0F.txt", "...pdf", "foo:bar.txt", "../bar.pdf", "foo\\bar.txt", "bar.bat", "bar.txt.exe",
      "abc\u202Efdp.pdf", "test\n.txt", " leading.txt", "a" * 178 + ".txt", "", nil].each do |name|
      refute Document.new(name, "bytes").valid?
    end
    refute Document.new("a.pdf", "").valid?
    refute Document.new("a.pdf", "z" * (Document::MAX_BYTES + 1)).valid?
    assert_nil Document.read("//not-a-machine/doc.txt")
    assert_nil Document.read("\\\\not-a-machine\\doc.txt")
    assert_nil Document.read("relative.txt")
  end

  def test_base64_decoder_checks_limits_and_exact_size_when_declared
    assert_equal 8 * 1024 * 1024, Document::MAX_BASE64_BYTES
    encoded = "A" * Document::MAX_BASE64_BYTES
    assert_equal Document::MAX_BYTES, DownloadedFile.decode_bytes(encoded).bytesize
    [nil, "", "!!!", "!!!=", encoded + "AAAA"].each do |invalid|
      assert_equal :format, assert_raises(Failure) { DownloadedFile.decode_bytes(invalid) }.reason
    end
    [nil, 0, 1, 2, 4, "3"].each do |size|
      assert_equal :format, assert_raises(Failure) { DownloadedFile.decode("a.txt", "YWJj", size) }.reason
    end
    assert_equal "abc", DownloadedFile.decode("a.txt", "YWJj", 3).bytes
  end

  def test_limit_exception_applies_to_whatsapp_document_only
    payload = { "op" => "document", "chat" => "chat", "name" => "a.txt", "data" => "A" * (8 * 1024 * 1024) }
    pipe = WhatsAppPipe.new(nil)
    assert pipe.send(:encode, payload).end_with?("\n")
    assert_raises(Failure) { pipe.send(:encode, payload.merge("op" => "send")) }
    assert_raises(Failure) { TelegramPipe.new(nil).send(:encode, payload) }
    assert_raises(Failure) { pipe.send(:encode, payload.merge("data" => "A" * (8 * 1024 * 1024 + 65536))) }
  end

  def test_document_send_retains_only_description_and_keeps_reply_marker
    Session.token = "session"
    host = Host.new(newest_first: false)
    hub = host.hub = Hub.new(host)
    Communicator::FixtureClient.connect(hub)
    chat = hub.inbox.visible.first
    screen = ThreadActionsTest::Screen.new(hub, View.new(host), chat)
    screen.choice = 0
    screen.define_singleton_method(:pick_document) { |media_kind:| raise unless media_kind == :document; Document.new("Próba.pdf", "content") }
    screen.define_singleton_method(:confirm) { |_| true }
    Form.steps = [proc do |form|
      list, editor = form.fields
      editor.set_text("Szkic")
      list.options_menu.choose(/^Odpowiedz$/)
      refute_includes list.options_menu.options.keys, "Załącz"
      assert_equal ["Wiadomość głosowa", "Wyślij", "Załącz"], form.fields[2, 3].map(&:header)
      form.fields[4].press
      assert_includes list.options.last, "Próba.pdf"
      assert_includes list.options.first, "Odpowiadasz na tę"
      assert_equal "Szkic", editor.text
      assert_equal "Odpowiedź", editor.header
      form.cancel_button.press
    end]
    Form.steps << AttachmentDialog.one_file
    screen.run
    item = hub.history(chat).items.last
    assert_equal 7, item.attachment.bytes
    refute_includes item.inspect, "content"
    assert_nil item.reply_to
  end
end

class MediaWorkflowTest < Minitest::Test
  def add_preview(name, bytes, kind: "document")
    add_attachments
    @pipe.messages.last["media"] = { "kind" => kind, "name" => name, "bytes" => bytes.bytesize }
    @pipe.response = { "id" => "m2", "name" => name || "attachment.ogg", "data" => [bytes].pack("m0") }
    @screen.define_singleton_method(:attachment_directory) { raise "Unexpected save dialog" }
  end

  def test_plain_text_preview_in_either_menu_is_explicit_and_preserves_draft
    original = "Prywatny tekst. Żółć."
    add_preview("Treść.txt", original)
    in_thread do |form, list, files, editor|
      editor.set_text("Szkic")
      form.index = files
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      [list, files].each do |control|
        Form.steps << proc do |preview|
          field = preview.fields.first
          assert_equal "Treść.txt", field.header
          assert_equal EditBox::Flags::ReadOnly | EditBox::Flags::MultiLine, field.type
          assert_equal original, field.text
          preview.timer.call
          preview.cancel_button.press
        end
        control.options_menu.choose(/^Wyświetl tekst$/)
        assert_same files, form.fields[form.index]
        assert_equal "Szkic", editor.text
      end
      assert_equal 2, @pipe.requests.count { |request| request["op"] == "download" }
      refute_includes @hub.diagnostics.report, original
      refute_includes @hub.diagnostics.report, "Treść.txt"
    end
  end

  def test_preview_rejects_changed_or_invalid_content_and_never_uses_an_old_menu
    add_preview("Treść.txt", "a\xff".b)
    in_thread do |_, list, files|
      menu = files.options_menu
      menu.choose(/^Wyświetl tekst$/)
      assert_match(/UTF-8/, @alerts.last)
      @pipe.response["name"] = "Dźwięk.mp3"
      menu.choose(/^Wyświetl tekst$/)
      assert_equal 2, @alerts.size
      list.index = 0
      list.trigger(:move)
      menu.choose(/^Wyświetl tekst$/)
      assert_equal 2, @pipe.requests.count { |request| request["op"] == "download" }
    end
  end

  def test_telegram_preview_requires_explicit_consent_and_same_session
    add_preview("Treść.txt", "Plik")
    @view.define_singleton_method(:telegram?) { |_| true }
    @screen.define_singleton_method(:confirm) { |_| false }
    in_thread do |_, list|
      menu = list.options_menu
      menu.choose(/^Wyświetl tekst$/)
      @screen.define_singleton_method(:confirm) { |_| Session.token = "new-session"; true }
      menu.choose(/^Wyświetl tekst$/)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
    end
  end

  def test_unnamed_audio_preview_plays_from_memory_and_stops_on_session_change
    add_preview(nil, @audio, kind: "audio")
    sound = nil
    in_thread do |_, list, files|
      Form.steps << proc do |preview|
        sound = preview.fields.first
        assert_equal @audio, sound.stream
        assert sound.playing?
        EltenWindow.active = false
        preview.timer.call
        assert sound.paused?
        EltenWindow.active = true
        Session.token = "new-session"
        preview.timer.call
      end
      assert_includes list.options_menu.options.keys, "Odtwórz audio"
      files.options_menu.choose(/^Odtwórz audio$/)
      assert sound.closed
    end
  ensure
    EltenWindow.active = true
  end

  def test_escape_from_audio_preview_keeps_the_open_message_and_editor
    add_preview(nil, @audio, kind: "audio")
    in_thread do |form, list, files, editor|
      editor.set_text("Szkic")
      list.trigger(:select)
      details = form.fields.first
      form.index = files
      sound = nil
      Form.steps << proc do |preview|
        sound = preview.fields.first
        assert sound.playing?
        preview.cancel_button.press
      end
      files.options_menu.choose(/^Odtwórz audio$/)
      assert sound.closed
      assert_same details, form.fields.first
      assert_same files, form.fields[form.index]
      form.index = editor
      form.cancel_button.press
      assert_same list, form.fields[form.index]
      assert_equal "Szkic", editor.text
    end
    assert_equal "Szkic", @hub.drafts[@chat.key]
  end

  def test_large_preview_is_not_offered_while_save_as_is_available
    add_preview("Plik.txt", "a")
    @pipe.messages.last["media"]["bytes"] = DownloadedFile::PREVIEW_BYTES + 1
    in_thread do |_, list, files|
      [list, files].each do |control|
        refute_includes control.options_menu.options.keys, "Wyświetl tekst"
        assert_includes control.options_menu.options.keys, "Zapisz jako"
      end
    end
  end
end

class MessengerProbeTest
  def test_preview_uses_only_the_chosen_album_part
    pipe = album_session(3)
    pipe.message["attachments"].drop(1).each { |part| part.merge!("name" => "Plik.txt", "kind" => "document", "bytes" => 1) }
    with_album_screen do |screen, directory, list, files, _|
      refute_includes files.options_menu.options.keys, "Wyświetl tekst"
      files.index = 1
      Form.steps << proc do |preview|
        assert_equal "2", preview.fields.first.text
        preview.cancel_button.press
      end
      files.options_menu.choose(/^Wyświetl tekst$/)
      screen.choice = 1
      Form.steps << proc do |preview|
        assert_equal "3", preview.fields.first.text
        preview.cancel_button.press
      end
      list.options_menu.choose(/^Wyświetl tekst$/)
      assert_equal 2, pipe.ops.count("media")
      assert_empty Dir.children(directory)
    end
  end
end

class WhatsAppTest
  def test_attachment_type_menu_sends_the_same_bytes_as_different_message_types
    chat = connect
    @hub.define_singleton_method(:poll_supported?) { |_| false }
    screen = ThreadView.new(@hub, View.new(@host), chat)
    chosen = []
    prompts = []
    screen.define_singleton_method(:confirm) { |prompt| prompts << prompt; true }
    screen.define_singleton_method(:pick_document) do |media_kind:|
      chosen << media_kind
      Document.new(chosen.length <= 2 ? "Private.JPG" : "Private.mp4", "synthetic").as_media(media_kind)
    end
    Form.steps = [proc do |form|
      _, editor, voice, attach = form.fields
      assert_kind_of EltenAPI::Controls::OpusRecordButton, voice
      assert_equal "Załącz", attach.header
      editor.set_text("Draft")
      assert_same voice, form.fields[2]
      assert_equal ["Wyślij", "Załącz"], form.fields[3, 2].map(&:header)
      form.index = attach
      form.enter
      assert_empty chosen
      assert_empty prompts
      4.times { form.enter }
      assert_equal "Draft", editor.text
      form.cancel_button.press
    end]
    [nil, 1, 0, 2, 0].each do |index|
      Form.steps << proc do |menu|
        list = menu.fields.first
        assert_equal "Co załączyć?", list.header
        assert_equal %w[Dokumenty Zdjęcie Film], list.options
        if index
          list.index = index
          menu.enter
        else
          menu.cancel_button.press
        end
      end
      Form.steps << AttachmentDialog.one_file if index
    end
    screen.run
    assert_equal %i[image document video document], chosen
    frames = @pipe.requests.select { |p| p["op"] == "document" }
    assert_equal %w[image document video document], frames.map { |p| p.fetch("media_kind", "document") }
    assert_equal %w[Private.JPG Private.JPG Private.mp4 Private.mp4], frames.map { |p| p["name"] }
    assert_equal [["synthetic"].pack("m0")], frames.map { |p| p["data"] }.uniq
    assert_match(/jako zdjęcie/, prompts[0])
    assert_match(/jako film/, prompts[2])
    assert_match(/oryginalny plik/, prompts[3])
    report = @hub.diagnostics.report
    %w[image document video].each { |kind| assert_match(/result=ok point=media_send elapsed_ms=\d+ kind=#{kind} /, report) }
    refute_match(/Private\.|synthetic|Draft/, report)
  ensure
    Form.steps = []
  end

  def test_media_type_must_match_file_even_without_the_picker
    destination = connect
    doc = Document.new("movie.mp4", "bytes")
    assert_equal :document, doc.media_kind
    assert_equal :video, doc.as_media(:video).media_kind
    assert_raises(Failure) { doc.as_media(:image) }
    assert_raises(Failure) { doc.as_media(:audio) }
    [:image, "video", :other].each do |kind|
      assert_equal :format, assert_raises(Failure) { @hub.send_document(destination, doc.with(media_kind: kind)) }.reason
    end
    refute @pipe.requests.any? { |request| request["op"] == "document" }
  end

  def test_send_document_only_on_confirmation_without_draft_and_path
    chat = connect
    doc = Document.new("Łódź 2026.pdf", "mock content\x00".b)
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    prompts = []
    docs = [nil, doc, doc]
    screen.choice = 0
    screen.define_singleton_method(:pick_document) { |media_kind:| raise unless media_kind == :document; docs.shift }
    screen.define_singleton_method(:confirm) { |prompt| prompts << prompt; prompts.length > 1 }
    requests = proc { @pipe.requests.select { |p| p["op"] == "document" } }
    Form.steps = [proc do |form|
      list, editor, voice, attach = form.fields
      assert_kind_of EltenAPI::Controls::OpusRecordButton, voice
      assert_equal ["Wiadomość głosowa", "Załącz"], [voice.header, attach.header]
      assert_empty list.options_menu.options.keys.grep(/Wyślij plik|Pliki i ankiety|Wyślij kilka plików/)
      editor.set_text("Niewysłana wiadomość")
      list.options_menu.choose(/^Odpowiedz$/)
      assert_same voice, form.fields.fetch(form.fields.index(editor) + 1)
      submit = form.fields.fetch(form.fields.index(voice) + 1)
      assert_equal "Wyślij", submit.header
      assert_same attach, form.fields.fetch(form.fields.index(submit) + 1)
      form.index = attach
      2.times { form.enter }
      assert_same attach, form.fields.fetch(form.index)
      assert_empty requests.call
      assert_equal 1, prompts.size
      form.enter
      assert_equal 2, prompts.size
      assert_equal %w[Dokumenty Zdjęcie Film], screen.matches
      assert_includes prompts.last, doc.name
      assert_includes prompts.last, chat.title
      assert_includes prompts.last, "mniej niż 1 kB"
      refute_includes prompts.last, doc.bytes.bytesize.to_s
      assert_equal 1, requests.call.size
      assert_equal({ "op" => "document", "chat" => chat.id, "name" => doc.name,
        "data" => [doc.bytes].pack("m0") }, requests.call.first)
      assert_equal "Niewysłana wiadomość", editor.text
      assert_equal "Odpowiedź", editor.header
      form.cancel_button.press
    end]
    Form.steps << proc { |form| AttachmentDialog.add(form); form.cancel_button.press }
    Form.steps << proc { |form| AttachmentDialog.one_file.call(form); form.cancel_button.press }
    Form.steps << AttachmentDialog.one_file
    screen.run
    assert_equal "Niewysłana wiadomość", @hub.drafts[chat.key]
    %w[cancelled declined ok].each do |result|
      assert_includes @hub.diagnostics.report, "result=#{result} action=document_send surface=composer trigger=button"
    end
    refute_match(/Łódź 2026|mock content|Niewysłana wiadomość/, @hub.diagnostics.report)
  end

  def test_document_send_stops_on_renamed_chat_or_lost_permission
    chat = connect
    @hub.define_singleton_method(:poll_supported?) { |_| false }
    [:title, :readonly].each do |field|
      @hub.inbox.replace(Snapshot.new([chat], [], false))
      screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
      inbox = @hub.inbox
      doc = Document.new("List.txt", "test")
      screen.choice = 0
      screen.define_singleton_method(:pick_document) { |**| doc }
      screen.define_singleton_method(:confirm) do |_|
        changed = field == :title ? chat.with(title: "Nowy tytuł") : chat.with(readonly: true)
        inbox.replace(Communicator::Snapshot.new([changed], [], false))
        true
      end
      Form.steps = [proc do |form|
        form.fields.find { |field| field.header == "Załącz" }.press
        form.cancel_button.press
      end]
      Form.steps << AttachmentDialog.one_file
      screen.run
      refute @pipe.requests.any? { |p| p["op"] == "document" }
    end
  end

  def test_attachment_button_follows_write_access_and_cannot_reopen_after_escape
    chat = connect
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    screen.define_singleton_method(:pick_document) { |**| raise "unexpected picker" }
    attach = nil
    Form.steps = [proc do |form|
      _, editor, voice, attach = form.fields
      editor.set_text("Szkic")
      submit = form.fields.fetch(form.fields.index(voice) + 1)
      assert_equal "Wyślij", submit.header
      form.index = editor
      @hub.inbox.replace(Snapshot.new([chat.with(readonly: true)], [], false))
      assert screen.send(:valid?)
      refute_includes form.fields, attach
      refute_includes form.fields, voice
      refute form.playback_menu.shortcuts.key?("R")
      attach.press
      @hub.inbox.replace(Snapshot.new([chat], [], false))
      assert screen.send(:valid?)
      assert_same voice, form.fields.fetch(form.fields.index(editor) + 1)
      assert_same attach, form.fields.fetch(form.fields.index(submit) + 1)
      assert_same editor, form.fields.fetch(form.index)
      assert_equal "Szkic", editor.text
      form.cancel_button.press
    end]
    screen.run
    attach.press
    refute @pipe.requests.any? { |request| request["op"] == "document" }
  end
end
