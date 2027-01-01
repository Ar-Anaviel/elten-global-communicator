# These cases share PlaybackTest's fake bridge, player and thread.
class PlaybackTest
  def enable_autoplay(mode = "always")
    @hub.configure(["whatsapp"], false, false, voice_autoplay: mode)
    @clock = 0.0
    clock = proc { @clock }
    @screen.define_singleton_method(:now) { clock.call }
  end

  def test_autoplay_requires_opt_in_and_the_setting_survives_restart
    host = Host.new
    hub = host.hub = Hub.new(host)
    assert_equal "never", hub.voice_autoplay
    Form.steps = [proc do |form|
      mode = form.fields.find { |field| field.header.start_with?("Automatycznie pobieraj") }
      assert_equal ["Zgodnie z ustawieniami dla Eltena", "Nigdy", "Gdy brak dostępnej transkrypcji", "Zawsze"], mode.options
      assert_equal 1, mode.index
      mode.index = 2
      assert_match(/WhatsApp.*Messenger.*Telegram/, mode.header)
      refute form.fields.any? { |field| field.header.start_with?("Stosuj wybrany tryb") }
      form.fields[-2].press
    end]
    ModuleSettings.new(host, View.new(host)).run
    assert_equal "without_transcription", Hub.new(host).voice_autoplay
    refute host.state.key?("telegram_autoplay")
    hub.configure([], false, false, voice_autoplay: "elten")
    assert_equal "elten", Hub.new(host).voice_autoplay
    host.state["voice_autoplay"] = "unexpected"
    assert_equal "never", Hub.new(host).voice_autoplay
    with_thread do |form, list|
      list.trigger(:focus)
      form.timer.call
      assert_equal 0, calls("voice")
    end
  end

  def test_inherited_autoplay_reads_elten_at_focus_and_again_before_downloading
    original = Configuration.autoplay
    Configuration.autoplay = :always
    enable_autoplay("elten")
    assert_equal "elten", @hub.voice_autoplay
    with_thread do |form, list|
      list.trigger(:focus)
      Configuration.autoplay = :never
      @clock = 1
      form.timer.call
      assert_equal 0, calls("voice")
      Configuration.autoplay = :without_transcription
      item = @screen.send(:selected_message)
      assert @screen.send(:autoplay_voice?, item)
      key = @screen.send(:transcript_key, item, nil)
      @screen.instance_variable_set(:@transcripts, { key => +"Tekst" })
      refute @screen.send(:autoplay_voice?, item)
      Configuration.autoplay = :always
      assert @screen.send(:autoplay_voice?, item)
      # Changing preferences must not resume a previously cancelled selection.
      list.trigger(:focus)
      @clock = 2
      form.timer.call
      assert_equal 0, calls("voice")
    end
  ensure
    Configuration.autoplay = original
  end

  def test_autoplay_waits_for_stable_focus_and_does_not_restart_on_refresh
    enable_autoplay("without_transcription")
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 0.2
      form.timer.call
      assert_nil player
      @clock = 1
      form.timer.call
      assert player.playing?
      list.gesture(:key_space)
      list.options_menu.shortcuts.fetch("r").call
      list.trigger(:focus)
      @clock = 2
      form.timer.call
      assert player.paused?
      assert_equal 1, calls("voice")
      list.trigger(:select)
      assert player.playing?
      form.cancel_button.press
      list.trigger(:focus)
      @clock = 3
      form.timer.call
      assert_nil player
      assert_equal 1, calls("voice")
    end
  end

  def test_autoplay_can_skip_voice_with_text
    enable_autoplay("without_transcription")
    @pipe.messages.first["text"] = "Treść z nagrania"
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      assert_equal 0, calls("voice")
      list.gesture(:key_space)
      assert player.playing?
    end
  end

  def test_space_takes_the_automatic_download_without_sending_a_second_request
    enable_autoplay
    @screen.define_singleton_method(:speech_actived) { true }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      assert_nil player
      assert_equal 1, calls("voice")
      list.gesture(:key_space)
      assert player.playing?
      assert_equal @sample, player.stream
      assert_equal 1, calls("voice")
      assert_includes @hub.diagnostics.report, "source=manual_takeover"
      assert_nil @screen.instance_variable_get(:@auto_task)
      list.gesture(:key_space)
      form.timer.call
      assert player.paused?
    end
  end

  def test_enter_opens_the_automatic_download_in_the_same_form
    enable_autoplay
    @screen.define_singleton_method(:speech_actived) { true }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      list.trigger(:select)
      assert_same player, form.fields.first
      assert player.playing?
      assert_equal 1, calls("voice")
      form.cancel_button.press
      assert_nil player
    end
  end

  def test_switching_rows_discards_pending_audio_and_allows_the_next_voice_to_play
    enable_autoplay
    @pipe.messages.unshift(@pipe.messages.first.merge("id" => "m0", "time" => 1719999999))
    speaking = true
    @screen.define_singleton_method(:speech_actived) { speaking }
    with_thread do |form, list|
      list.index = 1
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      old = @screen.instance_variable_get(:@auto_task).instance_variable_get(:@bytes)
      refute_empty old
      list.index = 0
      list.trigger(:move)
      assert_empty old
      @pipe.result["id"] = "m0"
      speaking = false
      @clock = 2
      form.timer.call
      assert player.playing?
      list.index = 1
      @pipe.result["id"] = "m1"
      list.trigger(:move)
      @clock = 2.25
      form.timer.call
      assert player.paused?
      @clock = 3
      form.timer.call
      assert player.playing?
      assert_equal %w[m1 m0 m1], @pipe.requests.select { |r| r["op"] == "voice" }.map { |r| r["id"] }
    end
  end

  def test_waiting_for_an_existing_download_honours_manual_cancellation
    bytes = @sample.dup
    fetch = VoiceFetch.new(timeout: 5) { bytes }
    fetch.define_singleton_method(:done?) { false }
    token = EltenAPI::Tasks::CancellationToken.new
    token.define_singleton_method(:sleep) do |_|
      cancel
      raise_if_cancelled!
    end
    assert_raises(EltenAPI::Tasks::Cancelled) { fetch.wait(token) }
    assert_empty bytes
    assert_raises(Failure) { fetch.take }
  end

  def receive_voice(id, time: Time.now.to_i)
    @pipe.preview = id
    @pipe.summary = { "preview_kind" => "voice", "time" => time }
    @pipe.messages.first.merge!("time" => time, "id" => id)
    @pipe.result.merge!("time" => time, "id" => id)
    @hub.refresh
  end

  def test_prefetch_is_separate_from_playback_and_does_not_send_receipts
    receive_voice("m2")
    assert_equal 0, calls("voice")
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    @hub.refresh
    assert_equal 0, calls("voice")
    receive_voice("m3")
    assert_equal 1, calls("voice")
    request = @pipe.requests.find { |r| r["op"] == "voice" }
    assert_equal({ "op" => "voice", "chat" => @chat.id, "id" => "m3", "value" => true }, request)
    assert_equal 0, calls("read_message")
    assert_equal 0, calls("read")
    assert_nil player
    with_thread do |_, list|
      list.gesture(:key_space)
      assert player.playing?
      assert_equal @sample, player.stream
      assert_equal 1, calls("voice")
      assert_includes @hub.diagnostics.report, "point=voice_prefetch kind=voice phase=take cached=true"
    end
  end

  def test_prefetch_ignores_outgoing_muted_older_and_other_account_rows
    client = @hub.thread_source(@chat.key)
    recent = @chat.with(notice_kind: "voice", time: Time.now)
    client.prefetch_voice([recent.with(last_mine: true), recent.with(muted: true),
      recent.with(account: recent.account.with(id: "other")), recent.with(time: Time.now - 2000),
      recent.with(notice_kind: "media"), recent.with(reminder: true)])
    assert_equal 0, calls("voice")
    refute_includes @hub.diagnostics.report, "point=voice_prefetch"
  end

  def test_prefetch_reports_busy_only_for_a_distinct_eligible_note
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    receive_voice("m2")
    client = @hub.thread_source(@chat.key)
    running = client.instance_variable_get(:@prefetched).values.first
    running.define_singleton_method(:done?) { false }
    recent = @hub.inbox.visible.first
    client.prefetch_voice([recent])
    client.prefetch_voice([])
    client.prefetch_voice([recent.with(muted: true, preview: "private-muted-note")])
    client.prefetch_voice([recent.with(preview: "private-other-note")])
    assert_equal 1, calls("voice")
    report = @hub.diagnostics.report
    assert_equal 1, report.scan(/point=voice_prefetch .*reason=worker_busy/).size
    refute_includes report, "private-"
  ensure
    running&.close
  end

  def test_prefetch_timeout_reports_the_explicit_retry_and_does_not_repeat_a_non_retryable_request
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    client = @hub.thread_source(@chat.key)
    cache = client.instance_variable_get(:@prefetched)
    receive_voice("m2")
    task = cache.values.first
    task.define_singleton_method(:take) { raise EltenAPI::Tasks::TimedOut, "private-timeout" }
    assert_equal @sample, @hub.voice(@chat, @hub.history(@chat).items.first)
    assert_equal 2, calls("voice")
    receive_voice("m3")
    task = cache.values.first
    failure = Failure.new(:denied)
    task.define_singleton_method(:take) { raise failure }
    assert_same failure, assert_raises(Failure) { @hub.voice(@chat, @hub.history(@chat).items.first) }
    assert_equal 3, calls("voice")
    report = @hub.diagnostics.report
    assert_equal 1, report.scan(/result=timeout point=voice_prefetch .*phase=retry cached=false retry=true/).size
    refute_includes report, "private-timeout"
    assert_empty cache
  end

  def test_prefetch_rechecks_local_message_before_playing_and_wipes_a_withdrawn_note
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    receive_voice("m2")
    client = @hub.thread_source(@chat.key)
    task = client.instance_variable_get(:@prefetched).values.first
    bytes = task.instance_variable_get(:@bytes)
    item = @hub.history(@chat).items.first
    @pipe.messages.first.merge!("voice" => false, "attachment" => false)
    assert_equal :media_mismatch, assert_raises(Failure) { @hub.voice(@chat, item) }.reason
    assert_match(/result=media_mismatch point=voice_prefetch .*reason=content_changed discarded=true retry=false/,
      @hub.diagnostics.report)
    assert_empty bytes
    assert_equal 1, calls("voice")
    assert_nil player
  end

  def test_prefetch_is_bounded_and_clears_data_on_opt_out_and_disconnect
    client = @hub.thread_source(@chat.key)
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    cache = client.instance_variable_get(:@prefetched)
    receive_voice("m2")
    first = cache.values.first.instance_variable_get(:@bytes)
    %w[m3 m4 m5].each { |id| receive_voice(id) }
    assert_equal 3, cache.size
    assert_empty first
    kept = cache.values.map { |task| task.instance_variable_get(:@bytes) }
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: false)
    assert_empty cache
    assert kept.all?(&:empty?)
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    receive_voice("m6")
    last = cache.values.first.instance_variable_get(:@bytes)
    refute_empty last
    @hub.disconnect
    assert_empty cache
    assert_empty last
  end

  def test_expired_prefetch_is_wiped_and_playback_falls_back_to_an_explicit_fetch
    @hub.configure(["whatsapp"], false, false, whatsapp_voice_prefetch: true)
    receive_voice("m2")
    client = @hub.thread_source(@chat.key)
    task = client.instance_variable_get(:@prefetched).values.first
    bytes = task.instance_variable_get(:@bytes)
    task.instance_variable_set(:@started, task.started - 601)
    with_thread do |_, list|
      list.gesture(:key_space)
      assert player.playing?
      assert_empty bytes
      assert_equal 2, calls("voice")
      refute @pipe.requests.last.key?("value")
      assert_match(/point=voice_prefetch .*phase=close reason=expired count=1 discarded=true/, @hub.diagnostics.report)
    end
  end

  def test_autoplay_waits_for_speech_and_announces_the_timestamp_once_after_playback
    enable_autoplay
    @hub.configure(["whatsapp"], false, false, transcription: @hub.transcription.merge("inline" => true, "enter" => true))
    @pipe.messages.first["text"] = "Długi opis"
    speaking = true
    spoken = []
    @screen.define_singleton_method(:speech_actived) { speaking }
    @screen.define_singleton_method(:speak) { |text, stop:| spoken << [text, stop] }
    with_thread do |form, list|
      item = @screen.send(:selected_message)
      key = @screen.send(:transcript_key, item, nil)
      @screen.instance_variable_set(:@transcripts, { key => +"Pełny tekst" })
      @screen.send(:refresh_rows, force: true)
      list.trigger(:focus)
      tips = list.instance_variable_get(:@tips).join(" ")
      assert_includes tips, "Enter otwiera transkrypcję"
      assert_includes tips, "Alt+Shift+N"
      assert_includes tips, "CTRL+Shift+T"
      assert_includes tips, "Alt+Shift+T"
      refute_includes tips, "Telegram"
      prompt = list.voice_prompt.call(item)
      assert_includes prompt, "Jan"
      refute_match(/Długi opis|Pełny tekst|\d\d:\d\d/, prompt)
      row = list.option_plain_text
      assert_includes row, "Długi opis"
      assert_includes row, "Pełny tekst"
      stamp = row.split("\r\n\r\n").last
      assert_match(/\d\d:\d\d/, stamp)
      @clock = 1
      4.times { form.timer.call }
      assert_nil player
      @clock += 0.5
      speaking = false
      form.timer.call
      assert player.playing?
      trace = @hub.diagnostics.report
      assert_equal 1, trace.lines.grep(/result=pending point=autoplay_wait reason=speech_active/).size
      assert_includes trace, "result=resumed point=autoplay_wait reason=speech_active wait_ms=500"
      assert_empty spoken
      player.position = player.duration
      2.times { form.timer.call }
      assert_equal [[stamp, false]], spoken
      assert_nil list.voice_prompt.call(item)
      assert_equal 1, calls("voice")
    end
  end

  def test_voice_tip_follows_the_enter_setting_and_platform
    assert_match(/Enter otwiera i odtwarza/, Communicator.voice_shortcuts)
    assert_match(/Enter otwiera transkrypcję.*Alt\+Shift\+N/, Communicator.voice_shortcuts(transcription: true))
    Thread.current[:egk_keyboard_scheme] = :macos
    assert_match(/Option\+Shift\+N.*COMMAND\+I/, Communicator.voice_shortcuts(transcription: true))
  ensure
    Thread.current[:egk_keyboard_scheme] = nil
  end

  def test_f1_messenger_keyboard_profile_and_disabled_enter_transcription
    previous = Thread.current[:egk_keyboard_scheme]
    Thread.current[:egk_keyboard_scheme] = :macos
    Language.select("en")
    @hub.define_singleton_method(:direct_network) { |_| "messenger" }
    with_thread do |_form, list|
      tips = list.instance_variable_get(:@tips).join(" ")
      assert_includes tips, "Enter opens and plays"
      assert list.handles?(:key_n)
      assert list.handles?(:key_t)
      assert_includes tips, "Option+Shift+N"
      assert_includes tips, "Option+Shift+T"
      %w[Shift+T F Shift+F U R O C I H].each { |key| assert_includes tips, "COMMAND+#{key} " }
      refute_match(/CTRL\+|Alt\+|Telegram|WhatsApp/, tips)
    end
  ensure
    Thread.current[:egk_keyboard_scheme] = previous
    Language.select("auto")
  end

  def test_autoplay_finishing_in_the_background_does_not_read_metadata
    enable_autoplay
    spoken = []
    @screen.define_singleton_method(:speak) { |text, **| spoken << text }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      assert player.playing?
      EltenWindow.active = false
      player.position = player.duration
      form.timer.call
      EltenWindow.active = true
      form.timer.call
      assert_empty spoken
    end
  ensure
    EltenWindow.active = true
  end

  def test_always_includes_voice_with_text_but_skips_rows_passed_over
    enable_autoplay
    @pipe.messages.first["text"] = "Treść z nagrania"
    @pipe.messages.unshift({ "time" => 1719999999, "mine" => true, "id" => "m0", "text" => "Tekst" })
    with_thread do |form, list|
      list.trigger(:focus)
      list.index = 0
      list.trigger(:move)
      @clock = 1
      form.timer.call
      assert_equal 0, calls("voice")
      list.index = 1
      list.trigger(:move)
      @clock = 2
      form.timer.call
      assert player.playing?
      assert_equal 1, calls("voice")
    end
  end

  def test_no_autoplay_in_background_or_after_blur
    enable_autoplay
    with_thread do |form, list|
      list.trigger(:focus)
      EltenWindow.active = false
      @clock = 1
      form.timer.call
      EltenWindow.active = true
      @clock = 2
      form.timer.call
      assert_equal 0, calls("voice")
      list.trigger(:blur)
      form.index = form.fields[1]
      @clock = 3
      form.timer.call
      assert_equal 0, calls("voice")
    end
  ensure
    EltenWindow.active = true
  end

  def test_telegram_never_mode_skips_automatic_download_but_allows_manual_playback
    enable_autoplay("never")
    @hub.define_singleton_method(:direct_network) { |_| "telegram" }
    @view.define_singleton_method(:telegram?) { |_| true }
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected prompt" }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      assert_equal 0, calls("voice")
      assert_nil player
      list.gesture(:key_space)
      assert player.playing?
      assert_equal 1, calls("voice")
    end
  end

  def test_telegram_autoplay_uses_the_shared_always_mode
    enable_autoplay
    @hub.define_singleton_method(:direct_network) { |_| "telegram" }
    @view.define_singleton_method(:telegram?) { |_| true }
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected prompt" }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      assert_equal 1, calls("voice")
      assert player.playing?
    end
  end

  def test_telegram_autoplay_without_transcription_ignores_stale_cached_text
    enable_autoplay("without_transcription")
    @hub.define_singleton_method(:direct_network) { |_| "telegram" }
    @view.define_singleton_method(:telegram?) { |_| true }
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected prompt" }
    with_thread do |form, list|
      item = @screen.send(:selected_message)
      key = @screen.send(:transcript_key, item, nil)
      @screen.instance_variable_set(:@transcripts, { key => +"Stale" })
      assert_nil @screen.send(:transcript_for, item)
      refute_includes @screen.send(:body, item), "Stale"
      assert_empty list.options_menu.options.keys.grep(/transkry/i)
      @screen.send(:request_transcript, item, nil, replace: true)
      assert_equal 0, calls("voice")
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      assert_equal 1, calls("voice")
      assert player.playing?
    end
  end

  def test_inherited_autoplay_uses_available_transcripts_on_each_direct_route
    original = Configuration.autoplay
    enable_autoplay("elten")
    network = "whatsapp"
    @hub.define_singleton_method(:direct_network) { |_| network }
    with_thread do |_form, _list|
      item = @screen.send(:selected_message)
      key = @screen.send(:transcript_key, item, nil)
      ["whatsapp", "messenger", "telegram", nil].each do |route|
        network = route
        Configuration.autoplay = :never
        refute @screen.send(:autoplay_voice?, item)
        Configuration.autoplay = :without_transcription
        @screen.instance_variable_set(:@transcripts, {})
        assert_equal !route.nil?, @screen.send(:autoplay_voice?, item)
        @screen.instance_variable_set(:@transcripts, { key => +"Local transcript" })
        assert_equal route == "telegram", @screen.send(:autoplay_voice?, item)
        Configuration.autoplay = :always
        assert_equal !route.nil?, @screen.send(:autoplay_voice?, item)
      end
    end
  ensure
    Configuration.autoplay = original
  end

  def test_record_shortcut_accepts_text_and_rechecks_device_and_recipient
    opened = []
    @screen.define_singleton_method(:record_voice) { |trigger| opened << [@chat.key, trigger] }
    with_thread do |form, list|
      shortcut = form.playback_menu.shortcuts.fetch("R")
      editor = form.fields[1]
      [list, editor].each { |field| assert_includes field.instance_variable_get(:@tips).join(" "), "CTRL+Shift+R" }
      editor.set_text("Szkic")
      assert form.playback_menu.shortcuts.key?("R")
      shortcut.call
      assert_equal [[@chat.key, :shortcut]], opened
      assert_equal "Szkic", editor.text
      form.index = editor
      Conference.active = true
      refute form.playback_menu.shortcuts.key?("R")
      shortcut.call
      assert_equal 1, opened.size
      Conference.active = false
      form.playback_menu.shortcuts.fetch("R").call
      assert_equal [[@chat.key, :shortcut]] * 2, opened
      Session.token = "new-session"
      shortcut.call
      assert_equal 2, opened.size
    end
  ensure
    Conference.active = false
  end
