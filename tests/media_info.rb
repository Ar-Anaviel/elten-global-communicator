class MediaInfoTest < Minitest::Test
  include Communicator
  include Communicator::MediaLabels

  def test_media_size_units_and_separators_follow_the_selected_language
    Language.select("pl")
    assert_equal "0 kB", MediaSize.text(0)
    assert_equal "mniej niż 1 kB", MediaSize.text(1)
    assert_equal "mniej niż 1 kB", MediaSize.text(999)
    assert_equal "1 kB", MediaSize.text(1000)
    assert_equal "1,02 kB", MediaSize.text(1024)
    assert_equal "1 MB", MediaSize.text(1_000_000)
    assert_equal "1,23 MB", MediaSize.text(1_234_567)
    assert_equal "1 GB", MediaSize.text(1_000_000_000)
    assert_equal "2,5 GB", MediaSize.text(2_500_000_000)
    Language.select("en")
    assert_equal "less than 1 kB", MediaSize.text(999)
    assert_equal "1.02 kB", MediaSize.text(1024)
    assert_equal "1.23 MB", MediaSize.text(1_234_567)
    assert_equal "2.5 GB", MediaSize.text(2_500_000_000)
  ensure
    Language.select("auto")
  end

  def test_incomplete_file_information_does_not_create_names_or_open_a_path
    ["C:\\Temp\\test.exe", "//server/private", "https://example.org", "foo:bar", "a\u202eb.txt", "a\tb", 9, nil].each do |bad|
      info = MediaInfo.build("document", bad, -1, 0)
      assert_nil info.name
      assert_nil info.bytes
      assert_nil info.seconds
    end
    refute MediaInfo.whatsapp("media" => { "kind" => "photo" })
    assert_equal true, MediaInfo.whatsapp("attachment" => true, "media" => { "kind" => "arbitrary" })
    assert_equal false, MediaInfo.beeper(nil)
  end

  def test_media_duration_in_all_routes_is_independent_of_editor_and_storage_thresholds
    [901, 3601, 86_401, 604_801, MediaInfo::MAX_SECONDS].each do |seconds|
      assert_equal seconds, MediaInfo.voice_duration(seconds)
      assert_equal seconds, MediaInfo.beeper([{ "type" => "audio", "duration" => seconds }]).seconds
      assert_equal seconds, MediaInfo.telegram("@type" => "messageAudio", "audio" => { "duration" => seconds }).seconds
      assert_equal seconds, MediaInfo.whatsapp("attachment" => true, "media" => { "kind" => "voice", "seconds" => seconds }).seconds
    end
    assert_equal 0, MediaInfo.voice_duration(0)
    [nil, -1, "901", 3.5, MediaInfo::MAX_SECONDS + 1].each { |value| assert_nil MediaInfo.voice_duration(value) }
    assert_nil MediaInfo.build("voice", nil, 100, MediaInfo::MAX_SECONDS + 1).seconds
  end

  def test_beeper_no_identifiers_and_multiple_attachments
    first = { "type" => "img", "id" => "mxc://sensitive", "fileName" => "Zdjęcie.jpg",
      "fileSize" => 2097, "posterImg" => "private" }
    info = MediaInfo.beeper([first])
    assert_equal MediaInfo.new("photo", "Zdjęcie.jpg", 2097, nil, 1), info
    many = MediaInfo.beeper([first, first.merge("type" => "video")])
    assert_equal 2, many.count
    assert_nil many.name
    assert_equal "voice", MediaInfo.beeper([{ "isVoiceNote" => true }]).kind
    assert_equal "sticker", MediaInfo.beeper([{ "isSticker" => true }]).kind
  end
end

class WhatsAppTest
  def test_history_keeps_long_voice_message_playable
    @pipe.messages = [{ "id" => "m1", "sender" => "Jan", "time" => 1720000000, "text" => "",
      "mine" => false, "voice" => true, "duration" => 86_401, "attachment" => true,
      "media" => { "kind" => "voice", "seconds" => 86_401, "bytes" => 128 } }]
    item = @hub.history(connect).items.first
    assert_equal 86_401, item.voice_seconds
    assert_equal 86_401, item.attachment.seconds
  end

  def test_whatsapp_document_is_not_downloaded_and_keeps_caption
    @pipe.messages = [{ "id" => "m1", "sender" => "Jan", "time" => 1720000000, "text" => "Zestawienie",
      "mine" => false, "attachment" => true, "media" => { "kind" => "document", "name" => "Łódź.pdf", "bytes" => 1024 } }]
    item = @hub.history(connect).items.first
    assert_nil item.voice_seconds
    assert_equal "Zestawienie", item.text
    assert_equal MediaInfo.new("document", "Łódź.pdf", 1024, nil, 1), item.attachment
    assert_equal "history", @pipe.requests.last["op"]
    refute_includes @hub.diagnostics.report, "Łódź"
  end
end

class TelegramTest
  def test_file_name_size_spoilers_and_duration_without_file_queries
    content = { "@type" => "messageDocument", "document" => { "file_name" => "wykaz.pdf",
      "document" => { "size" => 831, "local" => { "path" => "secret" } } } }
    @api.messages[2].first["content"] = content
    @api.messages[2].last["content"] = { "@type" => "messageVideo", "video" => { "duration" => 87 } }
    video, doc = @client.history(chat, nil, @token).items
    assert_equal MediaInfo.new("document", "wykaz.pdf", 831, nil, 1), doc.attachment
    assert_equal MediaInfo.new("video", nil, nil, 87, 1), video.attachment
    content["has_spoiler"] = true
    assert_equal true, @client.history(chat, nil, @token).items.last.attachment
    content.delete("has_spoiler")
    content["caption"] = { "text" => "ukryte", "entities" => [{ "type" => { "@type" => "textEntityTypeSpoiler" } }] }
    hidden = @client.history(chat, nil, @token).items.last
    assert_equal true, hidden.attachment
    refute_includes hidden.text, "ukryte"
    refute_includes @api.methods_called, "downloadFile"
  end
end

class ThreadFiltersTest
  def test_attachment_kinds_search_and_details
    @items[2] = @items[2].with(text: "Plan", attachment: MediaInfo.build("document", "Podróż.pdf", 827, nil))
    @items[3] = @items[3].with(text: "", attachment: MediaInfo.build("voice", nil, nil, 7))
    open_thread do
      assert_match(/Plan Dokument\. Podróż\.pdf\r\n\r\n.*10:31\z/, @list.options[2])
      assert_includes @screen.send(:attachment_label, @items[2], details: true), "Rozmiar mniej niż 1 kB"
      assert_equal 1, filter(5, 0).size
      assert_equal 2, @list.index
      assert_equal 2, filter(3, 0).size
      assert_equal 3, @list.index
      refute @list.options_menu.options.keys.any? { |key| key.start_with?("Odtwórz") }
      assert_equal 1, filter(4, 0).size
      assert_equal 2, @list.index
      @screen.define_singleton_method(:input_text) { |*, **| "PODRÓŻ" }
      @screen.answers = [0]
      @list.options_menu.shortcuts.fetch("f").call
      assert_equal 2, @list.index
    end
  end
end
