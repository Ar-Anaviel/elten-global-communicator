class TelegramTest
  class UploadPipe
    attr_reader :parts, :events, :requests, :sizes, :content
    attr_accessor :mode, :restricted, :group_status, :outside, :user_info

    def initialize(fixture)
      @fixture = fixture
      @parts, @events, @requests, @sizes = [], [], [], []
      @group_status = { "@type" => "chatMemberStatusMember" }
    end

    def types = @requests.map { |query| query["@type"] }
    def message = @requests.find { |query| query["@type"] == "sendMessage" }

    def call(frame, token)
      token.raise_if_cancelled!
      return { "event" => @events.shift } if frame["op"] == "receive"
      query = frame.fetch("query")
      @requests << query
      @sizes << JSON.generate(frame).bytesize + 1
      response = case query["@type"]
      when "getUserFullInfo"
        { "@type" => "userFullInfo", "has_restricted_voice_and_video_note_messages" => !!restricted }.merge(user_info || {})
      when "getBasicGroup"
        { "@type" => "basicGroup", "id" => query["basic_group_id"], "is_active" => true, "status" => group_status }
      when "sendMessage" then submit(query, token)
      when "writeGeneratedFilePart"
        @parts << [query.fetch("offset"), query.fetch("data").unpack1("m0")]
        if @parts.one?
          emit("updateFile", "file" => { "id" => 98, "remote" => { "is_uploading_active" => true } })
          emit("updateFile", "file" => { "id" => 55, "remote" => { "is_uploading_active" => true } }) if mode == :progress
        end
        emit("updateFileGenerationStop", "generation_id" => "42") if mode == :stopped
        token.cancel if mode == :cancel
        { "@type" => "ok" }
      when "finishFileGeneration"
        complete(query) unless query["error"]
        { "@type" => "ok" }
      when "getFile"
        path = outside ? "C:/outside/file.txt" : "C:/tmp/egc-td-upload/documents/test.txt"
        { "@type" => "file", "id" => 55, "local" => { "can_be_deleted" => true, "path" => path } }
      when "deleteFile" then { "@type" => "ok" }
      else @fixture.request(query, token)
      end
      @events << response.merge("@client_id" => 12, "@extra" => query.fetch("@extra"))
      @events.concat(@late) if @late
      @late = nil
      {}
    end

    def emit(type, fields)
      @events << fields.merge("@client_id" => 12, "@type" => type)
    end

    def submit(query, token)
      input = query.fetch("input_message_content")
      @chat = query["chat_id"]
      if input["@type"] == "inputMessagePoll"
        pending = @fixture.request(query, token)
        return pending unless mode == :pending_poll
        emit("updateMessageSendSucceeded", "old_message_id" => pending["id"], "message" => pending.merge("id" => 91))
        @late = [@events.pop]
        return pending.merge("sending_state" => { "@type" => "messageSendingStatePending" })
      end
      type = input["@type"].delete_prefix("inputMessage")
      field = type == "VoiceNote" ? "voice_note" : type.downcase
      file = input.fetch(field).fetch(field)
      start = file.slice("conversion", "original_path").merge("generation_id" => "42", "destination_path" => "ignored")
      start["original_path"] = "different.txt" if mode == :mismatch
      emit("updateFileGenerationStart", start.merge("conversion" => "unrelated", "generation_id" => "11"))
      emit("updateFileGenerationStart", start) unless mode == :timeout
      @late = [@events.pop] if mode == :late
      td_file = { "@type" => "file", "id" => 55, "size" => file["expected_size"] }
      data = if type == "Photo"
        sizes = [{ "type" => "t", "photo" => td_file.merge("id" => 44) }]
        sizes << { "type" => "i", "photo" => td_file } unless mode == :only_thumbnail
        sizes << { "type" => "i", "photo" => td_file.merge("id" => 79) } if mode == :ambiguous
        { "sizes" => sizes }
      else
        { (type == "VoiceNote" ? "voice" : field) => td_file, "file_name" => file["original_path"],
          "duration" => input[field]["duration"] }
      end
      @content = { "@type" => "message#{type}", field => data }
      @content["caption"] = input["caption"] if input["caption"]
      @content = { "@type" => "messageDocument", "document" => { "document" => td_file } } if mode == :wrong_media
      { "@type" => "message", "id" => 77, "is_outgoing" => true, "chat_id" => @chat,
        "sending_state" => { "@type" => "messageSendingStatePending" }, "content" => @content }
    end

    def complete(query)
      emit("updateFileGenerationStop", "generation_id" => query.fetch("generation_id"))
      emit("updateFile", "file" => { "id" => 55, "remote" => { "is_uploading_completed" => true } })
      sent = { "@type" => "message", "chat_id" => @chat, "is_outgoing" => true, "id" => 90, "content" => @content }
      if mode == :caption_unknown
        sent["content"] = @content.except("caption")
      elsif %i[caption_empty caption_changed caption_cleaned].include?(mode)
        text = { caption_empty: "", caption_changed: "ZmienionyTekst", caption_cleaned: "PrywatnyPodpis\nDruga linia" }
        sent["content"] = @content.merge("caption" => { "@type" => "formattedText", "text" => text.fetch(mode) })
      end
      emit("updateMessageSendSucceeded", "old_message_id" => 77, "message" => sent.merge("chat_id" => 12))
      emit("updateMessageSendSucceeded", "old_message_id" => 51, "message" => sent.merge("id" => 123))
      if mode == :rejected
        emit("updateMessageSendFailed", "old_message_id" => 77, "message" => sent, "error" => { "code" => 403 })
      else
        emit("updateMessageSendSucceeded", "old_message_id" => 77, "message" => sent)
        @late = [@events.pop] if mode == :late
      end
    end
  end

  def upload_chat(group: false, pipe: UploadPipe)
    @private["permissions"].merge!("can_send_voice_notes" => true, "can_send_audios" => true, "can_send_documents" => true,
      "can_send_photos" => true, "can_send_videos" => true, "can_send_polls" => true)
    @private["default_disable_notification"] = true
    add_group["permissions"].merge!(@private["permissions"]) if group
    @wire = pipe.new(@api)
    @upload_api = TelegramAPI.new(@wire, @log)
    auth = Struct.new(:step) { def accept(_event) = nil }.new(:td_ready)
    @upload_api.instance_variable_set(:@auth, auth)
    @upload_api.instance_variable_set(:@client, 12)
    @upload_api.instance_variable_set(:@account_id, @api.account_id)
    @upload_api.instance_variable_set(:@display_name, @api.display_name)
    @upload_api.instance_variable_set(:@dir, "C:/tmp/egc-td-upload")
    @client = Telegram.new(@upload_api, @log)
    snapshot.chats.last
  end

  def upload_note(channels = 1)
    header = "OggS\x00\x02".b + "\0" * 20 + "\x01\x13OpusHead\x01".b + channels.chr + "\0" * 9
    VoiceNote.new(header.freeze, 3)
  end

  def upload_png(width = 1, height = 1)
    data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=".unpack1("m0")
    data[16, 8] = [width, height].pack("NN")
    data[29, 4] = [Zlib.crc32(data.byteslice(12, 17))].pack("N")
    data.freeze
  end

  def upload_mp4(codec: "avc1", handler: "vide", rotated: false, streamable: true, wide: false)
    box = ->(tag, data) { [data.bytesize + 8, tag].pack("Na4") + data }
    timing = if wide
      "\x01".b + "\0" * 19 + [1_000, 3_100].pack("NQ>")
    else
      "\0" * 12 + [1_000, 3_100].pack("NN")
    end
    matrix = rotated ? [0, 65_536, 0, -65_536, 0] : [65_536, 0, 0, 0, 65_536]
    track = box["tkhd", "\0" * 40 + matrix.pack("l>5") + "\0" * 24]
    entry = box[codec, "\0" * 24 + [640, 480].pack("n2") + "\0" * 50 + box["avcC", "\x01".b + "\0" * 8]]
    samples = box["stsd", [0, 1].pack("NN") + entry]
    media = box["mdhd", timing] + box["hdlr", "\0" * 8 + handler] + box["minf", box["stbl", samples]]
    movie = box["moov", box["mvhd", timing] + box["trak", track + box["mdia", media]]]
    payload = box["mdat", "synthetic-avc1"]
    (box["ftyp", "isom\0\0\0\0"] + (streamable ? movie + payload : payload + movie)).freeze
  end

  def outgoing_media(destination)
    @private["last_message"].merge!("is_outgoing" => true, "content" => @wire.content)
    message = @client.history(destination, nil, @token).items.last
    assert message.mine
    message.attachment
  end

  def test_telegram_attachment_button_is_after_submit_and_keeps_reply_and_draft
    check_telegram_attachments(group: false)
  end

  def test_telegram_group_has_poll_and_documents_except_while_replying
    check_telegram_attachments(group: true)
  end

  def check_telegram_attachments(group:)
    previous = Session.token
    Session.token = "sim"
    row = group ? add_group : @private
    row["permissions"].merge!("can_send_voice_notes" => true, "can_send_documents" => true, "can_send_polls" => group)
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, routes: { "telegram" => "direct" })
    hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
    destination = snapshot.chats.find { |current| current.group == group }
    screen = ThreadView.new(hub, View.new(host), destination)
    choices, selected = [], []
    indices = [0, 1, 2, 0]
    samples = { document: Document.new("Plan.txt", "a"),
      image: Document.new("Plan.png", upload_png).as_media(:image),
      video: Document.new("Plan.mp4", upload_mp4).as_media(:video) }
    screen.define_singleton_method(:choose_index) { |options, **| choices << options; indices.shift }
    screen.define_singleton_method(:pick_document) { |media_kind:| selected << media_kind; samples.fetch(media_kind) }
    Form.steps = [proc do |form|
      list, editor, voice, attach = form.fields
      assert_kind_of EltenAPI::Controls::OpusRecordButton, voice
      assert_equal ["Wiadomość głosowa", "Załącz"], [voice.header, attach.header]
      assert_empty list.options_menu.options.keys.grep(/Wyślij plik|Pliki i ankiety|Wyślij kilka plików/)
      attach.press
      attach.press
      list.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("Szkic")
      assert_same voice, form.fields.fetch(form.fields.index(editor) + 1)
      submit = form.fields.fetch(form.fields.index(voice) + 1)
      assert_equal "Wyślij", submit.header
      assert_same attach, form.fields.fetch(form.fields.index(submit) + 1)
      attach.press
      attach.press
      assert_equal "Szkic", editor.text
      assert_equal "Odpowiedź", editor.header
      basic = %w[Dokumenty Zdjęcie Film]
      initial = group ? %w[Dokument/Ankieta Zdjęcie Film] : basic
      assert_equal [initial, initial, basic, basic], choices
      assert_equal [:document, :image, :video, :document], selected
      form.cancel_button.press
    end]
    4.times do |index|
      Form.steps << proc do |form|
        list = form.fields.first
        assert_equal ["Dodaj nowy plik"], list.options
        caption = form.fields.find { |field| field.header == "Podpis lub tekst wiadomości" }
        assert_empty caption.text
        caption.set_text("Osobny podpis")
        with_polls = group && index.zero?
        assert_equal with_polls, form.fields.any? { |field| field.header == "Dodaj ankietę" }
        list.trigger(:select)
        assert_equal 0, list.index
        assert_includes list.options.last, samples.fetch(selected.last).name
        assert_equal "Osobny podpis", caption.text
        assert_includes form.fields.map(&:header), "Wyślij"
        remove = with_polls ? "Usuń z kolejki" : "Usuń plik"
        list.index = 1
        form.fields.find { |field| field.header == remove }.press
        assert_equal ["Dodaj nowy plik"], list.options
        assert_equal "Osobny podpis", caption.text
        form.cancel_button.press
      end
    end
    screen.run
    refute_includes hub.diagnostics.report, "Osobny podpis"
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = previous
  end

  def test_telegram_document_generation_is_scoped_chunked_and_erased
    destination = upload_chat
    bytes = ("tajny materiał".b * 14_000).freeze
    doc = Document.new("Załącznik.pdf", bytes)
    assert_equal "90", @client.send_document(destination, doc, @token, reply_to: "63")
    msg = @wire.message
    refute msg["input_message_content"].key?("caption")
    assert_equal 63, msg.dig("reply_to", "message_id")
    assert_equal true, msg.dig("options", "disable_notification")
    doc_data = msg.dig("input_message_content", "document")
    assert_equal "inputDocument", doc_data["@type"]
    assert doc_data["disable_content_type_detection"]
    assert_equal "inputFileGenerated", doc_data.dig("document", "@type")
    assert_equal doc.name, doc_data.dig("document", "original_path")
    assert_equal bytes.bytesize, doc_data.dig("document", "expected_size")
    assert_equal bytes, @wire.parts.map(&:last).join
    assert_operator @wire.parts.size, :>, 1
    assert_equal (0...bytes.bytesize).step(TelegramUploads::Transfer::PART).to_a, @wire.parts.map(&:first)
    assert_operator @wire.sizes.max, :<, BridgePipe::REQUEST_LIMIT
    chunks = @wire.requests.select { |q| q["@type"] == "writeGeneratedFilePart" }
    assert chunks.all? { |q| q["generation_id"] == "42" && q["data"].empty? }
    assert_equal ["finishFileGeneration", "getFile", "deleteFile"], @wire.types.last(3)
    assert_equal 55, @wire.requests.last["file_id"]
    refute_match(/Załącznik|tajny/, @log.report)
  end

  def test_telegram_file_caption_is_native_private_and_present_in_history
    fixtures = [Document.new("Plan.txt", "a"), Document.new("Plan.png", upload_png).as_media(:image),
      Document.new("Plan.mp4", upload_mp4).as_media(:video)]
    fixtures.zip(%w[document photo video]).each do |doc, kind|
      destination = upload_chat
      caption = +"TajnyPodpis ąę 📷\nDrugi wiersz"
      assert_equal "90", @client.send_document(destination, doc, @token, reply_to: "63", caption: caption)
      content = @wire.message.fetch("input_message_content")
      assert_equal({ "@type" => "formattedText", "text" => caption, "entities" => [] }, content["caption"])
      refute content["show_caption_above_media"]
      assert_equal 63, @wire.message.dig("reply_to", "message_id")
      assert_equal 1, @wire.types.count("sendMessage")
      @private["last_message"].merge!("is_outgoing" => true, "content" => @wire.content)
      message = @client.history(destination, nil, @token).items.last
      assert_equal kind, message.attachment.kind
      assert_equal caption, message.text
      refute_match(/TajnyPodpis|Drugi wiersz/, @log.report)
    end
  end

  def test_telegram_caption_uses_unicode_characters_and_rechecks_updated_limit_before_sending
    destination = upload_chat
    doc = Document.new("Plan.txt", "a")
    [false, "\t\n", "a\0b", "\xff".b].each do |bad|
      assert_equal :format, assert_raises(Failure) { @client.send_document(destination, doc, @token, caption: bad) }.reason
    end
    text = "📷" * 1024
    assert_raises(MessageLimits::TooLong) { @client.send_document(destination, doc, @token, caption: text + "x") }
    @wire.emit("updateOption", "name" => "message_caption_length_max",
      "value" => { "@type" => "optionValueInteger", "value" => "500" })
    assert_raises(MessageLimits::TooLong) { @client.send_document(destination, doc, @token, caption: text) }
    assert_equal 500, @client.message_caption_limit
    refute_includes @wire.types, "sendMessage"
    assert_equal "90", @client.send_document(destination, doc, @token, caption: text[0, 500])
    assert_equal text[0, 500], @wire.message.dig("input_message_content", "caption", "text")
    refute_includes @log.report, "📷"
  end

  def test_telegram_caption_warning_requires_a_definitive_difference_in_the_final_ack
    doc = Document.new("Plan.txt", "a")
    caption = "  PrywatnyPodpis\r\nDruga\tlinia "
    { caption_empty: :caption_omitted, caption_changed: :caption_unconfirmed,
      caption_unknown: "90", caption_cleaned: "90" }.each do |mode, expected|
      destination = upload_chat
      @wire.mode = mode
      assert_equal expected, @client.send_document(destination, doc, @token, caption: caption)
      assert_equal 1, @wire.types.count("sendMessage")
      assert_equal caption, @wire.message.dig("input_message_content", "caption", "text")
      assert_equal "deleteFile", @wire.types.last
    end
    refute_match(/PrywatnyPodpis|ZmienionyTekst/, @log.report)
  end

  def test_telegram_images_video_and_music_can_stay_opaque_documents
    [["Obraz.png", upload_png], ["Nagranie.mp4", upload_mp4], ["Utwór.mp3", "ID3".b + "\0" * 10],
        ["Utwór.ogg", upload_note(2).bytes]].each do |name, bytes|
      destination = upload_chat
      @private["permissions"].merge!("can_send_photos" => false, "can_send_videos" => false, "can_send_audios" => false)
      assert_equal "90", @client.send_document(destination, Document.new(name, bytes), @token)
      input = @wire.message["input_message_content"]
      assert_equal "inputMessageDocument", input["@type"]
      assert_equal true, input.dig("document", "disable_content_type_detection")
      assert_equal bytes, @wire.parts.map(&:last).join
      assert_equal "document", outgoing_media(destination).kind
    end
  end

  def test_telegram_photo_uses_original_variant_and_reports_only_observed_timings
    destination = upload_chat
    @private["permissions"]["can_send_documents"] = false
    doc = Document.new("Poufne.png", upload_png).as_media(:image)
    @wire.mode = :progress
    assert_equal "90", @client.send_document(destination, doc, @token, reply_to: "63")
    assert_equal 63, @wire.message.dig("reply_to", "message_id")
    content = @wire.message["input_message_content"]
    assert_equal "inputMessagePhoto", content["@type"]
    assert_equal ["inputPhoto", 1, 1], content["photo"].values_at("@type", "width", "height")
    assert_equal "inputFileGenerated", content.dig("photo", "photo", "@type")
    assert_equal doc.bytes, @wire.parts.first.last
    assert_equal 55, @wire.requests.last["file_id"]
    photo = outgoing_media(destination)
    assert_equal "photo", photo.kind
    report = @log.report
    trace = report.lines.grep(/point=media_trace/)
    assert_equal 1, trace.size
    assert_includes trace.first, "origin=upload"
    assert_includes trace.first, "kind=image"
    %w[elapsed_ms prepare_ms verify_ms send_ms generate_ms upload_ms ack_ms].each do |field|
      assert_match(/\b#{field}=\d+\b/, trace.first)
    end
    refute_match(/Poufne|iVBOR|generation_id|original_path/, report)
  end

  def test_telegram_jpeg_headers_and_late_message_ack
    destination = upload_chat
    bytes = "\xff\xd8\xff\xe1".b + [6].pack("n") + "Exif" + "\xff\xc2".b +
      [11, 8, 320, 480, 1, 1, 17, 0].pack("nCnnC4") + "\xff\xda\x00\x08".b + "\0" * 6 + "\xff\xd9".b
    @wire.mode = :late
    assert_equal "90", @client.send_document(destination, Document.new("zdjęcie.JPEG", bytes).as_media(:image), @token)
    assert_equal [480, 320], @wire.message.dig("input_message_content", "photo").values_at("width", "height")
    assert_equal bytes, @wire.parts.first.last
    refute_includes @log.report.lines.grep(/point=media_trace/).join, "upload_ms="
  end

  def test_telegram_photo_limit_is_inclusive_for_snapshot_and_before_send
    destination = upload_chat
    limit = TelegramUploadMetadata::PHOTO_BYTES
    [limit, limit + 1].each do |size|
      transfer = AttachmentTransfer.new
      transfer.write do |out|
        out.write(upload_png(20, 1))
        out.truncate(size)
      end
      doc = Document.new("photo.png", transfer.finish(size)).as_media(:image)
      if size == limit
        assert_equal 20, TelegramUploadMetadata.read(doc, @token)["width"]
      else
        assert_equal :td_photo_limits, assert_raises(Failure) { @client.send_document(destination, doc, @token) }.reason
      end
    ensure
      transfer&.close
    end
    refute_includes @wire.types, "sendMessage"
  end

  def test_telegram_transfer_clock_stops_on_matching_ack_and_measures_parallel_upload_once
    line = telegram_transfer_timing(late_upload: false)
    %w[prepare_ms=3 verify_ms=4 send_ms=5 generate_ms=7 upload_ms=12 ack_ms=8 elapsed_ms=27].each do |field|
      assert_includes line.split, field
    end
  end

  def test_telegram_late_upload_notification_cannot_extend_a_finished_transfer
    line = telegram_transfer_timing(late_upload: true)
    assert_includes line.split, "elapsed_ms=27"
    assert_includes line.split, "ack_ms=8"
    refute_includes line, "upload_ms="
  end

  def telegram_transfer_timing(late_upload:)
    transfer = TelegramUploads::Transfer.new("sample.txt", "a")
    clock = transfer.instance_variable_get(:@started)
    transfer.define_singleton_method(:now_ms) { clock }
    clock += 3
    transfer.phase(:verify_ms)
    clock += 4
    transfer.phase(:send_ms)
    clock += 5
    pending = { "chat_id" => 2, "id" => 77, "sending_state" => { "@type" => "messageSendingStatePending" },
      "content" => { "@type" => "messageDocument", "document" => { "document" => { "id" => 55 } } } }
    transfer.accept(transfer.file.merge("@type" => "updateFileGenerationStart", "generation_id" => "42"))
    api = Object.new
    api.define_singleton_method(:wait_for_upload) { |*, &ready| raise unless ready.call }
    api.define_singleton_method(:request) do |query, _|
      if query["@type"] == "writeGeneratedFilePart"
        clock += 2
        transfer.accept("@type" => "updateFile", "file" => { "id" => 55, "remote" => { "is_uploading_active" => true } })
        clock += 5
      else
        clock += 7
        completed = { "@type" => "updateFile", "file" => { "id" => 55, "remote" => { "is_uploading_completed" => true } } }
        transfer.accept(completed) unless late_upload
        clock += 1
        transfer.accept("@type" => "updateMessageSendSucceeded", "old_message_id" => 77,
          "message" => { "chat_id" => 2, "is_outgoing" => true, "id" => 90 })
        clock += 42 # late local reply
        transfer.accept(completed) if late_upload
      end
      { "@type" => "ok" }
    end
    assert_equal 90, transfer.complete(api, pending, @token)["id"]
    transfer.report(@log, :ok)
    @log.report.lines.find { |row| row.include?("point=media_trace") }
  end

  def test_telegram_video_metadata_rotation_streaming_and_file_snapshot
    destination = upload_chat
    @private["permissions"]["can_send_documents"] = false
    bytes = upload_mp4(rotated: true, streamable: false, wide: true)
    transfer = AttachmentTransfer.new
    transfer.write { |out| out.write(bytes) }
    doc = Document.new("nagranie.MP4", transfer.finish(bytes.bytesize)).as_media(:video)
    assert_equal "90", @client.send_document(destination, doc, @token)
    input = @wire.message["input_message_content"]
    assert_equal "inputMessageVideo", input["@type"]
    assert_equal ["inputVideo", 480, 640, 4, false], input["video"].values_at("@type", "width", "height", "duration", "supports_streaming")
    assert_equal "inputFileGenerated", input.dig("video", "video", "@type")
    assert_equal 55, @wire.requests.last["file_id"]
    assert_equal bytes, @wire.parts.map(&:last).join
    video = outgoing_media(destination)
    assert_equal ["video", 4], [video.kind, video.seconds]
    assert_includes @log.report.lines.grep(/point=media_trace/).join, "kind=video"
    fast = Document.new("fast.mp4", upload_mp4(codec: "avc3")).as_media(:video)
    assert_equal [640, 480, 4, true],
      TelegramUploadMetadata.read(fast, @token).values_at("width", "height", "duration", "supports_streaming")
  ensure
    transfer&.close
  end

  def test_telegram_media_fails_before_submit_instead_of_falling_back_to_document
    destination = upload_chat
    [["bad.png", :image, "not an image", :media_mismatch],
     ["bad.jpg", :image, upload_png, :media_mismatch],
     ["wide.png", :image, upload_png(21, 1), :td_photo_limits],
     ["big.png", :image, upload_png(5_001, 5_000), :td_photo_limits],
     ["zero.png", :image, upload_png(0, 123), :media_mismatch],
     ["bad.mp4", :video, "not a movie", :td_video_format],
     ["short.mp4", :video, upload_mp4.byteslice(0...-1), :td_video_format],
     ["mov.mp4", :video, upload_mp4.sub("isom", "qt  "), :td_video_format],
     ["incomplete.mp4", :video, upload_mp4.sub("avcC", "free"), :td_video_format],
     ["sound.mp4", :video, upload_mp4(handler: "soun"), :td_video_format],
     ["hevc.mp4", :video, upload_mp4(codec: "hvc1"), :td_video_format]].each do |name, kind, bytes, reason|
      doc = Document.new(name, bytes).as_media(kind)
      assert_equal reason, assert_raises(Failure) { @client.send_document(destination, doc, @token) }.reason
    end
    refute_includes @wire.types, "sendMessage"
    refute_includes @log.report, "bad.png"
  end

  def test_telegram_media_enforces_current_chat_group_and_server_permissions_independently
    photo = Document.new("obraz.png", upload_png).as_media(:image)
    video = Document.new("film.mp4", upload_mp4).as_media(:video)
    destination = upload_chat
    @private["permissions"]["can_send_photos"] = false
    assert_equal :td_photo_denied, assert_raises(Failure) { @client.send_document(destination, photo, @token) }.reason
    refute_includes @wire.types, "sendMessage"
    @wire.mode = :rejected
    assert_equal :td_video_denied, assert_raises(Failure) { @client.send_document(destination, video, @token) }.reason
    assert_equal 1, @wire.types.count("sendMessage")
    group = upload_chat(group: true)
    @wire.group_status = { "@type" => "chatMemberStatusRestricted", "is_member" => true,
      "permissions" => { "can_send_basic_messages" => true, "can_send_photos" => true, "can_send_videos" => false } }
    assert_equal :td_video_denied, assert_raises(Failure) { @client.send_document(group, video, @token) }.reason
    assert_equal "90", @client.send_document(group, photo, @token)
    assert_equal 1, @wire.types.count("sendMessage")
  end

  def test_telegram_unexpected_pending_type_or_ambiguous_photo_never_receives_bytes
    [:wrong_media, :only_thumbnail, :ambiguous].each do |mode|
      destination = upload_chat
      @wire.mode = mode
      doc = Document.new("obraz.png", upload_png).as_media(:image)
      assert_equal :uncertain, assert_raises(Failure) { @client.send_document(destination, doc, @token) }.reason
      assert_empty @wire.parts
      assert_equal 1, @wire.types.count("sendMessage")
      assert_equal "error", @wire.requests.last.dig("error", "@type")
      refute_includes @wire.types, "deleteFile"
    end
  end

  def test_telegram_pipe_marks_uploads_and_messages_as_sensitive
    pipe = TelegramPipe.new(Host.new)
    %w[sendMessage sendMessageAlbum writeGeneratedFilePart checkAuthenticationPassword].each do |method|
      assert pipe.send(:sensitive?, { "op" => "send", "query" => { "@type" => method } })
    end
    refute pipe.send(:sensitive?, { "op" => "send", "query" => { "@type" => "getChats" } })
  end

  def test_telegram_voice_waits_for_matching_ack_before_deleting_cache
    destination = upload_chat
    @wire.mode = :late
    note = upload_note
    assert_equal "90", @client.send_voice(destination, note, @token, reply_to: "63")
    voice = @wire.message.dig("input_message_content", "voice_note")
    assert_equal "inputVoiceNote", voice["@type"]
    assert_equal 3, voice["duration"]
    assert_equal "voice.ogg", voice.dig("voice_note", "original_path")
    assert_equal note.bytes, @wire.parts.first.last
    assert_equal "deleteFile", @wire.types.last
    assert_equal :recording_format, assert_raises(Failure) { @client.send_voice(destination, upload_note(2), @token) }.reason
    @wire.restricted = true
    assert_equal :td_voice_denied, assert_raises(Failure) { @client.send_voice(destination, note, @token) }.reason
    @private["permissions"]["can_send_documents"] = false
    assert_equal :td_document_denied, assert_raises(Failure) {
      @client.send_document(destination, Document.new("prywatny.txt", "a"), @token)
    }.reason
    assert_equal 1, @wire.types.count("sendMessage")
  end

  def test_telegram_mono_and_stereo_imports_are_audio_even_when_voice_notes_are_restricted
    [1, 2].each do |channels|
      destination = upload_chat
      @private["permissions"].merge!("can_send_documents" => false, "can_send_voice_notes" => false)
      @wire.restricted = true
      @wire.mode = :progress
      note = upload_note(channels).with(kind: :audio)
      assert_equal "90", @client.send_voice(destination, note, @token, reply_to: "63")
      assert_equal 63, @wire.message.dig("reply_to", "message_id")
      content = @wire.message["input_message_content"]
      assert_equal "inputMessageAudio", content["@type"]
      audio = content.fetch("audio")
      assert_equal ["inputAudio", 3, "", ""], audio.values_at("@type", "duration", "title", "performer")
      assert_equal ["inputFileGenerated", "audio.ogg"], audio.fetch("audio").values_at("@type", "original_path")
      assert_nil audio["album_cover_thumbnail"]
      assert_equal note.bytes, @wire.parts.first.last
      assert_equal ["deleteFile", 55], @wire.requests.last.values_at("@type", "file_id")
      media = outgoing_media(destination)
      assert_kind_of DownloadableMedia, media
      assert_equal ["audio", "audio.ogg", 3], [media.kind, media.name, media.seconds]
      trace = @log.report.lines.grep(/point=media_trace/).first
      assert_includes trace, "kind=audio"
      assert_match(/\bupload_ms=\d+\b/, trace)
      refute_match(/audio\.ogg|T2dnUw|OpusHead|original_path|generation_id/, @log.report)
    end
  end

  def test_telegram_audio_checks_private_restrictions_group_rights_and_server_rejection
    destination = upload_chat
    note = upload_note.with(kind: :audio)
    @private["permissions"]["can_send_audios"] = false
    assert_equal :td_audio_denied, assert_raises(Failure) { @client.send_voice(destination, note, @token) }.reason
    @private["permissions"]["can_send_audios"] = true
    [{ "block_list" => {} }, { "outgoing_paid_message_star_count" => 1 }].each do |info|
      @wire.user_info = info
      assert_equal :td_audio_denied, assert_raises(Failure) { @client.send_voice(destination, note, @token) }.reason
    end
    refute_includes @wire.types, "sendMessage"
    group = upload_chat(group: true)
    @wire.group_status = { "@type" => "chatMemberStatusRestricted", "is_member" => true,
      "permissions" => { "can_send_basic_messages" => true, "can_send_audios" => false, "can_send_voice_notes" => true } }
    assert_equal :td_audio_denied, assert_raises(Failure) { @client.send_voice(group, note, @token) }.reason
    refute_includes @wire.types, "sendMessage"
    @wire.group_status["permissions"]["can_send_audios"] = true
    @wire.mode = :rejected
    assert_equal :td_audio_denied, assert_raises(Failure) { @client.send_voice(group, note, @token) }.reason
    assert_equal 1, @wire.types.count("sendMessage")
    assert_includes @log.report, "result=td_audio_denied point=send_result reason=denied handled=true"
  end

  def test_telegram_audio_rejects_unexpected_channels_and_pending_type_before_writing
    destination = upload_chat
    invalid = upload_note(3).with(kind: :audio)
    assert_equal :recording_format, assert_raises(Failure) { @client.send_voice(destination, invalid, @token) }.reason
    @wire.mode = :wrong_media
    note = upload_note.with(kind: :audio)
    assert_equal :uncertain, assert_raises(Failure) { @client.send_voice(destination, note, @token) }.reason
    assert_empty @wire.parts
    assert_equal 1, @wire.types.count("sendMessage")
  end

  def test_telegram_upload_rechecks_account_recipient_file_and_reply
    destination = upload_chat
    assert_raises(Failure) { @client.send_document(destination, Document.new("../file.txt", "a"), @token) }
    @api.properties["can_be_replied"] = false
    assert_raises(Failure) { @client.send_voice(destination, upload_note, @token, reply_to: "63") }
    @private["has_protected_content"] = true
    assert_raises(Failure) { @client.send_voice(destination, upload_note, @token) }
    @private["has_protected_content"] = false
    @upload_api.instance_variable_set(:@account_id, "8")
    assert_raises(Failure) { @client.send_voice(destination, upload_note, @token) }
    refute_includes @wire.types, "sendMessage"
  end

  def test_telegram_upload_cancellation_aborts_only_own_generation
    destination = upload_chat
    @wire.mode = :cancel
    doc = Document.new("file.txt", "a" * 86_000)
    assert_raises(EltenAPI::Tasks::Cancelled) { @client.send_document(destination, doc, @token) }
    abort_request = @wire.requests.find { |q| q["@type"] == "finishFileGeneration" }
    assert_equal "42", abort_request["generation_id"]
    assert_equal "error", abort_request.dig("error", "@type")
    assert_equal 1, @wire.parts.size
    assert_equal 86_000, doc.bytes.size
    assert_equal "deleteFile", @wire.types.last
    assert_nil @upload_api.instance_variable_get(:@upload)
  end

  def test_telegram_unsuccessful_upload_and_unrelated_paths
    destination = upload_chat
    @wire.mode = :stopped
    assert_equal :service, assert_raises(Failure) { @client.send_voice(destination, upload_note, @token) }.reason
    refute_includes @wire.types, "finishFileGeneration"
    @wire.mode, @wire.outside = :rejected, true
    assert_equal :td_voice_denied, assert_raises(Failure) { @client.send_voice(destination, upload_note, @token) }.reason
    assert_includes @log.report, "result=td_voice_denied point=send_result reason=denied handled=true"
    assert_equal "getFile", @wire.types.last
  end

  def test_telegram_generation_mismatch_timeout_and_late_request_never_forward_data
    destination = upload_chat
    @wire.mode = :mismatch
    doc = Document.new("wybrane.txt", "tajne")
    assert_equal :format, assert_raises(Failure) { @client.send_document(destination, doc, @token) }.reason
    assert_equal "finishFileGeneration", @wire.types.last
    assert_equal "error", @wire.requests.last.dig("error", "@type")
    @wire.mode = :timeout
    @upload_api.define_singleton_method(:now) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60 }
    assert_equal :uncertain, assert_raises(Failure) { @client.send_document(destination, doc, @token) }.reason
    source = @wire.requests.last.dig("input_message_content", "document", "document")
    @wire.emit("updateFileGenerationStart", source.slice("original_path", "conversion").merge("generation_id" => "98"))
    @upload_api.drain(@token)
    assert_equal "98", @wire.requests.last["generation_id"]
    assert_equal "error", @wire.requests.last.dig("error", "@type")
    assert_empty @wire.parts
    refute_includes @wire.types, "deleteFile"
  end

  def test_telegram_poll_validation_permissions_and_reply
    destination = upload_chat(group: true)
    assert_equal :td_poll_denied, assert_raises(Failure) { @client.send_poll(chat, "Kiedy?", %w[Dziś Jutro], @token) }.reason
    [[], %w[A], %w[A A], ["A", "B" * 101], Array.new(11, &:to_s)].each do |bad|
      assert_equal :format, assert_raises(Failure) { @client.send_poll(destination, "Kiedy?", bad, @token) }.reason
    end
    assert_equal "74", @client.send_poll(destination, "Kiedy?", %w[Dziś Jutro], @token, multiple: true, reply_to: "63")
    content = @wire.message["input_message_content"]
    assert_equal "inputMessagePoll", content["@type"]
    assert_equal "inputPollTypeRegular", content.dig("type", "@type")
    assert_equal "inputPollOption", content.dig("options", 0, "@type")
    assert_equal "Jutro", content.dig("options", 1, "text", "text")
    assert content["allows_multiple_answers"]
    assert content["is_anonymous"]
    assert_equal 63, @wire.message.dig("reply_to", "message_id")
    @wire.mode = :pending_poll
    assert_equal "91", @client.send_poll(destination, "Kiedy?", %w[Dziś Jutro], @token)
    @wire.group_status = { "@type" => "chatMemberStatusRestricted", "is_member" => true,
      "permissions" => { "can_send_basic_messages" => true, "can_send_polls" => false } }
    assert_equal :td_poll_denied, assert_raises(Failure) { @client.send_poll(destination, "Kiedy?", %w[Dziś Jutro], @token) }.reason
    assert_equal 2, @wire.types.count("sendMessage")
    refute_match(/Kiedy|Jutro/, @log.report)
  end

  def test_telegram_poll_reading_respects_visibility
    answer = { "text" => { "text" => "Jutro" }, "is_chosen" => true, "voter_count" => 13 }
    poll = { "question" => { "text" => "Kiedy?" }, "options" => [answer], "can_see_results" => false }
    @private["last_message"]["content"] = { "@type" => "messagePoll", "poll" => poll }
    body = -> { @client.history(chat, nil, @token).items.last.text }
    assert_match(/Kiedy\?.*Jutro.*Twój wybór/m, body.call)
    refute_includes body.call, "13"
    poll["can_see_results"] = true
    assert_includes body.call, "13"
    answer["text"]["entities"] = [{ "type" => { "@type" => "textEntityTypeSpoiler" } }]
    refute_match(/Kiedy|Jutro|13/, body.call)
  end

  def test_telegram_poll_respects_option_order_and_keeps_each_result_with_its_option
    options = %w[Pierwsza Druga Trzecia].each_with_index.map do |caption, index|
      { "text" => { "text" => caption }, "voter_count" => 21 + index, "is_chosen" => index == 2 }
    end
    poll = { "question" => { "text" => "Która?" }, "options" => options, "can_see_results" => true }
    @private["last_message"]["content"] = { "@type" => "messagePoll", "poll" => poll }
    body = -> { @client.history(chat, nil, @token).items.last.text }
    poll["option_order"] = [2, 0, 1]
    assert_match(/1\. Trzecia.*Twój wybór.*23.*2\. Pierwsza.*21.*3\. Druga.*22/m, body.call)
    [[], [2, 0], [1, 1, 2], [1, -1, 0], ["2", 0, 1]].each do |order|
      poll["option_order"] = order
      assert_match(/1\. Pierwsza.*2\. Druga.*3\. Trzecia/m, body.call)
    end
  end
end