end

module RecordingFixtures
  def opus_page(flags, position, payload, sequence)
    "OggS".b + [0, flags, position, 0, sequence, 0, 1, payload.bytesize].pack("CCq<VVVCC") + payload
  end

  def opus_header
    opus_page(2, 0, "OpusHead\x01\x01".b + [312].pack("v") + "\0" * 7, 0)
  end

  def clip(samples = 67_200, tags: "OpusTags", size: nil)
    head = opus_header + opus_page(0, 0, tags, 1)
    eos = opus_page(4, samples + 312, "\xf8\xff\xfe".b, 2)
    return head + eos unless size
    count, rest = (size - head.bytesize - eos.bytesize - 28).divmod(248)
    head + opus_page(0, 0, "x" * 220, 2) * count + opus_page(0, 0, "x" * rest, 3) + eos
  end

  def check_voice_envelope(client, destination)
    limit = Communicator::Document::MAX_BYTES
    note = Communicator::VoiceNote.from_recording(clip(3_601 * 48_000, size: limit))
    assert_equal limit, note.bytes.bytesize
    assert_equal 3_601, note.seconds
    [note.with(seconds: 0), note.with(seconds: Communicator::MediaInfo::MAX_SECONDS + 1),
      note.with(bytes: note.bytes + "x")].each do |invalid|
      assert_raises(Communicator::Failure) { client.send_voice(destination, invalid, @token) }
    end
    client.send_voice(destination, note, @token)
  end
