module Communicator
  class Form
    alias wait_without_announcement wait

    def bind_context(&block) = @context = block
    def playback_menu = TestMenu.new.tap { |menu| @context.call(menu) }
  end

  class TestControl
    def add_tip(tip) = (@tips ||= []) << tip

    def gesture(event, shift: false, ctrl: false, alt: false)
      @events.fetch(event).call([shift, ctrl, alt])
    end
  end

  class Player
    attr_reader :closed, :updates, :stream, :header, :output_device, :file
    attr_accessor :position, :duration

    def initialize(file, stream: nil, label:, quiet:, autoplay:)
      media = file && !stream && File.file?(file) &&
        (VideoFile.name?(File.basename(file)) || DownloadedFile.audio_name?(File.basename(file)) || File.basename(file) == "track.aac")
      raise "Invalid source or autoplay" unless quiet && !autoplay && (file == "mock-preview.opus" || (!file && stream) || media)
      @file = file
      @header = label
      @stream = stream
      @duration, @position, @updates, @playing = 15, 0, 0, false
    end

    def sound = self
    def output_device=(device)
      raise "Routed after playback" if playing?
      @output_device = device
    end
    def opened? = !@closed
    def play = @playing = true
    def pause = @playing = false
    def paused? = !@playing
    def playing? = @playing
    def status = completed ? :stopped : (playing? ? :playing : :paused)
    def completed = @position >= @duration
    def close = @closed = true
    def update = @updates += 1
  end
end

class PlaybackTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sim"
    host = Host.new
    @hub = host.hub = Hub.new(host)
    @hub.configure(["whatsapp"], false, false, newest_first: false)
    @pipe = ThreadExtrasTest::VoicePipe.new
    @pipe.messages = [{ "time" => 1720000000, "mine" => false, "id" => "m1", "sender" => "Jan",
      "voice" => true, "duration" => 15, "attachment" => true, "unread" => true }]
    @sample = "OggS".b + "\x00".b * 22 + "\x01\x13OpusHead".b + "\x00".b * 11
    @pipe.result = { "id" => "m1", "audio" => [@sample].pack("m0") }
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
    @chat = @hub.inbox.visible.first
    @view = View.new(host)
    @screen = ThreadView.new(@hub, @view, @chat)
    @screen.define_singleton_method(:speech_actived) { false }
    @screen.define_singleton_method(:key_first_pressed?) { |key| key == :key_space }
    @screen.define_singleton_method(:key_held?) { |key| key == :key_up }
  end

  def with_thread
    Form.steps = [proc do |form|
      yield form, form.fields.first
      form.cancel_button.press
    end]
    @screen.run
  end

  def player = @screen.instance_variable_get(:@voice)
  def calls(op) = @pipe.requests.count { |request| request["op"] == op }

  %i[space enter background].each do |trigger|
    define_method(:"test_voice_start_failure_closes_once_and_allows_retry_after_#{trigger}") do
      clock = 0.0
      alerts = []
      @screen.define_singleton_method(:now) { clock }
      @screen.define_singleton_method(:alert) { |text| alerts << text }
      with_thread do |form, list|
        trigger == :enter ? list.trigger(:select) : list.gesture(:key_space)
        failed = player
        read_before = calls("read_message")
        failed.define_singleton_method(:status) { :stopped }
        failed.define_singleton_method(:playing?) { false }
        EltenWindow.active = false if trigger == :background
        clock += 1.25
        form.timer.call
        assert failed.closed
        assert_nil player
        assert_same list, form.fields.first
        assert_empty alerts if trigger == :background
        EltenWindow.active = true
        2.times { form.timer.call }
        assert_equal ["Nie można odtworzyć nagrania."], alerts
        assert_equal read_before, calls("read_message")
        assert_equal 0, calls("played")
        refute_includes @hub.diagnostics.report, "point=playback_notify kind=voice mine="
        list.gesture(:key_space)
        refute_same failed, player
        assert player.playing?
      end
    ensure
      EltenWindow.active = true
    end
  end

  def test_manual_voice_space_keeps_the_request_when_focus_changes_during_download
    @hub.define_singleton_method(:voice) do |*args, **options|
      super(*args, **options).tap { EltenWindow.active = false }
    end
    with_thread do |form, list|
      EltenWindow.active = false
      list.trigger(:select)
      assert_same list, form.fields.first
      list.gesture(:key_space)
      assert_nil player
      assert_equal 0, calls("voice")
      EltenWindow.active = true
      tasks = Thread.current[:egk_test_ui] = []
      list.gesture(:key_space)
      assert_instance_of PlaybackWait, tasks.find { |task| task[:title] == "Pobieranie wiadomości głosowej" }.fetch(:ui)
      assert player.playing?
      refute Communicator.foreground?
      player.position = 2
      form.timer.call
      assert player.playing?
      assert_equal 0, calls("read_message")
      EltenWindow.active = true
      list.gesture(:key_space)
      assert player.paused?
      assert_equal 1, calls("voice")
    end
  ensure
    Thread.current[:egk_test_ui] = nil
    EltenWindow.active = true
  end

  def test_voice_trace_links_manual_takeover_to_autoplay_and_distinguishes_gestures
    enable_autoplay
    @screen.define_singleton_method(:speech_actived) { true }
    @screen.define_singleton_method(:keyboard_binding_pressed?) { |*, **| true }
    with_thread do |form, list|
      list.trigger(:focus)
      @clock = 1
      form.timer.call
      list.gesture(:key_space)
      player.position = 0.5
      3.times { form.timer.call }
      list.options_menu.choose(/^Wstrzymaj wiadomość głosową$/)
      list.trigger(:key_n)
      form.cancel_button.press
      list.trigger(:select)
      form.cancel_button.press
      report = @hub.diagnostics.report(network: "whatsapp")
      start = report.lines.find { |line| line.include?("result=start action=voice surface=messages trigger=autoplay") }
      refute_nil start
      trace = start[/ trace=([a-f0-9]+-\d+)/, 1]
      refute_nil trace
      lines = report.lines.select { |line| line.include?(" trace=#{trace} ") }
      assert_equal 1, lines.grep(/result=takeover point=playback_end/).size
      assert_equal 1, lines.grep(/result=queued point=task_queue kind=voice timeout_ms=55000/).size
      assert_equal 1, lines.grep(/result=start point=task_worker kind=voice wait_ms=\d+/).size
      assert_equal 1, lines.grep(/result=ok point=task_result kind=voice elapsed_ms=\d+/).size
      assert_equal 1, lines.grep(/result=pending action=voice surface=messages trigger=space/).size
      assert_equal 1, lines.grep(/result=ok point=playback_check state=playing/).size
      assert_equal 1, lines.grep(/stage=voice result=ok source=manual_takeover/).size
      assert_includes report, "result=paused action=voice surface=messages trigger=menu"
      assert_includes report, "result=pending action=voice surface=messages trigger=shortcut"
      assert_includes report, "result=pending action=voice surface=messages trigger=enter"
      refute_includes report, [@sample].pack("m0")
      refute_includes report, "Jan"
    end
  end

  def test_progress_uses_current_player_clock_only_on_request_and_does_not_change_playback
    spoken = []
    @screen.define_singleton_method(:speak) { |text| spoken << text }
    with_thread do |form, list|
      assert_same_info_shortcut(list)
      list.gesture(:key_space)
      assert_same_info_shortcut(list)
      progress = list.options_menu.options.fetch("Odczytaj postęp wiadomości głosowej")
      player.duration = 149.2
      player.position = 100.8
      list.gesture(:key_left)
      assert_empty spoken
      progress.call
      assert_equal ["1 minuta i 40 sekund z 2 minut i 29 sekund."], spoken
      assert player.playing?
      assert_equal 100.8, player.position
      assert_equal 0, calls("read_message")
      list.gesture(:key_space)
      player.position = 0
      form.timer.call
      assert_equal 1, spoken.size
      list.options_menu.choose(/^Odczytaj postęp wiadomości głosowej/)
      assert_equal "0 sekund z 2 minut i 29 sekund.", spoken.last
      assert player.paused?
      assert_equal 1, calls("voice")
    end
  end

  def test_progress_in_details_is_scoped_to_player_and_declines_polish_units
    spoken = []
    @screen.define_singleton_method(:speak) { |text| spoken << text }
    with_thread do |form, list|
      list.trigger(:select)
      progress = form.playback_menu.shortcuts.fetch("i")
      player.duration = 2 * 3600 + 1
      player.position = 3600 + 2 * 60 + 22
      progress.call
      assert_equal "1 godzina, 2 minuty i 22 sekundy z 2 godzin i 1 sekundy.", spoken.last
      player.duration = 3600 + 60
      player.position = 12 * 60 + 14
      progress.call
      assert_equal "12 minut i 14 sekund z 1 godziny i 1 minuty.", spoken.last
      player.duration = 21
      player.position = 1
      progress.call
      assert_equal "1 sekunda z 21 sekund.", spoken.last
      form.index = form.fields[1]
      refute form.playback_menu.shortcuts.key?("i")
      form.cancel_button.press
    end
  end

  def test_progress_rejects_stale_player_completed_or_different_message_and_background
    spoken = []
    @screen.define_singleton_method(:speak) { |text| spoken << text }
    @pipe.messages.unshift({ "time" => 1719999999, "mine" => true, "id" => "m0", "text" => "Tekst" })
    with_thread do |_, list|
      list.gesture(:key_space)
      progress = list.options_menu.options.fetch("Odczytaj postęp wiadomości głosowej")
      EltenWindow.active = false
      progress.call
      EltenWindow.active = true
      list.index = 0
      refute list.options_menu.options.key?("Odczytaj postęp wiadomości głosowej")
      progress.call
      list.index = 1
      player.position = player.duration
      refute list.options_menu.options.key?("Odczytaj postęp wiadomości głosowej")
      progress.call
      list.gesture(:key_space)
      progress.call
      assert_empty spoken
      list.options_menu.choose(/^Odczytaj postęp wiadomości głosowej/)
      assert_equal ["0 sekund z 15 sekund."], spoken
    end
  ensure
    EltenWindow.active = true
  end

  def assert_same_info_shortcut(list)
    menu = list.options_menu
    assert_same menu.options.fetch("Informacje o wiadomości"), menu.shortcuts.fetch("i")
  end

  def test_enter_opens_playing_voice_in_place_and_tab_keeps_editor_and_audio
    details = []
    @screen.define_singleton_method(:display_text) { |text, header:| details << [text, header] }
    with_thread do |form, list|
      editor = form.fields[1]
      editor.set_text("Szkic")
      list.trigger(:select)
      list.trigger(:blur) # Native Form#replace_fields blurs the displaced list.
      sound = form.fields.first
      assert_equal 0, form.index
      assert_same player, sound
      assert sound.playing?
      assert_equal @sample, sound.stream
      form.playback_menu.choose(/^Treść wiadomości głosowej/)
      assert_equal "Jan", details.first.last
      assert_includes details.first.first, "Wiadomość głosowa. 0 min 15 s"
      sound.position = sound.duration
      form.timer.call
      assert sound.paused?
      assert_equal 0, sound.position
      refute sound.closed
      sound.play
      sound.position = 2
      assert_same editor, form.fields[1]
      form.index = editor
      form.timer.call
      assert sound.playing?
      assert_equal "Szkic", editor.text
      form.cancel_button.press
      assert sound.closed
      assert_equal "Szkic", editor.text
      assert_nil player
      assert_equal 1, calls("voice")
      assert_equal 1, calls("read_message")
      assert_same list, form.fields[form.index]
      assert_equal 0, list.index
    end
    assert_equal "Szkic", @hub.drafts[@chat.key]
  end

  def test_enter_reuses_playing_or_paused_stream_and_closes_it_when_message_disappears
    with_thread do |form, list|
      [false, true].each do |paused|
        list.gesture(:key_space)
        sound = player
        sound.position = 3.5
        list.gesture(:key_space) if paused
        list.trigger(:select)
        assert_same sound, form.fields.first
        assert sound.playing?
        assert_equal 3.5, sound.position
        if paused
          @hub.instance_variable_set(:@live_page, Page.new([], nil))
          form.timer.call
        else
          form.cancel_button.press
        end
        assert_nil player
        assert sound.closed
        assert_same list, form.fields.first
      end
      assert_equal 2, calls("voice")
    end
  end

  def test_enter_discards_player_on_session_change
    sound = nil
    with_thread do |form, list|
      list.trigger(:select)
      sound = form.fields.first
      Session.token = "new-session"
      form.timer.call
    end
    assert sound.closed
    assert_nil player
  end

  def test_whatsapp_sends_one_separate_receipt_on_progress_even_if_the_message_is_already_read
    @pipe.unread = 0
    @pipe.messages.first["unread"] = false
    @chat = @chat.with(unread: 0)
    @hub.inbox.set_unread(@chat.key, 0)
    with_thread do |form, list|
      list.gesture(:key_space)
      form.timer.call
      assert_equal 0, calls("played")
      player.position = 0.1
      form.timer.call
      list.gesture(:key_space)
      list.gesture(:key_space)
      2.times { form.timer.call }
      assert_equal 0, calls("read_message")
      assert_equal [{ "op" => "played", "account" => @chat.account.id, "chat" => @chat.id, "id" => "m1" }],
        @pipe.requests.select { |request| request["op"] == "played" }
    end
  end

  def test_whatsapp_read_and_played_receipts_are_independent
    with_thread do |form, list|
      list.gesture(:key_space)
      player.position = 0.1
      4.times { form.timer.call }
      assert_equal 1, calls("read_message")
      assert_equal 1, calls("played")
      assert_equal 0, @hub.inbox.chats.fetch(@chat.key).unread
    end
  end

  def test_whatsapp_does_not_acknowledge_own_voice_messages
    @pipe.messages.first.merge!("mine" => true, "unread" => false)
    with_thread do |form, list|
      list.gesture(:key_space)
      player.position = 0.1
      3.times { form.timer.call }
      assert_equal 0, calls("played")
    end
  end

  def test_enter_plays_telegram_voice_without_prompt_and_acknowledges_only_actual_playback
    @hub.configure(["whatsapp"], false, false, transcription: @hub.transcription.merge("enter" => true))
    @hub.define_singleton_method(:direct_network) { |_| "telegram" }
    @hub.define_singleton_method(:transcriber) { raise "Telegram must not prepare a speech engine" }
    @view.define_singleton_method(:telegram?) { |_| true }
    played = []
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected voice confirmation" }
    @hub.define_singleton_method(:voice_played) { |_, note| played << note.id }
    with_thread do |form, list|
      refute list.handles?(:key_t)
      assert list.handles?(:key_n)
      refute list.options_menu.shortcuts.key?("T")
      tips = list.instance_variable_get(:@tips).join(" ")
      assert_includes tips, "Enter otwiera i odtwarza"
      assert_includes tips, "Alt+Shift+N"
      refute_includes tips, "Shift+T"
      refute_includes tips, "transkrypcję"
      list.trigger(:select)
      assert_same player, form.fields.first
      assert player.playing?
      form.timer.call
      assert_empty played
      player.position = player.duration
      form.timer.call
      player.play
      player.position = 1
      form.timer.call
      form.cancel_button.press
      assert_equal ["m1"], played
      assert_equal 1, calls("voice")
    end
  end

  def test_enter_on_text_or_original_message_never_autoplays
    previews = []
    @screen.define_singleton_method(:display_text) { |text, **| previews << text }
    @pipe.messages << { "time" => 1720000001, "mine" => true, "id" => "m2", "text" => "Tekst", "reply_to" => "m1" }
    with_thread do |form, list|
      list.trigger(:select)
      assert_includes form.fields.first.text, "Tekst"
      assert_empty previews
      form.cancel_button.press
      list.options_menu.choose(/^Pokaż wiadomość źródłową/)
      assert_includes previews.last, "Wiadomość głosowa"
      assert_equal 0, calls("voice")
    end
  end

  def test_invalid_audio_preserves_details_and_does_not_open_a_player
    @pipe.result["id"] = "different"
    with_thread do |form, list|
      list.trigger(:select)
      assert_nil player
      assert_equal 1, calls("voice")
      assert_includes form.fields.first.text, "Wiadomość głosowa"
      refute_includes form.fields.first.text, "different"
      form.cancel_button.press
    end
  end

  def test_enter_closes_audio_if_replacing_the_history_control_fails
    with_thread do |form, list|
      sound = nil
      form.define_singleton_method(:replace_fields) do |fields, **|
        next super(fields) unless fields.first.is_a?(Communicator::Player)
        sound = fields.first
        raise IOError
      end
      assert_raises(IOError) { list.trigger(:select) }
      assert sound.closed
      assert_nil player
    end
  end

  def test_large_voice_plays_from_the_private_file_until_closed
    bytes = @sample + "x" * Document::MAX_BYTES
    @pipe.messages.first.merge!("downloadable" => true, "media" => { "kind" => "voice", "bytes" => bytes.bytesize })
    @pipe.define_singleton_method(:call) do |request, token, **options|
      next super(request, token, **options) unless request["op"] == "voice"
      @requests << request
      path = File.join(Dir.tmpdir, "egk-transfer-#{request.fetch('transfer')}", "payload")
      File.open(path, "wbx", 0o600) { |out| out.write(bytes) }
      { "id" => request.fetch("id"), "transfer" => request.fetch("transfer"), "size" => bytes.bytesize }
    end
    sound = nil
    with_thread do |form, list|
      list.gesture(:key_space)
      sound = player
      assert sound.playing?
      assert_nil sound.stream
      assert_equal bytes, File.binread(sound.file)
      list.gesture(:key_space)
      assert sound.paused?
      list.gesture(:key_space)
      assert_same sound, player
      assert_equal 1, calls("voice")
      assert_equal 0, calls("read_message")
    end
    assert sound.closed
    refute File.exist?(File.dirname(sound.file))
  end

  def test_space_toggles_the_same_stream_and_native_player_handles_modified_arrows
    sound = nil
    with_thread do |form, list|
      list.gesture(:key_space, ctrl: true)
      assert_nil player
      list.gesture(:key_space)
      sound = player
      assert sound.playing?
      assert_equal @sample, sound.stream
      form.timer.call
      assert_equal 0, calls("read_message")
      sound.position = 2.5
      form.timer.call
      list.gesture(:key_space)
      assert sound.paused?
      list.gesture(:key_space)
      assert_same sound, player
      assert_equal 2.5, sound.position
      assert sound.playing?
      list.gesture(:key_left)
      list.gesture(:key_right)
      list.gesture(:keyr_control, ctrl: true)
      list.gesture(:keyr_shift, shift: true)
      list.gesture(:keyr_shift, shift: true, ctrl: true)
      assert_equal 4, sound.updates
      assert_equal 0, list.index
      list.options_menu.choose(/^Wstrzymaj wiadomość głosową/)
      assert sound.paused?
      list.options_menu.choose(/^Wznów wiadomość głosową/)
      assert sound.playing?
      form.timer.call
      assert_equal 1, calls("voice")
      assert_equal 1, calls("read_message")
    end
    assert sound.closed
  end

  def test_position_shortcut_is_suppressed_only_in_the_player_update
    control = Class.new do
      def keyboard_action_pressed?(action) = action
      def update = yield
    end.new
    control.extend(Communicator::ThreadVoice::PlaybackKeys)
    control.update do
      assert_equal :list_position, control.keyboard_action_pressed?(:list_position)
      control.handle_tempo_key
      assert_nil control.keyboard_action_pressed?(:list_position)
      assert_nil control.keyboard_action_pressed?(:list_count)
      assert_equal :list_end, control.keyboard_action_pressed?(:list_end)
    end
    assert_equal :list_count, control.keyboard_action_pressed?(:list_count)
    assert_raises(IOError) do
      control.update do
        control.handle_tempo_key
        raise IOError
      end
    end
    assert_equal :list_position, control.keyboard_action_pressed?(:list_position)
  end

  def test_downloadable_voice_is_playable_but_never_listed_as_a_file
    @pipe.messages.first.merge!("downloadable" => true,
      "media" => { "kind" => "voice", "seconds" => 15, "bytes" => @sample.bytesize })
    with_thread do |form, list|
      refute_includes form.fields.map(&:header), "Załączniki"
      refute_includes list.options_menu.options.keys, "Zapisz jako"
      assert_includes list.options_menu.options.keys, "Odtwórz wiadomość głosową"
      assert_equal 0, calls("voice")
      list.gesture(:key_space)
      assert player.playing?
      list.gesture(:key_space)
      assert player.paused?
      assert_equal 1, calls("voice")
      assert_equal 0, calls("download")
    end
  end

  def test_blur_pauses_and_disappearing_message_closes_stream
    with_thread do |form, list|
      list.gesture(:key_space)
      sound = player
      list.trigger(:blur)
      assert sound.paused?
      list.gesture(:key_space)
      assert sound.playing?
      @hub.instance_variable_set(:@live_page, Page.new([], nil))
      form.timer.call
      assert sound.closed
      list.gesture(:key_space)
      assert_nil player
      assert_equal 1, calls("voice")
    end
  end

  def test_repeated_space_invalid_response_and_session_change
    with_thread do |_, list|
      @screen.define_singleton_method(:key_first_pressed?) { |_| false }
      list.gesture(:key_space)
      assert_equal 0, calls("voice")
      @screen.define_singleton_method(:key_first_pressed?) { |_| true }
      @pipe.result["id"] = "other"
      list.gesture(:key_space)
      assert_nil player
      Session.token = "other"
      list.gesture(:key_space)
      assert_nil player
      assert_equal 1, calls("voice")
    end
  end

  def test_stale_menu_does_not_download_replaced_recording
    with_thread do |form, list|
      menu = list.options_menu
      note = @hub.history(@chat).items.first
      changed = note.with(attachment: MediaInfo.build("voice", nil, 1000, note.voice_seconds))
      @hub.instance_variable_set(:@live_page, Page.new([changed], nil))
      form.timer.call
      menu.choose(/^Odtwórz wiadomość głosową/)
      assert_nil player
      assert_equal 0, calls("voice")
    end
  end

  def test_telegram_space_and_menu_play_without_prompts_and_report_progress_only_once
    @view.define_singleton_method(:telegram?) { |_| true }
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected voice confirmation" }
    played = []
    @hub.define_singleton_method(:voice_played) { |_, note| played << note.id }
    with_thread do |form, list|
      list.gesture(:key_space)
      assert player.playing?
      assert_equal 1, calls("voice")
      form.timer.call
      assert_empty played
      player.position = 0.1
      form.timer.call
      list.gesture(:key_space)
      list.gesture(:key_space)
      2.times { form.timer.call }
      assert_equal ["m1"], played
      player.position = player.duration
      form.timer.call
      assert_nil player
      list.options_menu.choose(/^Odtwórz wiadomość głosową/)
      assert player.playing?
      form.timer.call
      assert_equal ["m1"], played
    end
  end

  def test_messenger_audio_checks_are_scoped_to_messenger
    player = VoicePlayer.new
    box = proc { |name, body| [8 + body.bytesize].pack("N") + name + body }
    mp4 = box.call("ftyp", "M4A \0\0\0\0") + box.call("moov", "sounmp4a") + box.call("mdat", "1" * 24)
    aac = "\xff\xf1\x50\x80\x06\x1f\xfc".b + "1" * 41
    mp3 = "\xff\xfb\x90\x64".b + "1" * 413
    [mp4, aac, mp3].each do |data|
      assert_equal :audio, assert_raises(Failure) { player.open(data) }.reason
      sound = player.open(data, messenger: true)
      assert_equal data, sound.stream
      sound.close
    end
    [mp4[0...-1], mp4.sub("soun", "vide"), mp4.sub("mp4a", "xxxx"), aac[0...-1],
      "\xff".b * 48, "ID3" + "\xff".b * 55, "MZ" + "0" * 100, aac + "a" * VoicePlayer::MAX_BYTES].each do |invalid|
      assert_equal :audio, assert_raises(Failure) { player.open(invalid, messenger: true) }.reason
    end
  end

  def test_playback_accepts_over_a_day_but_rejects_an_invalid_duration
    controller = VoicePlayer.new
    sound = Player.new(nil, stream: @sample, label: "", quiet: true, autoplay: false)
    controller.define_singleton_method(:open_player) { |_| sound }
    sound.duration = 86_401.25
    assert_same sound, controller.open(@sample)
    sound.duration = MediaInfo::MAX_SECONDS + 1
    assert_equal :audio, assert_raises(Failure) { controller.open(@sample) }.reason
    assert sound.closed
  ensure
    sound&.close
  end

  def test_invalid_duration_closes_unplayable_stream
    sound = Player.new(nil, stream: @sample, label: "", quiet: true, autoplay: false)
    sound.duration = 0
    controller = VoicePlayer.new
    controller.define_singleton_method(:open_player) { |_| sound }
    error = assert_raises(Failure) do
      @hub.diagnostics.action(:voice) { controller.open(@sample) }
    end
    assert_equal :audio, error.reason
    assert_includes @hub.diagnostics.report, "result=audio point=playback_open opened=true reason=invalid_duration"
    assert sound.closed
    refute sound.playing?
  end

  def test_playback_logs_the_native_exception_before_translation_without_its_text
    controller = VoicePlayer.new
    controller.define_singleton_method(:open_player) { |_| raise IOError, "private-audio-path" }
    error = assert_raises(Failure) do
      @hub.diagnostics.action(:voice) { controller.open(@sample) }
    end
    assert_equal :audio, error.reason
    report = @hub.diagnostics.report
    assert_match(/result=audio point=playback_open at=voice_player.rb:\d+:checked_player exception=IOError/, report)
    refute_includes report, "private-audio-path"
  end

  def test_playback_reports_one_gap_and_a_recovered_status_query_without_restarting
    clock = 0.0
    @screen.define_singleton_method(:now) { clock }
    with_thread do |form, list|
      list.gesture(:key_space)
      player.position = 0.5
      state = :playing
      player.define_singleton_method(:status) do
        raise IOError, "private-audio-path" if state == :broken
        state
      end
      form.timer.call
      clock = 1.0
      state = :stalled
      4.times { form.timer.call }
      clock = 2.25
      state = :playing
      3.times { form.timer.call }
      state = :broken
      3.times { form.timer.call }
      state = :playing
      3.times { form.timer.call }
      report = @hub.diagnostics.report
      assert_equal 1, report.lines.grep(/result=stalled point=playback_state/).size
      assert_equal 1, report.lines.grep(/result=resumed point=playback_state .*gap_ms=1250/).size
      assert_equal 1, report.lines.grep(/point=playback_state reason=decoder_state .*exception=IOError/).size
      assert_equal 1, report.lines.grep(/result=ok point=playback_state .*retry=true/).size
      assert_equal 1, report.lines.grep(/result=ok point=playback_check/).size
      assert_equal 1, report.lines.grep(/point=playback_notify/).size
      assert_equal 1, calls("voice")
      assert player.playing?
      refute_includes report, "private-audio-path"
    end
  end

  def test_playback_control_keeps_the_original_exception
    with_thread do |_, list|
      list.gesture(:key_space)
      player.define_singleton_method(:update) { raise IOError, "private-player-name" }
      assert_raises(IOError) { list.gesture(:key_left) }
      report = @hub.diagnostics.report
      assert_match(/point=playback_control audio_stage=update .*exception=IOError/, report)
      refute_includes report, "private-player-name"
    end
  end

  def test_position_probe_has_no_effect_on_pause_seek_or_receipts
    clock = 0.0
    @screen.define_singleton_method(:now) { clock }
    with_thread do |form, list|
      list.gesture(:key_space)
      player.position = 2.5
      form.timer.call
      20.times { clock += 0.25; form.timer.call }
      player.position = 1.25
      4.times { clock += 0.25; form.timer.call }
      assert_equal 1.25, player.position
      assert player.playing?
      list.gesture(:key_space)
      assert player.paused?
      12.times { clock += 0.25; form.timer.call }
      report = @hub.diagnostics.report
      assert_equal 1, report.lines.grep(/result=stalled point=playback_progress reason=position_unchanged state=playing gap_ms=2000/).size
      assert_equal 1, report.lines.grep(/result=resumed point=playback_progress reason=position_changed gap_ms=6000/).size
      assert_equal 1, report.lines.grep(/point=playback_notify/).size
      assert_equal 1, calls("voice")
      refute_match(/position=|last_position=/, report)
    end
  end

  def test_failed_position_probe_does_not_report_a_freeze_or_break_playback
    clock = 0.0
    @screen.define_singleton_method(:now) { clock }
    with_thread do |form, list|
      list.gesture(:key_space)
      player.position = 1.0
      form.timer.call
      samples = 0
      failing = true
      player.define_singleton_method(:position) do
        samples += 1
        raise IOError, "private-file" if failing
        @position
      end
      20.times { clock += 0.25; form.timer.call }
      assert_equal 5, samples
      failing = false
      clock += 1.0
      form.timer.call
      assert player.playing?
      rows = @hub.diagnostics.report.lines.grep(/point=playback_progress/).reverse
      assert_equal 2, rows.size
      assert_match(/reason=position_query .*exception=IOError/, rows.first)
      assert_includes rows.last, "result=ok point=playback_progress reason=position_query retry=true"
      refute_match(/private-file|result=stalled/, rows.join)
    end
  end
end
