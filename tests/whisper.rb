require "tmpdir"

class WhisperTest < Minitest::Test
  include Communicator

  def test_settings_validate_even_after_manual_edit
    defaults = Whisper.settings(nil)
    assert_equal defaults, Whisper.settings("engine" => "../bad", "size" => 1, "language" => "-np", "enter" => "yes")
    assert_equal "auto", defaults["language"]
    refute defaults["enter"]
    assert_equal Whisper::SIZES.sort, WhisperModels::CPP.keys.sort
    assert_equal Whisper::SIZES.sort, WhisperModels::FASTER.keys.sort
    host = Host.new
    Hub.new(host).configure([], false, false, transcription: { "engine" => "cpp", "language" => "uk", "enter" => true })
    assert_equal defaults.merge("engine" => "cpp", "language" => "uk", "enter" => true), Hub.new(host).transcription
  end

  def test_model_download_requires_consent_and_strict_hashes
    Dir.mktmpdir do |dir|
      host = Object.new
      host.define_singleton_method(:cache_path) { |_| dir }
      model = WhisperModels.new(host, "tiny", false)
      host.define_singleton_method(:confirm) { |_| false }
      refute model.prepare(host)
      urls = []
      host.define_singleton_method(:confirm) { |_| true }
      host.define_singleton_method(:download_file) do |url, path, override:|
        urls << url
        File.binwrite(path, "bad")
        true
      end
      assert_equal :whisper_download, assert_raises(Failure) { model.prepare(host) }.reason
      assert_match(%r{\Ahttps://huggingface.co/ggerganov/whisper.cpp/resolve/[0-9a-f]{40}/ggml-tiny-q5_1.bin\z}, urls.first)
      assert_empty Dir.glob("#{dir}/**/*.part")
      model.instance_variable_set(:@files, { "test.bin" => [3, Digest::SHA256.hexdigest("bad")] })
      assert model.prepare(host)
      file = model.verified_path
      assert_equal "bad", File.binread(file)
      File.binwrite(file, "new")
      assert_equal :whisper_model, assert_raises(Failure) { model.verified_path }.reason
      refute File.exist?(file)
    end
  end

  def test_private_wave_cleanup_silence_format_and_cancellation
    data = Struct.new(:frames) { def each_pcm(&block) = frames.each(&block) }
    Dir.mktmpdir do |root|
      cache = File.join(root, "cache")
      assets = File.join(root, "assets")
      [cache, assets].each { |dir| Dir.mkdir(dir) }
      worker = Whisper.new(nil, Whisper.settings(nil))
      token = EltenAPI::Tasks::CancellationToken.new
      [[:silent, ["\0".b * 128]], [:ok, ["\x01\x00".b, "\xF0\xFF".b]], [:cancel, ["\0\0".b]]].each do |mode, frames|
        run = BridgeRuntime.new(cache, assets)
        wave = run.recording_path
        encode = proc { worker.send(:encode_wave, data.new(frames), wave, token) }
        case mode
        when :silent
          assert_equal :whisper_empty, assert_raises(Failure, &encode).reason
        when :ok
          encode.call
          assert_equal ["RIFF", 40, "WAVEfmt ", 16, 1, 1, 16000, 32000, 2, 16, "data", 4, frames.join],
            File.binread(wave).unpack("a4Va8VvvVVvva4Va*")
          text = wave.delete_suffix(".wav") + ".txt"
          File.binwrite(text, "  Łódź \n Test   ")
          assert_equal "Łódź\nTest", worker.send(:read_text, text)
          File.binwrite(text, "\x00")
          assert_raises(Failure) { worker.send(:read_text, text) }
        when :cancel
          token.cancel
          assert_raises(EltenAPI::Tasks::Cancelled, &encode)
        end
        run.release
        assert_empty Dir.children(cache)
      end
    end
  end

  def with_speech_files(runtime = BridgeRuntime)
    Dir.mktmpdir do |root|
      cache = File.join(root, "cache")
      assets = File.join(root, "assets")
      [cache, assets].each { |dir| Dir.mkdir(dir) }
      run = runtime.new(cache, assets)
      wave = run.recording_path
      text = wave.delete_suffix(".wav") + ".txt"
      File.binwrite(wave, "test audio")
      File.binwrite(text, "test transcript")
      yield run, File.dirname(wave), wave, text
    ensure
      run&.release
    end
  end

  def test_unrelated_files_do_not_delay_removing_private_speech_data
    with_speech_files do |run, dir, wave, text|
      unrelated = File.join(dir, "keep.dat")
      File.binwrite(unrelated, "unrelated")
      BridgeRuntime.cleanup(dir)
      assert File.file?(wave)
      assert File.file?(text)
      run.release
      refute File.exist?(wave)
      refute File.exist?(text)
      assert_equal "unrelated", File.binread(unrelated)
    end
  end

  def test_busy_file_is_retried_without_blocking_its_sibling
    fake = Class.new(BridgeRuntime) do
      def self.remove_image(file, active)
        raise Errno::EBUSY if File.basename(file) == "speech.wav"
        super
      end
    end
    with_speech_files(fake) do |run, dir, wave, text|
      run.release
      assert File.file?(wave)
      refute File.exist?(text)
      assert File.file?(File.join(dir, BridgeRuntime::LOCK))
      BridgeRuntime.cleanup(dir)
      refute Dir.exist?(dir)
    end
  end

  def test_cleanup_respects_ownership_and_migrates_an_idle_legacy_directory
    with_speech_files do |run, dir, wave, text|
      run.instance_variable_get(:@lock).close
      lock = File.join(dir, BridgeRuntime::LOCK)
      File.binwrite(lock, "different owner")
      BridgeRuntime.cleanup(dir)
      assert File.file?(wave)
      assert File.file?(text)
      File.binwrite(lock, "")
      BridgeRuntime.cleanup(dir)
      refute Dir.exist?(dir)
    end
  end

  def test_private_file_must_not_be_shared_with_a_second_path
    with_speech_files do |run, dir, wave, text|
      original = File.join(File.dirname(dir), "untouched.txt")
      File.link(text, original)
      worker = Whisper.new(nil, Whisper.settings(nil))
      assert_equal :whisper_backend, assert_raises(Failure) { worker.send(:read_text, text) }.reason
      run.release
      refute File.exist?(wave)
      assert File.file?(text)
      assert_equal "test transcript", File.binread(original)
    end
  end

  def test_backend_output_is_drained_and_scrubbed_even_on_cancellation
    child_type = Struct.new(:data, :error, :cancel) do
      def running? = false
      def avail = @consumed ? 0 : data.bytesize
      def avail_err = @consumed ? 0 : error.bytesize
      def read(_size)
        @consumed = true
        cancel&.cancel
        data
      end
      def read_err(_size) = error
    end
    worker = Whisper.new(nil, Whisper.settings(nil))
    token = EltenAPI::Tasks::CancellationToken.new
    [false, true].each do |interrupted|
      child = child_type.new(+"sensitive", +"private", interrupted ? token : nil)
      if interrupted
        assert_raises(EltenAPI::Tasks::Cancelled) { worker.send(:read_output, child, token) }
      else
        assert_equal "sensitive", worker.send(:read_output, child, token)
      end
      assert_empty child.data
      assert_empty child.error
    end
  end
end

class PlaybackTest
  def test_local_transcript_is_scoped_to_thread_and_does_not_play_or_change_message
    engine = Object.new
    engine.define_singleton_method(:prepare) { |_| true }
    engine.define_singleton_method(:transcribe) { |_| +"Treść próby" }
    @hub.define_singleton_method(:transcriber) { engine }
    @screen.define_singleton_method(:confirm) { |_| true }
    with_thread do |form, list|
      message = @screen.send(:selected_message)
      original = message.text
      2.times do
        list.options_menu.shortcuts.fetch("T").call
        assert_equal "Treść próby", form.fields.first.text
        assert_nil player
        assert_equal original, message.text
        form.cancel_button.press
      end
      assert_equal 1, calls("voice")
      log = @hub.diagnostics.report
      assert_match(/result=ok point=transcript_access kind=voice cached=true/, log)
      assert_equal 1, log.scan("result=ok point=transcript_run").size
      assert_equal 2, log.scan("result=ok point=transcript_display").size
      refute_includes log, "Treść próby"
      assert_includes @screen.send(:body, message), "Treść próby"
      refute @screen.send(:transcript_for, message.with(id: "m2"))
    end
    assert_nil @screen.instance_variable_get(:@transcripts)
  end

  def test_declining_does_not_fetch_recording
    @screen.define_singleton_method(:confirm) { |_| false }
    with_thread do |form, list|
      list.options_menu.shortcuts.fetch("T").call
      assert_equal 0, calls("voice")
      log = @hub.diagnostics.report
      assert_includes log, "result=declined point=transcript_consent"
      assert_includes log, "result=declined action=transcript"
      refute_includes log, "point=transcript_run"
      assert_same list, form.fields.first
    end
  end

  def test_transcript_and_audio_buffers_are_released_when_no_longer_needed
    frames, results = [], []
    engine = Object.new
    engine.define_singleton_method(:prepare) { |_| true }
    engine.define_singleton_method(:transcribe) do |bytes|
      frames << bytes
      results << +"Local transcript"
      results.last
    end
    @hub.define_singleton_method(:transcriber) { engine }
    @screen.define_singleton_method(:confirm) { |_| true }
    with_thread do |form, list|
      item = @screen.send(:selected_message)
      list.options_menu.shortcuts.fetch("T").call
      assert_empty frames.last
      assert_equal "Local transcript", results.last
      form.cancel_button.press
      list.options_menu.choose(/^Usuń transkrypcję/)
      assert_empty results.last
      refute_includes list.options.first, "Local transcript"
      list.options_menu.shortcuts.fetch("T").call
      form.cancel_button.press
      @screen.send(:update_history, Page.new([item.with(unread: false)], nil))
      assert_equal "Local transcript", results.last
      @screen.send(:update_history, Page.new([item.with(id: "changed")], nil))
      assert_empty results.last
      assert_nil @screen.send(:transcript_for, item)
      @screen.send(:update_history, Page.new([item], nil))
      list.options_menu.shortcuts.fetch("T").call
      form.cancel_button.press
      assert_equal "Local transcript", results.last
    end
    assert results.all?(&:empty?)
  end

  def test_transcript_consent_with_a_stale_account_does_not_prepare_an_engine
    @screen.define_singleton_method(:confirm) { |_| Session.token = "different"; true }
    @hub.define_singleton_method(:transcriber) { raise "Old account" }
    with_thread do |form, list|
      list.options_menu.shortcuts.fetch("T").call
      assert_equal 0, calls("voice")
      assert_same list, form.fields.first
    end
  end

  def test_lost_copy_permission_removes_the_cached_transcript_without_downloading_again
    engine = Object.new
    engine.define_singleton_method(:prepare) { |_| true }
    engine.define_singleton_method(:transcribe) { |_| +"Local transcript" }
    @hub.define_singleton_method(:transcriber) { engine }
    @screen.define_singleton_method(:confirm) { |_| true }
    @screen.define_singleton_method(:alert) { |_| nil }
    with_thread do |form, list|
      item = @screen.send(:selected_message)
      allowed = true
      @hub.thread_source(@chat.key).define_singleton_method(:copyable_message) do |*, **|
        raise Communicator::Failure.new(:denied) unless allowed
        item
      end
      list.options_menu.shortcuts.fetch("T").call
      assert_equal "Local transcript", form.fields.first.text
      form.cancel_button.press
      allowed = false
      list.options_menu.shortcuts.fetch("T").call
      assert_nil @screen.send(:transcript_for, item)
      refute_includes list.options.first, "Local transcript"
      assert_equal 1, calls("voice")
      assert_same list, form.fields.first
    end
  end

  def test_losing_access_during_transcription_scrubs_the_pending_result
    engine = Object.new
    pending = +"Unpublished transcript"
    engine.define_singleton_method(:prepare) { |_| true }
    engine.define_singleton_method(:transcribe) { |_| Session.token = "new"; pending }
    @hub.define_singleton_method(:transcriber) { engine }
    @screen.define_singleton_method(:confirm) { |_| true }
    with_thread do |form, list|
      list.options_menu.shortcuts.fetch("T").call
      assert_empty pending
      assert_nil @screen.instance_variable_get(:@transcripts)
      assert_same list, form.fields.first
    end
  end

  def test_finished_autoplay_waiting_for_speech_is_cleared_on_blur
    enable_autoplay
    data = @sample.dup
    @hub.thread_source(@chat.key).define_singleton_method(:voice) { |*| data }
    @screen.define_singleton_method(:speech_actived) { true }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      refute_empty data
      assert_nil player
      list.trigger(:blur)
      assert_empty data
    end
  end

  def test_background_does_not_download_audio
    @screen.define_singleton_method(:confirm) { |_| true }
    engine = Object.new
    engine.define_singleton_method(:prepare) { |_| EltenWindow.active = false; true }
    @hub.define_singleton_method(:transcriber) { engine }
    with_thread do |form, list|
      list.options_menu.shortcuts.fetch("T").call
      assert_equal 0, calls("voice")
      assert_same list, form.fields.first
    ensure
      EltenWindow.active = true
    end
  end
end
