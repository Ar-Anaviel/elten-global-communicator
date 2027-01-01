class MediaWorkflowTest
  def test_large_whatsapp_video_download_playback_and_removal
    add_attachments
    enable_playback(@screen)
    sample = mp4_header + mp4_box("mdat", "x".b * (Document::MAX_BYTES + 1))
    @pipe.messages.last["media"] = { "kind" => "video", "bytes" => sample.bytesize }
    original = @pipe.method(:call)
    received = []
    @pipe.define_singleton_method(:call) do |req, token, **options|
      next original.call(req, token, **options) unless req["op"] == "download"
      received << req
      path = File.join(Dir.tmpdir, "egk-transfer-#{req.fetch('transfer')}", "payload")
      File.open(path, "wbx", 0o600) { |io| io.write(sample) }
      { "id" => req.fetch("id"), "transfer" => req.fetch("transfer"), "size" => sample.bytesize, "name" => "Film.mp4" }
    end
    path = nil
    in_thread do |_, list, files, _|
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player&.playing?, @alerts.inspect
      path = player.file
      assert_equal sample, File.binread(path)
      files.gesture(:key_space)
      assert player.paused?
      assert_equal 1, received.length
      assert_equal %w[chat id op transfer], received.first.keys.sort
    end
    refute File.exist?(File.dirname(path))
  end
end

class DocumentsTest
  def test_bad_transfer_does_not_leave_private_files
    token = EltenAPI::Tasks::CancellationToken.new
    [:other_id, :changed_size, :invalid_name, :cancelled].each do |reason|
      folder = nil
      exception = reason == :cancelled ? EltenAPI::Tasks::Cancelled : Failure
      assert_raises(exception) do
        AttachmentTransfer.receive(nil, 4, token) do |transfer|
          folder = File.join(Dir.tmpdir, "egk-transfer-#{transfer.id}")
          transfer.write { |out| out.write("test") }
          token.cancel if reason == :cancelled
          { "transfer" => reason == :other_id ? "a" * 32 : transfer.id,
            "size" => reason == :changed_size ? 12 : 4, "name" => reason == :invalid_name ? "../file.mp4" : "test.mp4" }
        end
      end
      refute File.exist?(folder)
    end
  end

  def test_selected_file_snapshot_is_private_and_never_uses_an_unconfirmed_replacement
    token = EltenAPI::Tasks::CancellationToken.new
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Duży.pdf")
      File.binwrite(path, "x" * (Document::MAX_BYTES + 1))
      doc = Document.read(path)
      folder = nil
      doc.with_snapshot(token) do |prepared|
        assert prepared.valid?
        assert_kind_of AttachmentTransfer, prepared.bytes
        folder = File.join(Dir.tmpdir, "egk-transfer-#{prepared.bytes.id}")
        assert_equal File.size(path), File.size(File.join(folder, "payload"))
        File.rename(path, path + ".old")
        File.binwrite(path, "y" * doc.size)
        prepared.bytes.read { |input| assert_equal "x", input.read(1) }
      end
      refute File.exist?(folder)
      assert_raises(Failure) { doc.with_snapshot(token) { flunk "source changed" } }
    end
  end
end

class TelegramTest
  def test_document_above_inline_threshold_uses_bounded_generation_requests
    destination = upload_chat
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Film.mp4")
      File.binwrite(path, "a" * (Document::MAX_BYTES + 1))
      doc = Document.read(path)
      doc.with_snapshot(@token) do |result|
        assert_equal "90", @client.send_document(destination, result, @token)
      end
      assert_equal doc.size, @wire.parts.sum { |_, bytes| bytes.bytesize }
      assert_operator @wire.sizes.max, :<, BridgePipe::REQUEST_LIMIT
      assert_equal doc.size, @wire.message.dig("input_message_content", "document", "document", "expected_size")
      assert_equal "deleteFile", @wire.types.last
    end
  end
end

class WhatsAppTest
  def test_native_video_preserves_its_kind_across_the_disk_snapshot_and_times_the_copy
    chat = connect
    original = @pipe.method(:call)
    request = nil
    @pipe.define_singleton_method(:call) do |frame, token, **options|
      next original.call(frame, token, **options) unless frame["op"] == "document"
      request = frame
      { "id" => "accepted" }
    end
    Dir.mktmpdir do |dir|
      path = File.join(dir, "LocalSample.mp4")
      File.binwrite(path, "x" * (Document::MAX_BYTES + 137))
      @hub.send_document(chat, Document.read(path).as_media(:video))
      assert_equal "video", request.fetch("media_kind")
      assert_equal %w[chat media_kind name op transfer], request.keys.sort
      refute File.exist?(File.join(Dir.tmpdir, "egk-transfer-#{request.fetch('transfer')}"))
      report = @hub.diagnostics.report
      assert_match(/result=ok point=media_snapshot .*kind=video storage=disk/, report)
      assert_match(/result=ok point=media_copy .*progress=100 elapsed_ms=\d+ read_ms=\d+ write_ms=\d+ max_read_ms=\d+ max_write_ms=\d+/, report)
      assert_match(/result=ok point=media_send .*kind=video storage=disk/, report)
      assert_match(/result=ok point=media_cleanup .*kind=video/, report)
      refute_includes report, request.fetch("transfer")
      refute_includes report, File.size(path).to_s
      refute_includes report, "LocalSample"
    end
  end

  def test_large_document_never_sends_a_local_path_or_base64_in_json
    chat = connect
    original = @pipe.method(:call)
    sent = []
    @pipe.define_singleton_method(:call) do |request, token, **options|
      next original.call(request, token, **options) unless request["op"] == "document"
      folder = File.join(Dir.tmpdir, "egk-transfer-#{request.fetch('transfer')}")
      sent << [request, File.size(File.join(folder, "payload")), folder]
      { "id" => "accepted" }
    end
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Film.mp4")
      File.binwrite(path, "x" * (Document::MAX_BYTES + 1))
      @hub.send_document(chat, Document.read(path))
      assert_equal 1, sent.size
      request, size, folder = sent.first
      assert_equal File.size(path), size
      assert_equal %w[chat name op transfer], request.keys.sort
      assert_equal "Film.mp4", request.fetch("name")
      refute File.exist?(folder)
    end
  end
end
