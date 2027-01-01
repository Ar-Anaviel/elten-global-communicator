# frozen_string_literal: true

class TelegramTest
  class AlbumPipe < UploadPipe
    attr_reader :payloads, :aborted, :deleted, :pending

    def initialize(fixture)
      super
      @payloads = {}
      @aborted, @finished, @deleted = [], [], []
    end

    def call(frame, token)
      token.raise_if_cancelled!
      query = frame["query"]
      return super unless query && %w[sendMessageAlbum writeGeneratedFilePart finishFileGeneration getFile deleteFile].include?(query["@type"])
      @requests << query
      @sizes << JSON.generate(frame).bytesize + 1
      id = query["generation_id"]
      result = case query["@type"]
      when "sendMessageAlbum" then submit_album(query)
      when "writeGeneratedFilePart"
        bytes = @payloads[id] ||= +"".b
        raise "Unexpected offset" unless query["offset"] == bytes.bytesize
        bytes << query["data"].unpack1("m0")
        token.cancel if mode == :cancel
        { "@type" => "ok" }
      when "finishFileGeneration"
        if query["error"]
          @aborted << id
        else
          emit("updateFileGenerationStop", "generation_id" => id)
          @finished << id
          if @finished.size == @pending.size
            confirm_album
          elsif mode == :serial
            emit("updateFileGenerationStart", @starts.pop)
          end
        end
        { "@type" => "ok" }
      when "getFile"
        { "@type" => "file", "id" => query["file_id"],
          "local" => { "can_be_deleted" => true, "path" => "C:/tmp/egc-td-upload/photos/file" } }
      when "deleteFile"
        @deleted << query["file_id"]
        { "@type" => "ok" }
      end
      @events << result.merge("@client_id" => 12, "@extra" => query.fetch("@extra"))
      {}
    end

    def submit_album(query)
      @starts = []
      @pending = query.fetch("input_message_contents").each_with_index.map do |input, index|
        type = input["@type"].delete_prefix("inputMessage")
        field = type.downcase
        file = input.fetch(field).fetch(field)
        @starts << file.slice("conversion", "original_path").merge("generation_id" => (42 + index).to_s)
        td_file = { "@type" => "file", "id" => 55 + index, "size" => file["expected_size"] }
        data = type == "Photo" ? { "sizes" => [{ "type" => "i", "photo" => td_file }] } : { field => td_file }
        { "@type" => "message", "id" => 70 + index, "chat_id" => query["chat_id"], "is_outgoing" => true,
          "media_album_id" => "-9123456780123456789", "sending_state" => { "@type" => "messageSendingStatePending" },
          "content" => { "@type" => "message#{type}", field => data }.merge(input.slice("caption")) }
      end
      case mode
      when :duplicate_generation then @starts.last["generation_id"] = "42"
      when :duplicate_conversion then @starts << @starts.first.merge("generation_id" => "45")
      when :wrong_name then @starts.last["original_path"] = "other.mp4"
      when :wrong_chat then @pending.last["chat_id"] = 777
      when :wrong_kind then @pending.last["content"] = { "@type" => "messageDocument" }
      when :wrong_album then @pending.last["media_album_id"] = "-52"
      when :duplicate_message then @pending.last["id"] = 70
      when :duplicate_file then @pending.last.dig("content", "photo", "sizes", 0, "photo")["id"] = 55
      when :missing_message then @pending.pop
      end
      if mode == :serial
        emit("updateFileGenerationStart", @starts.pop)
      else
        @starts.reverse_each { |start| emit("updateFileGenerationStart", start) }
      end
      { "@type" => "messages", "messages" => @pending }
    end

    def confirm_album
      @pending.reverse_each do |pending|
        old_id = pending["id"]
        sent = pending.except("sending_state").merge("id" => old_id + 20, "media_album_id" => "8123456780123456789")
        if mode == :denied || (mode == :partial && pending == @pending.last)
          emit("updateMessageSendFailed", "old_message_id" => old_id, "message" => sent, "error" => { "code" => 403 })
        elsif mode != :missing_ack && !(mode == :one_ack && old_id != 70)
          sent["media_album_id"] = "66" if mode == :split && old_id == 70
          sent["id"] = 90 if mode == :duplicate_ack
          if mode == :caption_empty && old_id == 70
            sent["content"] = pending["content"].merge("caption" => { "@type" => "formattedText", "text" => "" })
          elsif mode == :caption_duplicate && old_id == 71
            sent["content"] = pending["content"].merge("caption" => @pending.first.dig("content", "caption"))
          end
          emit("updateMessageSendSucceeded", "old_message_id" => old_id, "message" => sent.merge("chat_id" => 13))
          emit("updateMessageSendSucceeded", "old_message_id" => old_id, "message" => sent)
        end
      end
    end
  end

  def with_telegram_album(kind: :image, count: 3)
    files = []
    docs = count.times.map do |index|
      bytes = kind == :image ? upload_png(index + 1, 1) : upload_mp4(rotated: index.odd?)
      transfer = AttachmentTransfer.new
      files << transfer
      transfer.write { |out| out.write(bytes) }
      name = kind == :image ? "Poufne.png" : "Nagranie.mp4"
      Document.new(name, transfer.finish(bytes.bytesize)).as_media(kind)
    end
    yield docs
  ensure
    files&.each(&:close)
  end

  def test_telegram_album_one_request_distinct_conversions_and_ordered_confirmations
    destination = upload_chat(pipe: AlbumPipe)
    @private["permissions"]["can_send_documents"] = false
    with_telegram_album(count: 10) do |docs|
      assert_equal (90..99).map(&:to_s), @client.send_album(destination, docs, @token)
      assert docs.all?(&:valid?)
    end
    assert_equal 1, @wire.types.count("sendMessageAlbum")
    refute_includes @wire.types, "sendMessage"
    album = @wire.requests.find { |request| request["@type"] == "sendMessageAlbum" }
    assert_equal true, album.dig("options", "disable_notification")
    assert_equal 2, album["chat_id"]
    inputs = album.fetch("input_message_contents")
    assert_equal 10, inputs.map { |input| input.dig("photo", "photo", "conversion") }.uniq.size
    inputs.each_with_index do |input, index|
      assert_equal "inputMessagePhoto", input["@type"]
      refute input.key?("caption")
      assert_equal index + 1, input.dig("photo", "width")
      assert_equal upload_png(index + 1, 1), @wire.payloads.fetch((42 + index).to_s)
    end
    assert_equal (55..64).to_a, @wire.deleted
    assert_empty @wire.aborted
    assert_nil @upload_api.instance_variable_get(:@upload)
    assert_operator @wire.sizes.max, :<, BridgePipe::REQUEST_LIMIT
    assert @wire.requests.select { |req| req["@type"] == "writeGeneratedFilePart" }.all? { |req| req["data"].empty? }
    report = @log.report
    assert_match(/result=ok point=album_send .*total=10 completed=10 remaining=0 retry=false/, report)
    assert_equal (1..10).to_a, report.scan(/album_index=(\d+)/).flatten.map(&:to_i).sort
    refute_match(/Poufne|iVBOR|912345678|original_path|generation_id/, report)
  end

  def test_telegram_album_serial_video_generators_can_start_last_file_first
    destination = upload_chat(pipe: AlbumPipe)
    @wire.mode = :serial
    with_telegram_album(kind: :video, count: 2) do |docs|
      assert_equal %w[90 91], @client.send_album(destination, docs, @token)
    end
    assert_equal %w[43 42], @wire.payloads.keys
    assert_equal upload_mp4(rotated: true), @wire.payloads["43"]
    assert_equal upload_mp4, @wire.payloads["42"]
    assert_equal [55, 56], @wire.deleted
  end

  def test_telegram_album_caption_is_on_first_selection_even_if_generated_last
    [:image, :video].each do |kind|
      destination = upload_chat(pipe: AlbumPipe)
      @wire.mode = :serial
      with_telegram_album(kind: kind) do |docs|
        caption = "WspólnyPodpis 📷\nDruga linia"
        assert_raises(MessageLimits::TooLong) { @client.send_album(destination, docs, @token, caption: "x" * 1025) }
        assert_equal %w[90 91 92], @client.send_album(destination, docs, @token, caption: caption)
        assert_equal 1, @wire.types.count("sendMessageAlbum")
        refute_includes @wire.types, "sendMessage"
        assert_equal %w[44 43 42], @wire.payloads.keys
        inputs = @wire.requests.find { |request| request["@type"] == "sendMessageAlbum" }.fetch("input_message_contents")
        assert_equal({ "@type" => "formattedText", "text" => caption, "entities" => [] }, inputs.first["caption"])
        refute inputs.drop(1).any? { |input| input.key?("caption") }
        refute inputs.any? { |input| input["show_caption_above_media"] }
        @api.messages[2] = @wire.pending.map do |pending|
          item(2, pending["id"] + 20, "content" => pending["content"], "is_outgoing" => true)
        end
        assert_equal [caption, "", ""], @client.history(destination, nil, @token).items.map(&:text)
        refute_match(/WspólnyPodpis|Druga linia/, @log.report)
      end
    end
  end

  def test_telegram_album_editor_passes_one_caption_without_consuming_the_message_draft
    previous = Session.token
    Session.token = "sim"
    destination = upload_chat(pipe: AlbumPipe)
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], false, false, routes: { "telegram" => "direct" })
    hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
    screen = ThreadView.new(hub, View.new(host), destination)
    files = [1, 2].map { |i| Document.new("Plan#{i}.png", upload_png(i, 1)).as_media(:image) }
    screen.define_singleton_method(:choose_index) { |*, **| 1 }
    screen.define_singleton_method(:pick_document) { |media_kind:| files.shift.as_media(media_kind) }
    screen.define_singleton_method(:confirm) { |_| true }
    Form.steps = [proc do |thread|
      list, editor, _, attach = thread.fields
      list.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("Zachowany szkic")
      attach.press
      assert_equal "Zachowany szkic", editor.text
      assert_equal "Odpowiedź", editor.header
      thread.cancel_button.press
    end, proc do |form|
      list = form.fields.first
      2.times { list.trigger(:select) }
      assert_equal 3, list.options.size
      caption = form.fields.find { |field| field.header == "Podpis lub tekst wiadomości" }
      caption.set_text("Podpis dwóch zdjęć")
      form.fields.find { |field| field.header == "Wyślij" }.press
    end]
    screen.run
    assert_equal 1, @wire.types.count("sendMessageAlbum")
    refute_includes @wire.types, "sendMessage"
    album = @wire.requests.find { |req| req["@type"] == "sendMessageAlbum" }
    refute album.key?("reply_to")
    inputs = album.fetch("input_message_contents")
    assert_equal ["Podpis dwóch zdjęć"], inputs.filter_map { |input| input.dig("caption", "text") }
    refute_match(/Podpis dwóch zdjęć|Zachowany szkic/, @log.report + hub.diagnostics.report)
  ensure
    Form.steps = []
    hub&.disconnect
    Session.token = previous
  end

  def test_telegram_album_caption_warning_does_not_repeat_an_acknowledged_album
    { caption_empty: :caption_omitted, caption_duplicate: :caption_unconfirmed }.each do |mode, expected|
      destination = upload_chat(pipe: AlbumPipe)
      @wire.mode = mode
      with_telegram_album(count: 2) do |docs|
        assert_equal expected, @client.send_album(destination, docs, @token, caption: "PoufnyPodpis")
      end
      assert_equal 1, @wire.types.count("sendMessageAlbum")
      refute_includes @wire.types, "sendMessage"
      assert_equal [55, 56], @wire.deleted
      assert_empty @wire.aborted
      assert_nil @upload_api.instance_variable_get(:@upload)
      refute_includes @log.report, "PoufnyPodpis"
    end
  end

  def test_telegram_album_validation_and_current_permissions_precede_request
    destination = upload_chat(pipe: AlbumPipe)
    with_telegram_album do |docs|
      invalid = Document.new("other.png", upload_png).as_media(:image)
      assert_equal :album_limit, assert_raises(Failure) { @client.send_album(destination, docs * 4, @token) }.reason
      [[docs.first], [docs.first, docs.first], [docs.first, invalid], [docs.first, docs.last.as_media(:document)],
        [docs.first, Document.new("video.mp4", docs.last.bytes).as_media(:video)]].each do |bad|
        assert_equal :format, assert_raises(Failure) { @client.send_album(destination, bad, @token) }.reason
      end
      bad = docs.map { |doc| Document.new("bad.mp4", doc.bytes).as_media(:video) }
      assert_equal :td_video_format, assert_raises(Failure) { @client.send_album(destination, bad, @token) }.reason
      @private["permissions"]["can_send_photos"] = false
      assert_equal :td_photo_denied, assert_raises(Failure) { @client.send_album(destination, docs, @token) }.reason
      @upload_api.instance_variable_set(:@account_id, "99")
      assert_equal :expired, assert_raises(Failure) { @client.send_album(destination, docs, @token) }.reason
    end
    assert_empty @wire.types.grep(/sendMessage/)
  end

  def test_telegram_album_conflicting_inputs_are_aborted_before_writing
    with_telegram_album do |docs|
      %i[wrong_chat wrong_album wrong_name wrong_kind duplicate_message duplicate_file
        duplicate_generation duplicate_conversion missing_message].each do |mode|
        destination = upload_chat(pipe: AlbumPipe)
        @wire.mode = mode
        assert_equal :uncertain, assert_raises(Failure) { @client.send_album(destination, docs, @token) }.reason, mode
        assert_equal 1, @wire.types.count("sendMessageAlbum")
        assert_empty @wire.payloads
        assert_empty @wire.deleted
        expected = { duplicate_generation: %w[42 43], duplicate_conversion: %w[42 43 44 45] }
        assert_equal expected.fetch(mode, %w[42 43 44]), @wire.aborted.sort
      end
    end
  end

  def test_telegram_album_reports_partial_delivery_and_never_resends
    with_telegram_album do |docs|
      { partial: 2, one_ack: 1, missing_ack: 0, denied: 0, split: 0, duplicate_ack: 0 }.each do |mode, count|
        destination = upload_chat(pipe: AlbumPipe)
        @wire.mode = mode
        # Expire the outer wait immediately after the final local reply.
        wire = @wire
        @upload_api.define_singleton_method(:now) do
          expired = wire.types.count("finishFileGeneration") == 3 && wire.events.empty?
          Process.clock_gettime(Process::CLOCK_MONOTONIC) + (expired ? 4_000 : 0)
        end
        error = assert_raises(Failure) { @client.send_album(destination, docs, @token) }
        if count.positive?
          assert_instance_of AlbumFailure, error
          assert_equal [:album_partial, count, 3], [error.reason, error.completed, error.total]
        else
          assert_equal(mode == :denied ? :td_photo_denied : :uncertain, error.reason)
        end
        assert_equal 1, @wire.types.count("sendMessageAlbum")
        refute_includes @wire.types, "sendMessage"
        assert_equal [55, 56, 57], @wire.deleted
        assert_empty @wire.aborted
      end
    end
  end

  def test_telegram_album_cancellation_aborts_each_active_generator
    destination = upload_chat(pipe: AlbumPipe)
    @wire.mode = :cancel
    with_telegram_album do |docs|
      assert_equal :uncertain, assert_raises(Failure) { @client.send_album(destination, docs, @token) }.reason
    end
    assert_equal %w[42 43 44], @wire.aborted.sort
    assert_equal 1, @wire.payloads.size
    assert_equal 1, @wire.types.count("sendMessageAlbum")
    assert_nil @upload_api.instance_variable_get(:@upload)
  end
end