end

class TelegramTest
  include RecordingFixtures

  def test_large_recordings_keep_the_telegram_media_type_and_part_size
    bytes = clip(86_401 * VoiceNote::RATE, size: Document::MAX_BYTES + 137)
    { voice: "voice_note", audio: "audio" }.each do |kind, field|
      destination = upload_chat
      note = VoiceNote.from_recording(bytes, kind: kind)
      assert_instance_of AttachmentTransfer, note.bytes
      assert_equal "90", @client.send_voice(destination, note, @token)
      assert_equal bytes, @wire.parts.map(&:last).join
      assert_equal 86_401, @wire.message.dig("input_message_content", field, "duration")
      assert_operator @wire.sizes.max, :<, BridgePipe::REQUEST_LIMIT
      assert_equal "#{kind}.ogg", @wire.message.dig("input_message_content", field, field, "original_path")
    ensure
      note&.close
    end
  end

  def test_long_voice_at_inline_size_threshold_uses_the_generated_file_transfer
    destination = upload_chat
    check_voice_envelope(@client, destination)
    assert_equal 3_601, @wire.message.dig("input_message_content", "voice_note", "duration")
    assert_equal Document::MAX_BYTES, @wire.parts.sum { |_, bytes| bytes.bytesize }
    assert_operator @wire.sizes.max, :<, BridgePipe::REQUEST_LIMIT
  end
