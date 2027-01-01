class TelegramTest
  module VoiceAPI
    attr_accessor :file, :binary, :path, :cancel_voice, :after_read
    attr_reader :encoded_part

    def dir
      return "/tmp/Żółć/egk-01" if Communicator.linux?
      Communicator.mac? ? "/private/var/folders/Żółć/egk-01" : "C:\\Temp\\Żółć"
    end

    def request(query, token)
      token.raise_if_cancelled!
      kind = query["@type"]
      return super unless %w[downloadFile getFile readFilePart deleteFile openMessageContent].include?(kind)
      requests << query
      case kind
      when "downloadFile"
        file["local"].merge!("path" => path, "is_downloading_completed" => true, "can_be_deleted" => true)
        token.cancel if cancel_voice
        file
      when "getFile" then file
      when "readFilePart"
        after_read&.call
        bytes = file["size"] > Communicator::Document::MAX_BYTES ? binary.byteslice(query.fetch("offset"), query.fetch("count")) : binary
        @encoded_part = [bytes].pack("m0")
        { "@type" => "data", "data" => @encoded_part }
      else { "@type" => "ok" }
      end
    end
  end

  def voice_fixture
    @api.extend(VoiceAPI)
    @api.properties["can_be_saved"] = true
    @api.binary = "OggS".b + "\0" * 22 + "\x01\x13OpusHead" + "\0" * 11
    @api.path = @api.dir + "/voice/a.oga"
    @api.file = { "@type" => "file", "id" => 12, "size" => 47,
      "local" => { "can_be_downloaded" => true, "downloaded_size" => 0, "path" => "" } }
    @private["last_message"]["content"] = { "@type" => "messageVoiceNote",
      "voice_note" => { "voice" => @api.file, "duration" => 5 } }
    @client.history(chat, nil, @token).items.last
  end

  def test_voice_read_and_playback_are_separate
    note = voice_fixture
    assert_equal 5, note.voice_seconds
    assert_equal @api.binary, @client.voice(chat, note, @token)
    assert_empty @api.encoded_part
    assert_equal "deleteFile", @api.methods_called.last
    refute_includes @api.methods_called, "openMessageContent"
    @client.voice_played(chat, note, @token)
    assert_equal "openMessageContent", @api.methods_called.last
    assert_raises(Failure) { @client.voice_played(chat, note, @token) }
    assert_equal 47, @api.requests.find { |q| q["@type"] == "downloadFile" }["limit"]
  end

  def test_large_voice_reads_bounded_parts_before_playback_and_checks_access
    voice_fixture
    @api.binary += "x" * Document::MAX_BYTES
    @api.file["size"] = @api.binary.bytesize
    item = @client.history(chat, nil, @token).items.last
    assert_equal 5, item.voice_seconds
    data = @client.voice(chat, item, @token)
    assert_instance_of AttachmentTransfer, data
    assert_equal @api.binary, data.read(&:read)
    parts = @api.requests.select { |r| r["@type"] == "readFilePart" }
    assert_operator parts.size, :>, 1
    assert_operator parts.map { |r| r["count"] }.max, :<=, AttachmentTransfer::CHUNK
    assert_empty @api.encoded_part
    assert_equal "deleteFile", @api.methods_called.last
    refute_includes @api.methods_called, "openMessageContent"
    @client.voice_played(chat, item, @token)
    assert_equal "openMessageContent", @api.methods_called.last
    @api.binary.setbyte(0, 0)
    assert_equal :format, assert_raises(Failure) { @client.voice(chat, item, @token) }.reason
    assert_raises(Failure) { @client.voice_played(chat, item, @token) }
  ensure
    data&.close
  end

  def test_voice_protection_and_changed_size
    note = voice_fixture
    @api.file["size"] = 6 * 1024 * 1024 + 1
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    @api.file["size"] = 47
    @api.properties["has_protected_content_by_other_user"] = true
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    @private["last_message"]["self_destruct_in"] = 1
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    refute_includes @api.methods_called, "downloadFile"
  end

  def test_voice_rejects_traversal_and_leaves_existing_files_alone
    note = voice_fixture
    @api.path = @api.dir + "\\..\\other.ogg"
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    refute_includes @api.methods_called, "readFilePart"
    @api.file["local"]["path"] = @api.dir + "/existing.ogg"
    assert_equal @api.binary, @client.voice(chat, note, @token)
    refute_includes @api.methods_called, "deleteFile"
  end

  def test_posix_voice_and_cleanup_stay_within_the_same_workspace
    original = Programs.method(:platform_target)
    %w[osx-arm64 linux-x64 linux-arm64].each do |target|
      Programs.define_singleton_method(:platform_target) { target }
      note = voice_fixture
      @api.path = @api.dir + "/voice/clip.oga"
      assert_equal @api.binary, @client.voice(chat, note, @token)
      assert_equal "deleteFile", @api.methods_called.last
      ["/", "/../other", "-else/clip.oga", "//voice.oga", "/voice/./a", "/voice\\..\\b"].each do |suffix|
        @api.file["local"]["path"] = @api.dir + suffix
        refute @client.send(:cached_media?, @api.file)
      end
    end
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_voice_invalid_binary_is_cleaned
    note = voice_fixture
    @api.binary = "!" * 47
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    assert_equal "deleteFile", @api.methods_called.last
    assert_raises(Failure) { @client.voice_played(chat, note, @token) }
  end

  def test_voice_rejects_an_extra_byte_even_when_the_base64_length_matches
    note = voice_fixture
    @api.binary += "\x00"
    assert_equal :format, assert_raises(Failure) { @client.voice(chat, note, @token) }.reason
    assert_empty @api.encoded_part
    assert_equal "deleteFile", @api.methods_called.last
    assert_raises(Failure) { @client.voice_played(chat, note, @token) }
  end

  def test_abandoned_telegram_media_response_only_erases_the_part
    part = +"encoded"
    text = +"message"
    Secrets.erase_media("event" => { "@type" => "data", "data" => part })
    Secrets.erase_media("event" => { "@type" => "message", "data" => text })
    assert_empty part
    assert_equal "message", text
  end

  def test_voice_cancelled_download_is_cleaned
    note = voice_fixture
    @api.cancel_voice = true
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.voice(chat, note, @token) }
    assert_equal "deleteFile", @api.methods_called.last
  end

  def file_fixture(kind = "document", name = "Mój plik.pdf", mime: nil)
    voice_fixture
    media = { "file_name" => name, kind => @api.file }
    media["mime_type"] = mime if mime
    @private["last_message"]["content"] = { "@type" => "message#{kind.capitalize}", kind => media }
    @client.history(chat, nil, @token).items.last
  end

  def test_telegram_audio_download_keeps_track_separate_from_voice_note
    [[nil, "audio/ogg", "Telegram.ogg"], ["", "audio/mpeg", "Telegram.mp3"],
      [nil, "audio/mp4", "Telegram.m4a"], ["Utwór.ogg", "audio/ogg", "Utwór.ogg"]].each do |name, mime, expected|
      message = file_fixture("audio", name, mime: mime)
      assert_kind_of DownloadableMedia, message.attachment
      assert_nil message.voice_seconds
      assert_equal "audio", message.attachment.kind
      result = @client.download(chat, message, @token)
      assert_equal expected, result.name
      assert_equal @api.binary, result.bytes
      assert_equal "deleteFile", @api.methods_called.last
      @api.properties["can_be_saved"] = false
      assert_raises(Failure) { @client.verify_download(chat, message, @token) }
    ensure
      result&.close
    end
    refute_includes @api.methods_called, "openMessageContent"
    assert_equal 4, @api.methods_called.count("readFilePart")
  end

  def test_telegram_audio_mime_never_repairs_unsafe_names_or_changes_documents
    [["document", nil, "audio/ogg"], ["audio", "../song.ogg", "audio/ogg"],
      ["audio", "", "text/plain"], ["audio", nil, nil]].each do |kind, name, mime|
      message = file_fixture(kind, name, mime: mime)
      refute_kind_of DownloadableMedia, message.attachment
      assert_raises(Failure) { @client.download(chat, message, @token) }
    end
    refute_includes @api.methods_called, "downloadFile"
  end

  def test_downloads_without_playback_or_opening_messages
    note = voice_fixture
    result = @client.download(chat, note, @token)
    assert_empty @api.encoded_part
    assert_equal "Telegram.ogg", result.name
    assert_equal @api.binary, result.bytes
    assert_raises(Failure) { @client.voice_played(chat, note, @token) }
    assert_equal "deleteFile", @api.methods_called.last
    refute_includes @api.methods_called, "openMessageContent"
    %w[document audio video].zip(["Mój plik.pdf", "utwór.mp3", "film.mp4"]).each do |kind, name|
      file = file_fixture(kind, name)
      assert_kind_of DownloadableMedia, file.attachment
      result = @client.download(chat, file, @token)
      assert_equal name, result.name
      assert_equal @api.binary, result.bytes
      assert_equal "deleteFile", @api.methods_called.last
    end
  end

  def test_selects_largest_photo_and_downloads_in_parts
    voice_fixture
    variants = [@api.file.merge("id" => 1, "size" => 11), @api.file, @api.file.merge("id" => 13, "size" => 8_000_000)]
    @private["last_message"]["content"] = { "@type" => "messagePhoto",
      "photo" => { "sizes" => variants.map { |file| { "photo" => file } } } }
    image = @client.history(chat, nil, @token).items.last
    assert_equal 8_000_000, image.attachment.bytes
    @api.file = variants.last
    @api.binary = "x".b * 8_000_000
    result = @client.download(chat, image, @token)
    assert_equal "Telegram.jpg", result.name
    assert_equal 13, @api.requests.find { |request| request["@type"] == "downloadFile" }["file_id"]
    assert_equal 8_000_000, result.size
    assert_instance_of AttachmentTransfer, result.bytes
    assert_equal 16, @api.methods_called.count("readFilePart")
    Dir.mktmpdir { |dir| assert_equal @api.binary, File.binread(result.save_in(dir)) }
    assert_empty @api.encoded_part
    assert_equal "deleteFile", @api.methods_called.last
  ensure
    result&.close
  end

  def test_video_note_without_filename_uses_nested_video_and_respects_protection
    voice_fixture
    @private["last_message"]["content"] = { "@type" => "messageVideoNote",
      "video_note" => { "duration" => 5, "video" => @api.file } }
    note = @client.history(chat, nil, @token).items.last
    assert_equal "video_note", note.attachment.kind
    assert_equal 47, note.attachment.bytes
    assert_nil note.voice_seconds
    assert_equal "Telegram.mp4", @client.download(chat, note, @token).name
    @api.properties["can_be_saved"] = false
    assert_raises(Failure) { @client.download(chat, note, @token) }
    @api.properties["can_be_saved"] = true
    @private["last_message"]["content"]["is_secret"] = true
    assert_raises(Failure) { @client.download(chat, note, @token) }
    assert_equal 1, @api.methods_called.count("readFilePart")
  end

  def test_direct_video_keeps_safe_names_and_uses_telegram_fallbacks
    [
      ["video", "Żółty film.mov", "video/quicktime", "Żółty film.mov"],
      ["video", nil, "video/quicktime", "Telegram.mov"],
      ["video", "", "video/3gpp", "Telegram.3gp"],
      ["video", nil, nil, "Telegram.video"],
      ["animation", "", "video/mp4", "Telegram.mp4"]
    ].each do |kind, name, mime, expected|
      message = file_fixture(kind, name, mime: mime)
      assert_kind_of DownloadableMedia, message.attachment
      assert_equal kind, message.attachment.kind
      assert_equal expected, message.attachment.name
      result = @client.download(chat, message, @token)
      assert_equal expected, result.name
      assert_equal @api.binary, result.bytes
      assert_equal "deleteFile", @api.methods_called.last
    ensure
      result&.close
    end
    refute_includes @api.methods_called, "openMessageContent"
  end

  def test_video_names_do_not_relax_document_or_audio_rules
    %w[document audio].each do |kind|
      %w[film.mov film.3gp film.video].each do |name|
        message = file_fixture(kind, name, mime: "video/quicktime")
        refute_kind_of DownloadableMedia, message.attachment
        assert_raises(Failure) { @client.download(chat, message, @token) }
      end
    end
    message = file_fixture("video", "../film.mov", mime: "video/quicktime")
    refute_kind_of DownloadableMedia, message.attachment
    assert_raises(Failure) { @client.download(chat, message, @token) }
    refute_includes @api.methods_called, "downloadFile"
  end

  def test_unnamed_video_is_rechecked_before_and_after_download
    message = file_fixture("video", "", mime: "video/quicktime")
    content = @private["last_message"]["content"]
    %w[is_secret has_spoiler].each do |key|
      content[key] = true
      assert_raises(Failure) { @client.download(chat, message, @token) }
      content.delete(key)
    end
    refute_includes @api.methods_called, "downloadFile"
    @api.after_read = proc { content["video"]["mime_type"] = "video/3gpp" }
    assert_raises(Failure) { @client.download(chat, message, @token) }
    assert_equal "deleteFile", @api.methods_called.last
  end

  def test_verify_download_checks_video_access_without_opening_or_reading_the_file
    message = file_fixture("video", "PoufnyFilm.mp4", mime: "video/mp4")
    destination = chat
    @api.requests.clear
    @api.properties.merge!("can_be_forwarded" => false, "can_be_copied" => false)
    @api.file["local"].merge!("is_downloading_completed" => true, "path" => "private/cache")
    assert_equal true, @client.verify_download(destination, message, @token)
    assert_equal %w[getChat getMessage getMessageProperties], @api.methods_called
    @api.properties["can_be_saved"] = false
    assert_equal :unavailable, assert_raises(Failure) { @client.verify_download(destination, message, @token) }.reason
    @api.properties["can_be_saved"] = true
    %w[has_protected_content_by_current_user has_protected_content_by_other_user].each do |key|
      @api.properties[key] = true
      assert_equal :unavailable, assert_raises(Failure) { @client.verify_download(destination, message, @token) }.reason
      @api.properties.delete(key)
    end
    @private["has_protected_content"] = true
    assert_equal :unavailable, assert_raises(Failure) { @client.verify_download(destination, message, @token) }.reason
    assert_equal 4, @api.methods_called.count("getMessageProperties")
    assert_empty @api.methods_called - %w[getChat getMessage getMessageProperties]
    refute_match(/PoufnyFilm|private\/cache/, @log.report)
  end

  def test_verify_download_rejects_replaced_or_deleted_video_and_another_account
    message = file_fixture("video", "Film.mp4", mime: "video/mp4")
    destination = chat
    @api.requests.clear
    foreign = message.with(attachment: DownloadableMedia.new(**message.attachment.to_h))
    assert_equal :unavailable, assert_raises(Failure) { @client.verify_download(destination, foreign, @token) }.reason
    assert_empty @api.requests
    item = @private["last_message"]
    content = item["content"]
    changes = [[@api.file, "id", 44], [@api.file, "size", 48], [content, "caption", { "text" => "Nowy podpis" }],
      [content, "has_spoiler", true], [item, "auto_delete_in", 1], [item, "edit_date", item["date"] + 1]]
    changes.each do |row, key, value|
      saved = row.dup
      row[key] = value
      assert_equal :unavailable, assert_raises(Failure) { @client.verify_download(destination, message, @token) }.reason
      row.replace(saved)
    end
    assert @client.verify_download(destination, message, @token)
    @api.messages.fetch(2).delete(item)
    assert_equal :unavailable, assert_raises(Failure) { @client.verify_download(destination, message, @token) }.reason
    @api.account_id = "3"
    assert_equal :expired, assert_raises(Failure) { @client.verify_download(destination, message, @token) }.reason
    assert_empty @api.methods_called - %w[getChat getMessage getMessageProperties]
  end

  def test_invalid_name_rejected_and_large_file_size_rechecked
    ["../secret.pdf", "program.exe", "CON.txt"].each do |name|
      message = file_fixture("document", name)
      assert_instance_of MediaInfo, message.attachment
      assert_raises(Failure) { @client.download(chat, message, @token) }
    end
    file_fixture
    @api.file["size"] = Document::MAX_BYTES + 1
    message = @client.history(chat, nil, @token).items.last
    assert_kind_of DownloadableMedia, message.attachment
    assert_raises(Failure) { @client.download(chat, message, @token) }
    assert_includes @api.methods_called, "downloadFile"
    assert_equal "deleteFile", @api.methods_called.last
  end

  def test_stale_or_protected_attachment_is_not_downloaded
    message = file_fixture
    @api.file["id"] += 1
    assert_raises(Failure) { @client.download(chat, message, @token) }
    @api.file["id"] -= 1
    @api.properties["can_be_saved"] = false
    assert_raises(Failure) { @client.download(chat, message, @token) }
    @api.properties["can_be_saved"] = true
    content = @private["last_message"]["content"]
    content["has_spoiler"] = true
    assert_raises(Failure) { @client.download(chat, message, @token) }
    content.delete("has_spoiler")
    content["caption"] = { "entities" => [{ "type" => { "@type" => "textEntityTypeSpoiler" } }] }
    assert_raises(Failure) { @client.download(chat, message, @token) }
    content.delete("caption")
    @private["last_message"]["auto_delete_in"] = 1
    assert_raises(Failure) { @client.download(chat, message, @token) }
    refute_includes @api.methods_called, "downloadFile"
  end

  def test_telegram_save_as_reports_revoked_file_access_while_chat_is_available
    original_session = Session.token
    Session.token = "sim"
    file_fixture
    @private["unread_count"] = 0
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, routes: { "telegram" => "direct" })
    hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
    screen = ThreadView.new(hub, View.new(host), chat)
    alerts = []
    screen.define_singleton_method(:alert) { |text| alerts << text }
    Dir.mktmpdir do |directory|
      screen.define_singleton_method(:attachment_directory) { directory }
      screen.define_singleton_method(:input_text) { |_, text:, **| text }
      Form.steps = [proc do |form|
        @api.properties["can_be_saved"] = false
        form.fields.first.options_menu.choose(/^Zapisz jako$/)
        assert_equal ["Załącznik zmienił się lub jest niedostępny."], alerts
        assert hub.telegram?
        refute_includes @api.methods_called, "downloadFile"
        assert_empty Dir.children(directory)
        form.cancel_button.press
      end]
      screen.run
    end
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = original_session
  end

  def test_download_rechecks_permissions_after_read_and_cleans_owned_file
    message = file_fixture
    @api.after_read = proc { @api.properties["has_protected_content_by_other_user"] = true }
    assert_raises(Failure) { @client.download(chat, message, @token) }
    assert_equal 2, @api.methods_called.count("getMessageProperties")
    assert_equal "deleteFile", @api.methods_called.last
    refute_includes @api.methods_called, "openMessageContent"
  end

  def test_voice_rejects_replaced_or_spoilered_media
    note = voice_fixture
    @api.file["id"] += 1
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    @api.file["id"] -= 1
    @private["last_message"]["content"]["has_spoiler"] = true
    assert_raises(Failure) { @client.voice(chat, note, @token) }
    refute_includes @api.methods_called, "downloadFile"
  end

  def test_download_checks_identity_after_read_and_cleans_on_cancellation
    message = file_fixture
    @api.after_read = proc { @api.account_id = "2" }
    assert_raises(Failure) { @client.download(chat, message, @token) }
    assert_equal "deleteFile", @api.methods_called.last
    @api.account_id = "1"
    @api.after_read = nil
    message = file_fixture
    @api.cancel_voice = true
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.download(chat, message, @token) }
    assert_equal "deleteFile", @api.methods_called.last
  end
end
