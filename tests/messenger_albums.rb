class MessengerProbeTest
  def album_session(count = 3)
    pipe = login_with("device")
    pipe.message.merge!("attachment" => true, "album" => true, "text" => "Wakacje",
      "attachments" => Array.new(count) do |index|
        { "kind" => "photo", "token" => "%032x" % (index + 1), "downloadable" => true, "name" => "Beskidy.jpg" }
      end)
    pipe.define_singleton_method(:call) do |request, token, **options|
      return super(request, token, **options) unless request["op"] == "media"
      token.raise_if_cancelled!
      @requests << request
      raise "wrong target" unless request.values_at("account", "chat", "id") == [@account, "chat", "recent"]
      key = request.fetch("attachment_token")
      data = key.to_i(16).to_s
      if (id = request["transfer"])
        raise "invalid transfer" unless id.match?(/\A[0-9a-f]{32}\z/)
        File.open(File.join(Dir.tmpdir, "egk-transfer-#{id}", "payload"), "wbx", 0o600) { |io| io.write(data) }
        return { "id" => "recent", "size" => data.bytesize, "name" => "Messenger.jpg", "transfer" => id,
          "attachment_token" => key }
      end
      { "id" => "recent", "size" => data.bytesize, "name" => "Messenger.jpg", "data" => [data].pack("m0"),
        "attachment_token" => key }
    end
    pipe
  end

  def with_album_screen
    chat = @hub.inbox.visible.fetch(0)
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    Dir.mktmpdir("egk-album-") do |dir|
      screen.define_singleton_method(:attachment_directory) { dir }
      Form.steps = [proc do |form|
        yield screen, dir, *form.fields.first(3)
        form.cancel_button.press
      end]
      screen.run
      assert_empty Form.steps
    end
  end

  def test_album_tab_enter_save_as_and_save_all_keep_order_and_draft
    pipe = album_session
    with_album_screen do |screen, dir, list, files, edit|
      assert_includes list.options.last, "Wakacje 3 zdjęcia"
      refute_includes list.options_menu.options.keys, "Przekaż wiadomość"
      assert_equal "Załączniki", files.header
      assert_equal 3, files.options.size
      edit.set_text("Mój szkic")
      files.index = 1
      files.trigger(:select)
      assert_equal "2", File.binread(File.join(dir, "Beskidy.jpg"))
      screen.query = "Druga"
      files.options_menu.choose(/^Zapisz jako$/)
      assert_equal "2", File.binread(File.join(dir, "Druga.jpg"))
      screen.choice = -1
      list.options_menu.choose(/^Zapisz jako$/)
      assert_equal 2, pipe.ops.count("media")
      screen.query = "Trzecia"
      screen.choice = 2
      list.options_menu.choose(/^Zapisz jako$/)
      assert_equal "3", File.binread(File.join(dir, "Trzecia.jpg"))
      list.options_menu.choose(/^Zapisz wszystkie załączniki$/)
      assert_equal "Zapisano 3 z 3.", screen.notice
      assert_equal %w[1 2 3], (1..3).map { |i| File.binread(File.join(dir, "Beskidy (#{i}).jpg")) }
      assert_equal "2", File.binread(File.join(dir, "Beskidy.jpg"))
      assert_equal 1, files.index
      assert_equal "Mój szkic", edit.text
      refute_includes @hub.diagnostics.report, "Beskidy"
      refute_includes @hub.diagnostics.report, pipe.message["attachments"].first["token"]
    end
  end

  def test_group_rejects_stale_control_and_wrong_download_identity
    pipe = album_session
    with_album_screen do |screen, dir, list, files, _|
      pipe.message["attachments"].reverse!
      list.options_menu.choose(/^Odśwież wiadomości$/)
      files.trigger(:select)
      refute_includes pipe.ops, "media"
      original = pipe.method(:call)
      pipe.define_singleton_method(:call) do |request, *args, **options|
        response = original.call(request, *args, **options)
        response["attachment_token"] = "0" * 32 if request["op"] == "media" && ops.count("media") == 2
        response
      end
      list.options_menu.choose(/^Zapisz wszystkie załączniki$/)
      assert_match(/Zapisano 1 z 3/, screen.notice)
      assert_equal ["Beskidy.jpg"], Dir.children(dir)
      assert_equal "3", File.binread(File.join(dir, "Beskidy.jpg"))
      assert_equal 2, pipe.ops.count("media")
    end
  end

  def test_album_rejects_a_conflicting_size_but_accepts_files_whose_size_was_unknown
    pipe = album_session
    pipe.message["attachments"].first["bytes"] = 2
    with_album_screen do |_, dir, _, files, _|
      files.trigger(:select)
      assert_empty Dir.children(dir)
      files.index = 1
      files.trigger(:select)
      assert_equal "2", File.binread(File.join(dir, "Beskidy.jpg"))
    end
  end

  def test_unavailable_group_member_does_not_hide_the_rest_or_redirect_selection
    pipe = album_session
    pipe.message["attachments"][1].merge!("downloadable" => false, "bytes" => Document::MAX_BYTES + 1)
    with_album_screen do |screen, dir, list, files, _|
      files.index = 1
      files.trigger(:select)
      assert_equal "Pobieranie tego załącznika jest niedostępne.", screen.notice
      refute_includes files.options_menu.options.keys, "Zapisz jako"
      refute_includes pipe.ops, "media"
      list.options_menu.choose(/^Zapisz dostępne załączniki$/)
      assert_equal "Zapisano 2 z 3.", screen.notice
      assert_equal "1", File.binread(File.join(dir, "Beskidy.jpg"))
      assert_equal "3", File.binread(File.join(dir, "Beskidy (1).jpg"))
    end
  end

  def test_malformed_group_never_falls_back_to_first_photo
    pipe = album_session
    chat = @hub.inbox.visible.fetch(0)
    pipe.message.merge!("media" => { "kind" => "photo" }, "downloadable" => true, "forwardable" => true)
    first = pipe.message["attachments"].first
    [[first, first], [first, nil], [], [first], [first, first.merge("token" => "wrong")]].each do |entries|
      pipe.message["attachments"] = entries
      item = @hub.history(chat).items.fetch(0)
      assert_equal true, item.attachment
      refute @hub.forwardable?(chat, item)
      assert_equal :unsupported, assert_raises(Failure) { @hub.download(chat, item) }.reason
    end
    refute_includes pipe.ops, "media"
  end

  def test_incomplete_album_preserves_total_and_uses_the_single_available_token
    pipe = album_session(1)
    pipe.message["album_size"] = 5
    with_album_screen do |screen, dir, list, files, _|
      assert_includes list.options.last, "Wczytano 1 z 5"
      files.trigger(:select)
      assert_equal "1", File.binread(File.join(dir, "Beskidy.jpg"))
      assert_includes screen.notice, "Beskidy.jpg"
      refute_includes list.options_menu.options.keys, "Zapisz wszystkie załączniki"
    end
  end

  def test_arriving_photos_keep_the_focused_file_even_when_message_id_changes
    pipe = album_session(3)
    pipe.message["album_size"] = 3
    first = pipe.message["attachments"].shift
    with_album_screen do |screen, _, list, files, _|
      files.index = 1
      focused = files.keys.fetch(1)
      pipe.message["attachments"].unshift(first)
      pipe.message["id"] = "newest"
      chat = @hub.inbox.visible.first
      page = @hub.history(chat)
      newer = page.items.first.with(id: "another", attachment: false, text: "Nowa")
      screen.send(:update_history, Page.new([newer, *page.items], nil))
      assert_equal "newest", list.keys.fetch(list.index)
      assert_equal 2, files.index
      assert_equal focused, files.keys.fetch(files.index)
      assert_equal 3, files.options.size
      refute_includes pipe.ops, "media"
    end
  end

  def test_history_does_not_duplicate_a_partially_loaded_album_on_the_previous_page
    pipe = album_session
    chat = @hub.inbox.visible.first
    album = @hub.history(chat).items.fetch(0)
    older = album.with(id: "earlier", attachment: false)
    part = album.with(id: "part", attachment: album.attachment.with(parts: album.attachment.parts.take(1)))
    newer = album.with(id: "next", attachment: false)
    watch = LiveHistory.new(chat, [older, part, newer], "cursor")
    client = @hub.thread_source(chat.key)
    client.define_singleton_method(:history) { |*| Page.new([newer, album], "page") }
    page = watch.fetch(Connections.new(messenger: client), Snapshot.new([chat], [], false), EltenAPI::Tasks::CancellationToken.new)
    assert_equal %w[earlier next recent], page.items.map(&:id)
    assert_equal "cursor", page.cursor
  end

  def test_album_previews_count_photos_without_disclosing_hidden_content
    pipe = album_session(5)
    chat = @hub.inbox.visible.first
    item = @hub.history(chat).items.fetch(0)
    client = @hub.thread_source(chat.key)
    [2, 4, 5, 11, 12, 14, 22, 24, 25].zip(%w[zdjęcia zdjęcia zdjęć zdjęć zdjęć zdjęć zdjęcia zdjęcia zdjęć]).each do |count, noun|
      row = { "preview_kind" => "photo", "preview_count" => count, "preview_text" => "Ferie" }
      assert_equal "Ferie. #{count} #{noun}", client.send(:chat_preview, row)
    end
    assert_includes @hub.message_announcement(chat, item), "Wakacje. 5 zdjęć"
    @hub.configure(["messenger"], false, false, previews: [])
    assert_equal "Nowa wiadomość.", @hub.message_announcement(chat, item)
    refute_includes pipe.ops, "media"
  end

  def test_wait_expiry_keeps_editor_and_session_and_never_resends_on_refresh
    pipe = login_with("device")
    pipe.define_singleton_method(:call) do |request, token, **options|
      result = super(request, token, **options)
      raise Communicator::Failure.new(:send_wait) if request["op"] == "send" && ops.count("send") == 1
      result
    end
    assert_equal :send_wait, MessengerPipe::ERRORS["send_wait"]
    refute BridgePipe::ERRORS.key?("send_wait")
    chat = @hub.inbox.visible.first
    screen = ThreadActionsTest::Screen.new(@hub, View.new(@host), chat)
    Form.steps = [proc do |form|
      list, editor, voice = form.fields
      list.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("Bez powtórek")
      refute_includes form.fields, voice
      submit = form.fields.fetch(form.fields.index(editor) + 1)
      assert_equal "Wyślij", submit.header
      submit.press
      assert_includes screen.notice, "Nie wysłano"
      assert_includes @hub.diagnostics.report, "result=send_wait"
      refute_includes @hub.diagnostics.report, editor.text
      assert @hub.messenger?
      list.options_menu.choose(/^Odśwież wiadomości$/)
      assert_equal 1, pipe.ops.count("send")
      assert_equal "Bez powtórek", editor.text
      submit.press
      assert_equal 2, pipe.ops.count("send")
      assert_equal "recent", pipe.requests.select { |req| req["op"] == "send" }.last["reply_to"]
      assert_equal "", editor.text
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
  end
end