end

class BridgeMessagesTest
  include RecordingFixtures

  def test_large_voice_and_import_use_only_a_private_transfer_identifier
    bytes = clip(86_401 * VoiceNote::RATE, size: Document::MAX_BYTES + 1)
    each_bridge do |client, destination, pipe, log|
      requests = []
      pipe.define_singleton_method(:call) do |query, _, timeout:|
        path = File.join(Dir.tmpdir, "egk-transfer-#{query.fetch('transfer')}", "payload")
        requests << [query, timeout, path, File.binread(path)]
        { "id" => "accepted" }
      end
      [:voice, :audio].each do |kind|
        note = VoiceNote.from_recording(bytes, kind: kind)
        assert_equal "accepted", client.send_voice(destination, note, @token)
        query, timeout, path, payload = requests.last
        refute query.key?("data")
        assert_equal 86_401, query["seconds"] if client.is_a?(WhatsApp)
        assert_equal (kind == :audio), query.key?("media_kind")
        assert_equal "audio", query["media_kind"] if kind == :audio
        assert_equal bytes, payload
        assert_equal AttachmentTransfer::PIPE_TIMEOUT, timeout
        assert_operator JSON.generate(query).bytesize, :<, BridgePipe::REQUEST_LIMIT
        refute_includes log.report, query["transfer"]
        note.close
        refute File.exist?(File.dirname(path))
      ensure
        note&.close
      end
    end
  end

  def test_large_voice_download_checks_the_size_and_token_in_both_bridges
    bytes = clip(900 * VoiceNote::RATE, size: Document::MAX_BYTES + 1)
    each_bridge do |client, destination, pipe, _|
      size = client.is_a?(Messenger) ? nil : bytes.bytesize
      item = client.history(destination, nil, @token).items.first.with(
        voice_seconds: 900, attachment: DownloadableMedia.build("voice", nil, size, 900))
      path = fault = nil
      pipe.define_singleton_method(:call) do |query, _, timeout:|
        id = query.fetch("transfer")
        path = File.join(Dir.tmpdir, "egk-transfer-#{id}", "payload")
        File.open(path, "wbx", 0o600) { |out| out.write(bytes) }
        { "id" => query.fetch("id"), "transfer" => fault == :id ? "x" : id,
          "size" => bytes.bytesize + (fault == :size ? 1 : 0), "audio" => (+"bogus" if fault == :extra) }
      end
      data = client.voice(destination, item, @token)
      assert_instance_of AttachmentTransfer, data
      assert_equal bytes, data.read(&:read)
      data.close
      refute File.exist?(File.dirname(path))
      [:size, :id, :extra].each do |problem|
        fault = problem
        assert_equal :media_mismatch, assert_raises(Failure) { client.voice(destination, item, @token) }.reason
        refute File.exist?(File.dirname(path))
      end
    ensure
      data&.close
    end
  end

  def test_messenger_imported_audio_voice_and_mp3_document_use_distinct_wire_fields
    each_bridge do |client, destination, pipe, log|
      next unless client.is_a?(Messenger)
      frames = []
      transport = MessengerPipe.allocate
      pipe.define_singleton_method(:call) do |query, *, **|
        frames << JSON.parse(transport.send(:encode, query))
        { "id" => "accepted" }
      end
      # Use identical Opus bytes so only the explicit kind distinguishes the two.
      bytes = clip
      track = VoiceNote.from_recording(bytes, kind: :audio)
      microphone = VoiceNote.from_recording(bytes)
      document = Document.new("Utwór.mp3", "\xff\xfb\x90\x64".b + "\0" * 24)
      assert_equal "accepted", client.send_voice(destination, track, @token)
      assert_equal "accepted", client.send_voice(destination, microphone, @token)
      client.send_document(destination, document, @token)
      target = { "account" => destination.account.id, "chat" => destination.id }
      voice = target.merge("op" => "send_voice", "data" => [bytes].pack("m0"))
      assert_equal [
        voice.merge("media_kind" => "audio"),
        voice,
        target.merge("op" => "document", "name" => document.name, "data" => [document.bytes].pack("m0"))
      ], frames
      refute_match(/Utwór|T2dnUw|OpusHead/, log.report)
    end
  end

  def test_whatsapp_and_messenger_long_voice_at_inline_size_threshold_fit_one_envelope
    each_bridge do |client, destination, pipe, _|
      transport = client.is_a?(Messenger) ? MessengerPipe : WhatsAppPipe
      sizes = []
      pipe.define_singleton_method(:call) do |query, *, **|
        sizes << transport.allocate.send(:encode, query).bytesize
        { "id" => "accepted" }
      end
      check_voice_envelope(client, destination)
      assert_equal 1, sizes.size
      assert_operator sizes.first, :>, Document::MAX_BASE64_BYTES
    end
  end
end

class MediaWorkflowTest < Minitest::Test
  include RecordingFixtures

  def test_whatsapp_record_shortcut_starts_capture_from_list_and_retains_text_on_send_and_deletion
    recording_session do |session|
      in_thread do |form, list, editor, voice|
        editor.set_text("Osobny szkic")
        form.index = list
        shortcut = form.playback_menu.shortcuts.fetch("R")
        session.clip = clip
        shortcut.call
        assert_equal [:start_recording], session.calls
        assert_same voice, form.fields.fetch(form.index)
        refute_includes form.fields, editor
        refute_includes form.fields.map(&:header), "Załącz"
        refute form.playback_menu.shortcuts.key?("R")
        shortcut.call
        assert_equal [:start_recording], session.calls
        # A late Enter from the now hidden text field cannot send either draft.
        editor.trigger(:select)
        assert_equal "Osobny szkic", editor.text
        assert_empty @pipe.requests.select { |req| %w[send send_voice].include?(req["op"]) }
        send_button(form).press
        assert_same editor, form.fields.fetch(form.index)
        assert_equal "Osobny szkic", editor.text
        assert_equal ["Wiadomość głosowa", "Wyślij", "Załącz"], form.fields[2, 3].map(&:header)
        refute File.exist?(session.path)
        fresh = form.fields[2]
        fresh.press
        assert_equal [:start_recording, :show], session.calls
        session.clip = nil
        fresh.press
        assert_equal [:start_recording, :show, :show], session.calls
        assert_same editor, form.fields.fetch(form.index)
        assert_equal "Osobny szkic", editor.text
        assert_equal ["Wiadomość głosowa", "Wyślij", "Załącz"], form.fields[2, 3].map(&:header)
        assert_equal ["send_voice"], @pipe.requests.filter_map { |req| req["op"] if %w[send send_voice].include?(req["op"]) }
        refute @pipe.requests.find { |req| req["op"] == "send_voice" }.key?("media_kind")
      end
      assert_equal "Osobny szkic", @hub.drafts[@chat.key]
    end
  end

  def with_voice_encoder(duration, bitrate, mode: :voip, settings: nil)
    fake_audio = Module.new
    fake_audio.const_set(:EncodingError, Class.new(StandardError))
    renderer = fake_audio.const_set(:Renderer, Class.new)
    renderer.define_singleton_method(:render) do |source, output, encoder, metadata|
      data = source.encode(encoder: encoder, metadata: metadata)
      offset = 0
      while offset < data.bytesize
        chunk = data.byteslice(offset, 32_768)
        output.write(chunk)
        offset += chunk.bytesize
      end
      output
    end
    fake_audio.define_singleton_method(:duration) { duration }
    fake_audio.define_singleton_method(:open) { |_path| self }
    fake_audio.define_singleton_method(:downmix) do |to:|
      raise unless to == :mono
      self
    end
    encoder_type = Class.new
    expected_bitrate = bitrate
    encoder_type.define_method(:initialize) do |bitrate:, framesize:, application:, vbr:|
      if settings
        settings << [bitrate, framesize, application, vbr]
        next
      end
      raise unless bitrate == expected_bitrate && framesize == 20 && application == mode && !vbr
    end
    Object.const_set(:Audio, fake_audio)
    Object.const_set(:OpusEncoder, encoder_type)
    yield fake_audio
  ensure
    Object.send(:remove_const, :OpusEncoder) if defined?(::OpusEncoder) && ::OpusEncoder.equal?(encoder_type)
    Object.send(:remove_const, :Audio) if defined?(::Audio) && ::Audio.equal?(fake_audio)
  end

  def test_imported_tags_follow_volume_adjustments_but_never_a_replacement_or_new_recording
    Object.const_set(:VolumeSoundAttribute, Class.new)
    with_voice_encoder(1.4, 48, mode: :audio) do |audio|
      tags = []
      bytes = clip
      audio.define_singleton_method(:encode) { |metadata:, **| tags << metadata; bytes.dup }
      audio.define_singleton_method(:with_attribute) { |*, **| self }
      recording_session do |session|
        Dir.mktmpdir do |dir|
          session.clip = bytes
          session.import = File.join(dir, "first.opus")
          File.binwrite(session.import, bytes)
          recorder = VoiceRecorder.new(VoiceRecorder.path(@host))
          begin
            assert recorder.show
            button = session.button
            button.tags = first = { "TITLE" => "Private title" }
            recorder.prepare
            session.import = File.join(dir, "second.opus")
            File.binwrite(session.import, bytes)
            assert recorder.show
            recorder.prepare
            button.tags = second = { "CHAPTER001" => "00:00:00.500" }
            button.define_singleton_method(:show) do
              with_adjusted_recording(150) do |file|
                FileUtils.mv(file, @path)
                set_source(@path)
              end
            end
            assert recorder.show
            recorder.prepare
            assert_equal [first, {}, second, second], tags
            session.import = nil
            assert recorder.show(start: true)
            assert_nil button.get_tags(false)
            refute_includes @hub.diagnostics.report, "Private title"
          ensure
            recorder.close
          end
        end
      end
    end
  ensure
    Object.send(:remove_const, :VolumeSoundAttribute)
  end

  def test_encoder_preferences_match_across_import_preview_volume_and_upload
    Object.const_set(:VolumeSoundAttribute, Class.new)
    settings = []
    with_voice_encoder(1.4, 48, settings: settings) do |audio|
      bytes = clip
      audio.define_singleton_method(:encode) { |**| bytes.dup }
      audio.define_singleton_method(:with_attribute) { |*, **| self }
      recording_session do |session|
        Dir.mktmpdir do |dir|
          session.import = File.join(dir, "track.opus")
          File.binwrite(session.import, session.clip = bytes)
          recorder = VoiceRecorder.new(VoiceRecorder.path(@host))
          begin
            assert recorder.show
            button = session.button
            button.show_encodersettings
            assert_nil button.draft_settings
            [[24, 40, 2048, 1], [48, 20, 2049, 0]].each do |choice|
              button.encoder_choice = choice
              button.show_encodersettings
              button.get_recording_file
              button.send(:with_adjusted_recording, 125) { |file| assert File.file?(file) }
              assert_equal :audio, recorder.prepare.kind
            end
            assert_equal [[24, 40, :voip, true]] * 3 + [[48, 20, :audio, false]] * 3, settings
            assert_equal bytes, File.binread(session.import)
          ensure
            recorder.close
          end
        end
      end
    end
  ensure
    Object.send(:remove_const, :VolumeSoundAttribute)
  end

  def test_volume_preview_and_cancellation_keep_recording_private
    attribute = Class.new
    Object.const_set(:VolumeSoundAttribute, attribute)
    with_voice_encoder(1.4, 48) do |audio|
      audio.define_singleton_method(:with_attribute) do |kind, factor|
        raise unless kind.equal?(attribute) && factor == 1.5
        self
      end
      recording_session do |control|
        control.clip = clip
        recorder = VoiceRecorder.new(VoiceRecorder.path(@host))
        begin
          assert recorder.show
          original = File.binread(control.path)
          audio.define_singleton_method(:encode) { |**| raise EltenAPI::Tasks::Cancelled }
          @hub.diagnostics.action(:voice_record) do
            control.button.send(:with_adjusted_recording, 150) { flunk "cancelled adjustment" }
          end
          assert_includes @hub.diagnostics.report, "result=interrupted point=recording_adjust"
          refute_includes @hub.diagnostics.report, control.path
          assert_equal original, File.binread(control.path)
          audio.define_singleton_method(:encode) { |metadata:, **| original.dup if metadata.empty? }
          preview = nil
          control.button.send(:with_adjusted_recording, 150) do |file|
            preview = file
            refute_equal file, control.path
            assert_equal File.dirname(control.path), File.dirname(file)
            assert_equal 0o600, File.stat(file).mode & 0o777 unless File::ALT_SEPARATOR
            assert_equal original, File.binread(file)
          end
          refute_nil preview
          refute File.exist?(preview)
          assert_equal original, File.binread(control.path)
        ensure
          recorder.close
        end
      end
    end
  ensure
    Object.send(:remove_const, :VolumeSoundAttribute) if defined?(::VolumeSoundAttribute) && ::VolumeSoundAttribute.equal?(attribute)
  end

  def test_telegram_stereo_to_mono_changes_only_the_copy_for_upload
    mono = clip
    stereo = mono.dup
    stereo.setbyte(37, 2)
    with_voice_encoder(1.4, 32) do |audio|
      audio.define_singleton_method(:encode) { |encoder:, metadata:| mono if encoder.is_a?(::OpusEncoder) && metadata.empty? }
      output = VoiceNote.encode("voice.opus", mono: true)
      assert_equal 1, output.bytes.getbyte(37)
      assert_equal 2, output.seconds
      audio.define_singleton_method(:encode) { |**| stereo }
      assert_equal :recording_encode, assert_raises(Failure) { VoiceNote.encode("voice.opus", mono: true) }.reason
    end
  end

  def test_recording_trace_distinguishes_a_busy_worker_from_encoding_errors
    tasks = EltenAPI::Tasks
    original = tasks.method(:run)
    tasks.define_singleton_method(:run) { |**| raise EltenAPI::Tasks::Busy, "private-worker-data" }
    error = assert_raises(Failure) do
      @hub.diagnostics.action(:voice_record) { VoiceNote.encode("private-file", mono: true) }
    end
    assert_equal :recording_encode, error.reason
    report = @hub.diagnostics.report
    assert_match(/result=busy point=task_queue kind=voice .*exception=EltenAPI::Tasks::Busy/, report)
    refute_includes report, "point=recording_encode"
    refute_match(/private-worker-data|private-file/, report)
  ensure
    tasks.define_singleton_method(:run, original)
  end

  def test_recording_trace_separates_decoder_downmix_encoder_and_output_validation
    log = @hub.diagnostics
    %i[open_audio duration downmix encode validate].each do |substep|
      with_voice_encoder(1.4, 32) do |audio|
        log.mark_fragment
        method = substep == :open_audio ? :open : substep
        if substep == :validate
          audio.define_singleton_method(:encode) { |**| "private-not-audio" }
        else
          audio.define_singleton_method(method) { |*, **| raise IOError, "private-error" }
        end
        assert_raises(Failure) do
          log.action(:voice_record) { VoiceNote.encode("private-file", mono: true, metadata: { "title" => "private-title" }) }
        end
        rows = log.fragment.rows
        assert_equal 1, rows.grep(/point=recording_encode .*substep=#{substep}\b/).size
        refute_includes rows.join, "private-"
      end
    end
  end

  def test_recording_cleanup_after_leaving_the_form_keeps_its_trace
    recording_session do
      recorder = @hub.diagnostics.action(:voice_record) { VoiceRecorder.new(VoiceRecorder.path(@host)) }
      recorder.close
      recorder.close
      report = @hub.diagnostics.report
      trace = report.lines.find { |line| line.include?("result=start action=voice_record") }[/ trace=(\S+)/, 1]
      refute_nil trace
      assert_equal 1, report.lines.grep(/result=ok point=recording_cleanup .*trace=#{trace} /).size
    end
  end

  def test_recording_preview_preserves_the_native_control_and_its_arguments
    native = Class.new do
      def player(file, label: "") = [file, label]
    end
    control = native.new.extend(RecordingPreview)
    output = @hub.diagnostics.action(:voice_record) do
      control.send(:player, "private-file", label: "private-label")
    end
    assert_equal ["private-file", "private-label"], output
    report = @hub.diagnostics.report
    assert_includes report, "result=start point=recording_preview reason=native_preview"
    assert_includes report, "result=ok point=recording_preview"
    refute_match(/private-file|private-label/, report)
  end

  def test_cancelled_and_truncated_import_preserve_source_and_retry_without_inherited_tags
    with_voice_encoder(30.0, 48, mode: :audio) do |audio|
      tags = { "ARTIST" => "Private metadata" }
      audio.define_singleton_method(:metadata) { tags }
      recording_session do |control|
        Dir.mktmpdir do |dir|
          control.import = File.join(dir, "source.opus")
          clean = clip(30 * 48_000)
          original = control.clip = clip(30 * 48_000, tags: "OpusTagsARTIST=Private metadata")
          File.binwrite(control.import, original)
          in_thread do |form, _, editor, voice|
            voice.press
            assert_equal [:show], control.calls
            assert_empty control.preparations
            refute @pipe.requests.any? { |r| r["op"] == "send_voice" }
            submit = send_button(form)
            audio.define_singleton_method(:encode) { |**| raise EltenAPI::Tasks::Cancelled }
            submit.press
            assert_equal :interrupted, @hub.diagnostics.entries.last.result
            short = clip(10 * 48_000)
            audio.define_singleton_method(:encode) { |**| short }
            submit.press
            assert_equal :recording_encode, @hub.diagnostics.entries.last.result
            refute @pipe.requests.any? { |r| r["op"] == "send_voice" }
            assert_equal original, File.binread(control.import)
            kept = []
            audio.define_singleton_method(:encode) do |encoder:, metadata: self.metadata|
              kept << metadata
              clean
            end
            submit.press
            assert_equal [{}], kept
            sent = @pipe.requests.select { |r| r["op"] == "send_voice" }
            assert_equal [30], sent.map { |r| r["seconds"] }
            assert_equal "audio", sent.first["media_kind"]
            assert_equal clean, sent.first["data"].unpack1("m0")
            assert_equal original, File.binread(control.import)
            refute @pipe.requests.any? { |request| request["op"] == "document" }
            trace = @hub.diagnostics.report
            assert_includes trace, "point=recording_draft has_draft=true kind=file"
            assert_match(/point=recording_send .*kind=audio/, trace)
            refute_includes trace, control.import
            assert_same editor, form.fields.fetch(form.index)
          end
        end
      end
    end
  end

  def test_whatsapp_import_uses_audio_and_elapsed_seconds_even_on_retry_with_quote
    track = clip(57 * 48_000 + 19_200)
    assert_equal 58, VoiceNote.from_recording(track).seconds
    assert_equal 1, VoiceNote.from_recording(clip(1), kind: :audio).seconds
    assert_equal 57, VoiceNote.from_recording(clip(57 * 48_000), kind: :audio).seconds
    with_voice_encoder(57.4, 48, mode: :audio) do |audio|
      audio.define_singleton_method(:encode) { |**| track }
      recording_session do |session|
        Dir.mktmpdir do |dir|
          session.import = File.join(dir, "private.wav")
          File.binwrite(session.import, session.clip = "private source")
          in_thread do |form, list, _, voice|
            list.options_menu.choose(/^Odpowiedz$/)
            voice.press
            submit = send_button(form)
            @pipe.reject = :media_host
            submit.press
            @pipe.reject = nil
            submit.press
            sends = @pipe.requests.select { |req| req["op"] == "send_voice" }
            assert_equal 2, sends.size
            sends.each do |req|
              assert_equal [@chat.id, "m1", "audio", 57], req.values_at("chat", "reply_to", "media_kind", "seconds")
              assert_equal track, req["data"].unpack1("m0")
              refute req.key?("name")
            end
            assert_equal session.clip, File.binread(session.import)
            refute_includes @hub.diagnostics.report, session.import
          end
        end
      end
    end
  end

  def test_import_survives_adjustments_but_rerecording_at_the_same_path_is_voice
    Object.const_set(:VolumeSoundAttribute, Class.new)
    with_voice_encoder(1.4, 48, mode: :audio) do |audio|
      track = clip
      audio.define_singleton_method(:encode) { |**| track.dup }
      audio.define_singleton_method(:with_attribute) { |*, **| self }
      recording_session do |session|
        Dir.mktmpdir do |dir|
          session.import = File.join(dir, "private.opus")
          File.binwrite(session.import, session.clip = track)
          rec = VoiceRecorder.new(VoiceRecorder.path(@host))
          begin
            assert rec.show
            assert_equal session.import, session.button.get_recording_file
            assert_equal :audio, session.button.instance_variable_get(:@encoded_preview).kind
            session.button.define_singleton_method(:show) do
              with_adjusted_recording(125) do |file|
                FileUtils.mv(file, @path)
                @source = @path
              end
            end
            2.times do
              assert rec.show
              assert_equal session.path, session.button.source
              assert_equal [:audio, 1], rec.prepare.to_h.values_at(:kind, :seconds)
            end
            assert_equal track, File.binread(session.import)
            session.import = nil
            session.clip = clip(2 * 48_000, tags: "OpusTagsNext")
            assert rec.show(start: true)
            assert_equal [:voice, 2], rec.prepare.to_h.values_at(:kind, :seconds)
          ensure
            rec.close
          end
        end
      end
    end
  ensure
    Object.send(:remove_const, :VolumeSoundAttribute)
  end

  def test_direct_messenger_import_sends_an_audio_track
    direct_messenger
    sent = []
    @source.define_singleton_method(:send_voice) { |_, note, _, reply_to:| sent << [note.kind, note.seconds] }
    with_voice_encoder(1.4, 48, mode: :audio) do |audio|
      track = clip
      audio.define_singleton_method(:encode) { |**| track.dup }
      recording_session do |session|
        Dir.mktmpdir do |dir|
          session.import = File.join(dir, "source.opus")
          File.binwrite(session.import, session.clip = track)
          in_thread do |form, _, _, voice|
            voice.press
            send_button(form).press
            assert_equal [[:audio, 1]], sent
          end
        end
      end
    end
  end

  def test_editor_and_adjustment_do_not_inherit_tags_but_honour_user_edits
    control = Class.new do
      attr_accessor :edited
      def get_tags(default = true) = edited || (default ? { "ARTIST" => "Private" } : nil)
    end.new.extend(RecordingPreview)
    assert_nil control.get_tags(false)
    assert_equal({}, control.get_tags)
    control.edited = { "TITLE" => "Public" }
    assert_equal control.edited, control.get_tags
    assert_equal control.edited, control.get_tags(false)
  end

  def test_large_import_preview_and_upload_keep_the_original_private
    complete = clip(7_201 * VoiceNote::RATE, size: Document::MAX_BYTES + 1)
    with_voice_encoder(7_201.0, 48, mode: :audio) do |source|
      source.define_singleton_method(:encode) { |metadata:, **| complete if metadata.empty? }
      recording_session do |session|
        Dir.mktmpdir do |dir|
          session.import = File.join(dir, "private.wav")
          File.binwrite(session.import, session.clip = "private content")
          recorder = VoiceRecorder.new(VoiceRecorder.path(@host))
          begin
            assert recorder.show
            assert_equal session.import, session.button.get_recording_file
            preview = nil
            Form.steps = [proc do |form|
              player = form.fields.first
              preview = player.file
              assert player.playing?
              assert_nil player.stream
              assert_equal complete, File.binread(preview)
              form.cancel_button.press
            end]
            session.button.send(:player, session.import)
            refute File.exist?(File.dirname(preview))
            note = recorder.prepare
            assert_equal :audio, note.kind
            assert_equal 7_201, note.seconds
            assert_equal complete, note.bytes.read(&:read)
            assert_equal "private content", File.binread(session.import)
          ensure
            Form.steps = []
            note&.close
            recorder.close
          end
        end
      end
    end
  end

  def test_cancelling_a_long_opus_render_removes_the_partial_transfer
    with_voice_encoder(7_201.0, 48, mode: :audio) do |source|
      path = nil
      source.define_singleton_method(:encode) { |**| raise "unexpected in-memory encoding" }
      source::Renderer.define_singleton_method(:render) do |_, output, _, _|
        path = output.file.path
        output.write("partial")
        output.token.cancel
        output.write("unexpected")
      rescue EltenAPI::Tasks::Cancelled
        raise ::Audio::EncodingError
      end
      error = assert_raises(Failure) { VoiceNote.encode("private.wav", mono: false, kind: :audio) }
      assert_equal :interrupted, error.reason
      refute_nil path
      refute Dir.exist?(File.dirname(path))
      refute_includes @hub.diagnostics.report, path
    end
  end

  def test_long_import_keeps_fractional_tail_and_rejects_a_truncated_stream
    with_voice_encoder(900.05, 48, mode: :audio) do |source|
      complete = clip(900 * VoiceNote::RATE + 2_400)
      source.define_singleton_method(:encode) { |**| complete }
      note = VoiceNote.encode("private.wav", mono: false, kind: :audio)
      assert_equal 900, note.seconds
      assert_equal complete, note.bytes
    end
    with_voice_encoder(3_601.0, 48, mode: :audio) do |source|
      truncated = clip(900 * VoiceNote::RATE)
      source.define_singleton_method(:encode) { |**| truncated }
      error = assert_raises(Failure) { VoiceNote.encode("private.wav", mono: false, kind: :audio) }
      assert_equal :recording_encode, error.reason
    end
  end

  def test_long_recording_keeps_its_original_bytes_on_retry
    complete = clip(4_201 * VoiceNote::RATE, size: Document::MAX_BYTES + 1)
    sent = []
    @pipe.define_singleton_method(:call) do |request, token, **options|
      if request["op"] == "send_voice"
        path = File.join(Dir.tmpdir, "egk-transfer-#{request.fetch('transfer')}", "payload")
        sent << [request, path, File.binread(path)]
      end
      super(request, token, **options)
    end
    recording_session do |control|
      control.clip = complete
      in_thread do |form, _, _, voice|
        voice.press
        @pipe.reject = :media_host
        send_button(form).press
        assert_equal complete, File.binread(control.path)
        @pipe.reject = nil
        send_button(form).press
        assert_equal 2, sent.length
        refute_equal sent.first[1], sent.last[1]
        sent.each do |request, path, data|
          assert_equal 4_201, request["seconds"]
          refute request.key?("data")
          assert_equal complete, data
          refute File.exist?(File.dirname(path))
        end
      end
    end
  end
end
