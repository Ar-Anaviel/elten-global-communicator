class MediaWorkflowTest < Minitest::Test
  include Communicator

  class Pipe < WhatsAppTest::Pipe
    attr_accessor :response, :reject
    attr_reader :download_timeout

    def call(data, token, **options)
      case data["op"]
      when "send_voice", "download", "send"
        @requests << transfer_copy(data)
        @download_timeout = options[:timeout] if data["op"] == "download"
        token.raise_if_cancelled!
        raise Communicator::Failure.new(reject) if reject
        if data["op"] == "download" && data["transfer"] && response&.key?("data")
          bytes = response.fetch("data").unpack1("m0")
          path = File.join(Dir.tmpdir, "egk-transfer-#{data.fetch('transfer')}", "payload")
          File.open(path, "wbx", 0o600) { |io| io.write(bytes) }
          return transfer_copy(response.except("data").merge("transfer" => data["transfer"], "size" => response.fetch("size", bytes.bytesize)))
        end
        transfer_copy(response) || { "id" => "out" }
      else super
      end
    end
  end

  def setup
    Session.token = "sim"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(%w[messenger whatsapp], false, false, newest_first: false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(FixtureAPI.new))
    @pipe = Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(@pipe, @hub.diagnostics)) { true }
    @chat = @hub.inbox.visible.find { |entry| entry.account.network == "whatsapp" }
    @view = View.new(@host)
    @screen = ThreadView.new(@hub, @view, @chat)
    alerts = @alerts = []
    @screen.define_singleton_method(:alert) { |message| alerts << message }
    @screen.define_singleton_method(:notify) { |message| alerts << message }
    @audio = opus_header
  end

  def in_thread
    Form.steps = [proc do |form|
      yield form, *form.fields.first(3)
      form.cancel_button.press
    end]
    @screen.run
  ensure
    Thread.current[:egk_test_ui] = nil
    Form.steps = []
  end

  def test_telegram_audio_keeps_preview_but_cannot_reuse_a_transcription_action
    add_preview(nil, @audio, kind: "audio")
    @hub.define_singleton_method(:transcriber) { raise "Unexpected transcription" }
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected consent prompt" }
    in_thread do |_, list, files|
      stale = files.options_menu.shortcuts.fetch("T")
      @hub.define_singleton_method(:direct_network) { |_| "telegram" }
      @view.define_singleton_method(:telegram?) { |_| true }
      [list, files].each do |control|
        menu = control.options_menu
        assert_includes menu.options.keys, "Odtwórz audio"
        refute menu.shortcuts.key?("T")
        assert_empty menu.options.keys.grep(/transkry/i)
      end
      stale.call
      refute @pipe.requests.any? { |request| request["op"] == "download" }
    end
  end

  def direct_messenger
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "direct" })
    api = FixtureAPI.new
    api.data["chats?accountIDs=id&limit=40"]["items"].first.merge!("unreadCount" => 0, "isMuted" => true)
    @source = Beeper.new(api)
    @source.define_singleton_method(:poll_supported?) { |*| false }
    page = @source.snapshot(["messenger"], 40, EltenAPI::Tasks::CancellationToken.new)
    @hub.send(:attach, Connections.new(messenger: @source), page, ["messenger"])
    @chat = page.chats.first
    @screen = ThreadView.new(@hub, @view, @chat)
    alerts = @alerts
    @screen.define_singleton_method(:alert) { |message| alerts << message }
  end

  def test_active_thread_obeys_notification_and_preview_settings
    in_thread do
      pages = @hub.history(@chat).items.dup
      incoming = proc do |id|
        pages << pages.last.with(id: id, text: "Prywatna treść", unread: true, mine: false, time: pages.last.time + 1)
        @screen.send(:update_history, Page.new(pages.dup, nil))
      end
      incoming.call("disabled")
      assert_empty @alerts
      @hub.configure(%w[messenger whatsapp], false, ["whatsapp"], previews: [])
      incoming.call("hidden")
      assert_equal ["Nowa wiadomość."], @alerts
      @hub.configure(%w[messenger whatsapp], false, ["whatsapp"], previews: NETWORKS.keys)
      incoming.call("enabled")
      assert_includes @alerts.last, "Prywatna treść"
    end
  end

  def test_active_thread_uses_non_modal_speech_and_braille_separately_from_sounds
    updates, sounds = [], []
    @screen.define_singleton_method(:notify) { |text| updates << text }
    @screen.define_singleton_method(:play_sound) { |sound| sounds << sound }
    in_thread do
      %w[none messages all].each do |mode|
        @hub.configure(%w[messenger whatsapp], false, ["whatsapp"], thread_updates: mode)
        %w[private reaction typing].each { |kind| @screen.send(:announce_update, kind, kind) }
      end
      assert_equal %w[private private reaction typing], updates
      assert_empty @alerts
      assert_equal 6, sounds.size
      EltenAPI::UI.muted = true
      @screen.send(:announce_update, "muted", "private")
      EltenAPI::UI.muted = false
      EltenWindow.active = false
      @screen.send(:announce_update, "hidden", "private")
      assert_equal 4, updates.size
      assert_equal 6, sounds.size
      EltenWindow.active = true
    end
  ensure
    EltenAPI::UI.muted = false
    EltenWindow.active = true
  end

  def test_direct_messenger_hides_unread_action_but_beeper_keeps_it
    inbox = InboxView.new(@view, @host)
    beeper = @hub.inbox.visible.find { |chat| chat.account.network == "messenger" }
    @hub.inbox.set_unread(beeper.key, 0)
    menu = TestMenu.new
    inbox.context_menu(menu, beeper.key)
    assert_includes menu.options.keys, "Oznacz jako nieprzeczytaną"
    direct_messenger
    menu = TestMenu.new
    inbox.context_menu(menu, @chat.key)
    refute_includes menu.options.keys, "Oznacz jako nieprzeczytaną"
    @hub.inbox.set_unread(@chat.key, 1)
    menu = TestMenu.new
    inbox.context_menu(menu, @chat.key)
    assert_includes menu.options.keys, "Oznacz jako przeczytaną"
    assert_match(/Wyciszona w Messengerze/, inbox.entries.fetch(@chat.key))
  end

  def test_messenger_quotes_disable_only_media_and_keep_text
    direct_messenger
    @screen.define_singleton_method(:pick_document) { |**| raise "Stale file action" }
    in_thread do |form, list, editor, voice|
      assert_kind_of EltenAPI::Controls::OpusRecordButton, voice
      menu = list.options_menu
      attach = form.fields.fetch(form.fields.index(voice) + 1)
      assert_equal "Załącz", attach.header
      assert_empty menu.options.keys.grep(/Wyślij plik|Pliki i ankiety|Wyślij kilka plików/)
      assert_includes menu.options.keys, "Kopiuj tekst wiadomości"
      menu.choose(/^Odpowiedz$/)
      submit = send_button(form)
      refute_includes form.fields, voice
      refute form.playback_menu.shortcuts.key?("R")
      refute_includes form.fields, attach
      attach.press
      assert_empty @alerts
      editor.set_text("Szkic")
      form.fields.find { |field| field.header == "Usuń cytowaną wypowiedź" }.press
      assert_equal "Szkic", editor.text
      assert_same submit, send_button(form)
      voice = form.fields.fetch(form.fields.index(editor) + 1)
      assert_kind_of EltenAPI::Controls::OpusRecordButton, voice
      assert_same submit, form.fields.fetch(form.fields.index(voice) + 1)
      assert_same attach, form.fields.fetch(form.fields.index(submit) + 1)
      assert_equal 1, form.fields.count(attach)
      editor.set_text("")
      refute_includes form.fields, submit
      assert_same attach, form.fields.fetch(form.fields.index(voice) + 1)
    end
  end

  def test_media_operations_follow_the_connected_route_and_quote
    beeper = @hub.inbox.visible.find { |chat| chat.account.network == "messenger" }
    assert_nil @hub.direct_network(beeper)
    refute @hub.document_supported?(beeper)
    Form.steps = [proc do |form|
      refute_includes form.fields.map(&:header), "Załącz"
      refute_includes form.fields.map(&:header), "Wiadomość głosowa"
      assert_includes form.fields.map(&:header), "Wyślij"
      refute form.playback_menu.shortcuts.key?("R")
      assert_empty form.fields.first.options_menu.options.keys.grep(/Wyślij plik|Pliki i ankiety|Wyślij kilka plików/)
      form.cancel_button.press
    end]
    ThreadView.new(@hub, @view, beeper).run
    assert_equal :unsupported, assert_raises(Failure) { @hub.send_voice(beeper, nil) }.reason
    assert_equal :unsupported, assert_raises(Failure) { @hub.send_document(beeper, nil) }.reason
    assert_equal "whatsapp", @hub.direct_network(@chat)
    assert @hub.document_supported?(@chat, reply_to: "m1")
    assert @hub.media_upload_supported?(@chat, reply_to: "m1")

    direct_messenger
    assert_equal "messenger", @hub.direct_network(@chat)
    assert @hub.media_upload_supported?(@chat)
    refute @hub.document_supported?(@chat, reply_to: "m1")
    assert_equal :unsupported, assert_raises(Failure) { @hub.send_voice(@chat, nil, reply_to: "m1") }.reason
    @hub.disconnect
    assert_nil @hub.direct_network(@chat)
    refute @hub.media_upload_supported?(@chat)
  end

  def test_write_guard_applies_before_validation_or_dispatch_for_text_files_and_voice
    assert @chat.writable?
    before = @pipe.requests.size
    [@chat.with(readonly: true), @chat.with(title: "")].each do |chat|
      refute chat.writable?
      assert_equal :readonly, assert_raises(Failure) { @hub.send_text(chat, "") }.reason
      assert_equal :readonly, assert_raises(Failure) { @hub.send_document(chat, nil) }.reason
      assert_equal :readonly, assert_raises(Failure) { @hub.send_voice(chat, nil) }.reason
    end
    assert_equal before, @pipe.requests.size
  end

  def test_messenger_document_and_voice_send_use_the_original_destination
    direct_messenger
    sent = []
    @source.define_singleton_method(:send_document) { |chat, doc, _, caption:| sent << [chat.key, doc.name] }
    @source.define_singleton_method(:send_voice) { |chat, note, _, reply_to:| sent << [chat.key, note.seconds, reply_to] }
    @screen.define_singleton_method(:choose_index) { |items, **| items.index("Dokumenty") }
    @screen.define_singleton_method(:pick_document) { |media_kind:| raise unless media_kind == :document; Document.new("Plik.pdf", "abc") }
    prompts = []
    @screen.define_singleton_method(:confirm) { |prompt| prompts << prompt; true }
    recording_session do |control|
      in_thread do |form, list, _, voice|
        attach = form.fields.fetch(form.fields.index(voice) + 1)
        Form.steps << AttachmentDialog.one_file
        attach.press
        assert_match(/Messenger/, prompts.first)
        refute_match(/WhatsApp/, prompts.first)
        control.clip = clip
        voice.press
        refute_includes form.fields, attach
        attach.press
        refute_includes list.options_menu.options.keys, "Odpowiedz"
        assert_equal [[@chat.key, "Plik.pdf"]], sent
        send_button(form).press
        assert_equal ["Wiadomość głosowa", "Załącz"], form.fields[2, 2].map(&:header)
        assert_same attach, form.fields[3]
        assert_equal [[@chat.key, "Plik.pdf"], [@chat.key, 2, nil]], sent
        assert_equal 1, prompts.size
      end
    end
  end

  def test_messenger_photo_and_voice_follow_selection_without_opening_a_file
    direct_messenger
    first = @hub.history(@chat).items.first
    voice = first.with(text: "", voice_seconds: 2, attachment: MediaInfo.build("voice", nil, 100, 2))
    photo = first.with(id: "m2", text: "", attachment: DownloadableMedia.build("photo", "Zdjęcie.jpg", 31, nil))
    @source.define_singleton_method(:history) { |*| Page.new([voice, photo], nil) }
    audio = clip
    @source.define_singleton_method(:voice) { |*| audio }
    @screen.define_singleton_method(:key_first_pressed?) { |key| key == :key_space }
    in_thread do |form, list, attachments, _|
      assert_equal "Załączniki", attachments.header
      assert_includes list.options_menu.options.keys, "Zapisz jako"
      list.index = 0
      list.trigger(:move)
      refute_includes form.fields.map(&:header), "Załączniki"
      refute_includes list.options_menu.options.keys, "Zapisz jako"
      list.gesture(:key_space)
      sound = @screen.instance_variable_get(:@voice)
      assert sound.playing?
      list.gesture(:key_space)
      assert sound.paused?
    end
  end

  def test_send_moves_thread_before_return_and_only_announces_success_once
    refute_equal @chat.key, @hub.inbox.visible.first.key
    in_thread do |form, list, editor, voice|
      assert_kind_of EltenAPI::Controls::OpusRecordButton, voice
      refute_includes form.fields.map(&:header), "Wyślij"
      editor.set_text("Szkic")
      submit = send_button(form)
      assert_equal [editor, voice, submit], form.fields[1, 3]
      assert_equal "Załącz", form.fields[4].header
      form.index = submit
      calls = Thread.current[:egk_test_ui] = []
      submit.press
      assert_same editor, form.fields[form.index]
      refute_includes form.fields, submit
      assert_equal ["Wiadomość głosowa", "Załącz"], form.fields[2, 2].map(&:header)
      assert_equal ["Wysłano."], @alerts
      assert_equal [:none, :none], calls.map { |c| c[:ui] }
      assert_equal 1, @pipe.requests.count { |r| r["op"] == "send" }
    end
    assert_equal @chat.key, @hub.inbox.visible.first.key
    rows = InboxView.new(@view, @host).entries
    assert_match(/Ostatnia wiadomość. Ja.*\d\d:\d\d\z/, rows.fetch(@chat.key))
    assert_equal 0, @hub.inbox.chats.fetch(@chat.key).unread
  end

  def test_rejection_does_not_move_conversation_or_clear_text
    @pipe.reject = :denied
    in_thread do |form, _, editor, voice|
      editor.set_text("Nie wysłano")
      submit = send_button(form)
      submit.press
      assert_equal "Nie wysłano", editor.text
      assert_same submit, send_button(form)
      assert_includes form.fields, voice
      refute_includes @alerts, "Wysłano."
    end
    refute_equal @chat.key, @hub.inbox.visible.first.key
    assert_equal "Nie wysłano", @hub.drafts[@chat.key]
    assert_equal 1, @hub.inbox.chats.fetch(@chat.key).unread
  end

  def send_button(form)
    buttons = form.fields.select { |field| field.header == "Wyślij" }
    assert_equal 1, buttons.size
    buttons.first
  end

  # A form can allocate a fresh recorder after a send. Keep the synthetic
  # user actions across controls, but each button owns its own recording.
  RecordingSession = Struct.new(:clip, :failure, :on_prepare, :import, :path, :button, :calls, :preparations)

  class NativeRecording < Communicator::Button
    attr_reader :source
    attr_writer :tags, :encoder_choice

    def initialize(label, file, session:, max_bitrate:, bitrate:, time_limit:)
      raise unless bitrate == 48 && max_bitrate >= bitrate && time_limit.zero?
      super(label)
      @path, @session = file, session
      @btn_record = Communicator::Button.new("Record")
      @btn_pause = Communicator::Button.new("Pause")
      @btn_stop = Communicator::Button.new("Stop")
      @form = Struct.new(:timer).new
      @bitrate, @framesize, @application, @usevbr = bitrate, 40, 2048, 1
    end

    def show = simulate(:show)
    def start_recording = simulate(:start_recording)
    def empty? = !@source

    def set_source(file, **) = @source = file

    def show_encodersettings
      @bitrate, @framesize, @application, @usevbr = @encoder_choice if @encoder_choice
    end

    def get_tags(default)
      raise "Unexpected metadata lookup" if default
      @session.preparations << true
      raise @session.failure if @session.failure
      @session.on_prepare&.call
      @tags
    end

    private

    # Neither action accesses a device. Ready and Escape both return from
    # show without asking the control to prepare or transmit a recording.
    def simulate(action)
      @session.calls << action
      @session.button = self
      @session.path = @path
      selected = @session.clip && (@session.import || @path)
      if action == :start_recording
        @recorder = Struct.new(:paused).new(false)
        @btn_record.trigger(:press)
        @recorder = nil
        @source = selected
      elsif selected != @source
        set_source(selected)
      end
      File.binwrite(@path, @session.clip) if @source && !@session.import
      nil
    end
  end

  def recording_session
    Dir.mktmpdir do |dir|
      session = RecordingSession.new(calls: [], preparations: [])
      @host.define_singleton_method(:cache_path) { |name| File.join(dir, name) }
      factory = Class.new(NativeRecording) do
        define_method(:initialize) do |label, file, **options|
          super(label, file, session: session, **options)
        end
      end
      original = EltenAPI::Controls.send(:remove_const, :OpusRecordButton)
      begin
        EltenAPI::Controls.const_set(:OpusRecordButton, factory)
        yield session
        assert_empty Dir.children(dir)
      ensure
        EltenAPI::Controls.send(:remove_const, :OpusRecordButton)
        EltenAPI::Controls.const_set(:OpusRecordButton, original)
      end
    end
  end

  def test_recording_presence_tracks_the_microphone_only_and_stops_on_abnormal_exit
    @hub.configure(%w[messenger whatsapp], false, false, wa_typing: true)
    clock = 0.0
    @screen.define_singleton_method(:now) { clock }
    recording_session do
      in_thread do |_form, _list, _editor, voice|
        signals = proc { @pipe.requests.select { |r| r["op"] == "recording" }.map { |r| r["value"] } }
        voice.press
        assert_empty signals.call
        voice.define_singleton_method(:show) do
          @form.timer.call
          @recorder = Struct.new(:paused).new(false)
          @btn_record.press
          @form.timer.call
          clock += 4
          @form.timer.call
          @recorder.paused = true
          @btn_pause.press
          clock += 5
          @form.timer.call
          @recorder.paused = false
          @btn_pause.press
          @recorder = nil
          @btn_stop.press
          @form.timer.call
        end
        voice.press
        assert_equal [true, true, false, true, false], signals.call
        voice.define_singleton_method(:show) do
          @recorder = Struct.new(:paused).new(false)
          @btn_record.press
          raise IOError
        end
        voice.press
        assert_equal [true, true, false, true, false, true, false], signals.call
        refute @pipe.requests.any? { |request| request["op"] == "typing" }
      end
    end
  end

  def test_import_and_review_do_not_announce_recording
    @hub.configure(%w[messenger whatsapp], false, false, wa_typing: true)
    @screen.define_singleton_method(:confirm) { |_| true }
    Dir.mktmpdir do |dir|
      recording_session do |session|
        session.clip = clip
        session.import = File.join(dir, "track.ogg")
        File.binwrite(session.import, session.clip)
        in_thread do |_form, _list, _editor, voice|
          voice.press
          voice.press
          assert_equal [:show, :show], session.calls
          refute @pipe.requests.any? { |request| %w[typing recording].include?(request["op"]) }
        end
      end
    end
  end

  def test_restart_removes_orphaned_voice_drafts_only
    Dir.mktmpdir do |dir|
      @host.define_singleton_method(:cache_path) { |name| File.join(dir, name) }
      active = @hub.recording_path
      recorder = VoiceRecorder.new(active)
      crashed = @hub.recording_path
      Dir.mkdir(File.dirname(crashed), 0o700)
      File.binwrite(crashed, clip)
      File.binwrite(crashed + "_edtags.opus", clip)
      File.binwrite(crashed + ".lock", VoiceRecorder::LOCK_MARK)
      abandoned, recent, old, unrelated = Array.new(4) { File.join(dir, "voice-#{SecureRandom.hex(16)}.opus") }
      begin
        File.binwrite(active, clip)
        File.binwrite(abandoned + ".lock", VoiceRecorder::LOCK_MARK)
        File.binwrite(abandoned, clip)
        File.binwrite(abandoned + "_edtags.opus", clip)
        File.binwrite(recent, clip)
        File.binwrite(old, clip)
        File.binwrite(unrelated, "Different content")
        previous = Time.now - 172_800
        File.utime(previous, previous, active, old, unrelated)
        other = File.join(dir, "voice-example.opus")
        File.binwrite(other, clip)
        Hub.new(@host)
        refute Dir.exist?(File.dirname(crashed))
        assert Dir.exist?(File.dirname(active))
        [active, active + ".lock", recent, unrelated, other].each { |file| assert File.file?(file), file }
        [abandoned, abandoned + "_edtags.opus", abandoned + ".lock", old].each { |file| refute File.exist?(file), file }
      ensure
        recorder.close
      end
      refute File.exist?(active)
      refute File.exist?(active + ".lock")
    end
  end

  def test_voice_button_cancel_then_send_reply_once_without_an_extra_confirmation
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected voice confirmation" }
    recording_session do |control|
      in_thread do |form, list, editor, voice|
        list.options_menu.choose(/^Odpowiedz$/)
        assert_kind_of NativeRecording, voice
        assert_equal "Wiadomość głosowa", voice.header
        attach = form.fields.fetch(form.fields.index(voice) + 1)
        assert_equal "Załącz", attach.header
        form.index = voice
        form.enter
        refute voice.pressed?, "OpusRecordButton must not open the recorder a second time"
        assert_equal [:show], control.calls
        assert_same editor, form.fields[1]
        assert_same voice, form.fields[2]
        refute_includes form.fields.map(&:header), "Wyślij"
        control.clip = clip
        form.enter
        refute voice.pressed?
        assert_equal [:show, :show], control.calls
        submit = send_button(form)
        assert_same submit, form.fields.fetch(form.fields.index(voice) + 1)
        refute_includes form.fields, editor
        refute_includes form.fields, attach
        assert_empty form.fields.map(&:header) & ["Edytuj nagranie", "Usuń nagranie"]
        assert_same voice, form.fields[form.index]
        assert_empty control.preparations
        assert_empty @alerts
        assert File.file?(control.path)
        unless File::ALT_SEPARATOR
          assert_equal 0o700, File.stat(File.dirname(control.path)).mode & 0o777
          assert_equal 0o600, File.stat(control.path).mode & 0o777
        end
        assert_empty @pipe.requests.select { |r| r["op"] == "send_voice" }
        assert_match(/Odpowiadasz/, list.options.first)
        control.on_prepare = proc do
          control.on_prepare = nil
          submit.press
        end
        form.index = submit
        form.enter
        assert_equal [true], control.preparations
        refute File.exist?(control.path)
        assert_same editor, form.fields[form.index]
        fresh = form.fields.fetch(form.fields.index(editor) + 1)
        assert_kind_of NativeRecording, fresh
        refute_same voice, fresh
        refute_equal control.path, fresh.draft_path
        assert fresh.empty?
        refute_includes form.fields, submit
        assert_same attach, form.fields.fetch(form.fields.index(fresh) + 1)
        assert_equal 1, form.fields.count(attach)
        voice.press
        submit.press
        assert_equal [:show, :show], control.calls
        refute_match(/Odpowiadasz/, list.options.first)
        assert_equal ["Wysłano."], @alerts
      end
      sent = @pipe.requests.select { |r| r["op"] == "send_voice" }
      assert_equal 1, sent.size
      assert_equal [@chat.id, "m1", 2], sent.first.values_at("chat", "reply_to", "seconds")
      refute sent.first.key?("media_kind")
      assert_equal control.clip, sent.first["data"].unpack1("m0")
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_includes report, "result=cancelled action=voice_record surface=composer trigger=button"
      refute_includes report, "result=ok action=message_send surface=composer trigger=button"
      assert_includes report, "result=ok action=voice_send surface=composer trigger=button retry=false"
      assert_includes report, "result=cancelled point=recording_draft has_draft=false"
      assert_includes report, "result=ready point=recording_draft has_draft=true"
      assert_includes report, "result=ok point=recording_capture elapsed_ms="
      assert_includes report, "result=start point=recording_send size_bucket=small"
      assert_match(/point=recording_send .*kind=voice/, report)
      assert_includes report, "result=ok point=recording_cleanup"
      refute_includes report, sent.first["data"]
      refute_includes report, control.path
      assert @hub.diagnostics.entries.any? { |event| event.stage == :send_voice && event.result == :ok }
    end
  end

  def test_media_rejection_keeps_the_four_second_draft_and_session_until_explicit_retry
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected voice confirmation" }
    recording_session do |control|
      control.clip = clip(4 * 48_000)
      in_thread do |form, _, editor, voice|
        voice.press
        submit = send_button(form)
        @pipe.reject = :media_host
        submit.press
        assert @hub.whatsapp?
        assert File.file?(control.path)
        assert_equal "Wyślij", submit.header
        assert_equal :send_voice, @hub.diagnostics.entries.last.stage
        assert_equal :media_host, @hub.diagnostics.entries.last.result
        assert_match(/adres serwera plików/, @alerts.last)
        assert_equal [4], @pipe.requests.filter_map { |r| r["seconds"] if r["op"] == "send_voice" }
        @pipe.reject = nil
        submit.press
        assert_same editor, form.fields[form.index]
        refute File.exist?(control.path)
        assert_equal "Wysłano.", @alerts.last
        assert_equal 2, @pipe.requests.count { |r| r["op"] == "send_voice" }
      end
    end
  end

  def test_unconfirmed_recording_preserves_the_draft_and_protects_the_retry
    questions = []
    @screen.define_singleton_method(:confirm) { |text| questions << text; questions.size == 2 }
    recording_session do |control|
      control.clip = clip
      in_thread do |form, _, editor, voice|
        voice.press
        submit = send_button(form)
        tasks = Thread.current[:egk_test_ui] = []
        @pipe.reject = :uncertain
        submit.press
        upload = tasks.find { |task| task[:title].include?("Wysyłanie nagrania") }
        assert_equal [:automatic, 2, 55], upload.values_at(:ui, :show_after, :timeout)
        assert_match(/Ponów/, submit.header)
        assert_empty questions
        @pipe.reject = nil
        submit.press
        assert_match(/ryzyka duplikatu/, questions.first)
        assert File.file?(control.path)
        assert_equal 1, @pipe.requests.count { |row| row["op"] == "send_voice" }
        submit.press
        assert_equal 2, @pipe.requests.count { |row| row["op"] == "send_voice" }
        assert_same editor, form.fields[form.index]
        refute File.exist?(control.path)
        report = @hub.diagnostics.report(network: "whatsapp")
        assert_includes report, "result=uncertain action=voice_send surface=composer trigger=button retry=false"
        assert_includes report, "result=declined action=voice_send surface=composer trigger=button retry=true"
        assert_includes report, "result=ok action=voice_send surface=composer trigger=button retry=true"
      end
    end
  end

  def test_cancel_during_upload_is_uncertain_and_only_native_deletion_removes_the_draft
    @screen.define_singleton_method(:confirm) { |_| raise "Unexpected second confirmation" }
    recording_session do |control|
      control.clip = clip
      in_thread do |form, _, editor, voice|
        voice.press
        submit = send_button(form)
        @hub.thread_source(@chat.key).define_singleton_method(:send_voice) do |*, **|
          raise EltenAPI::Tasks::Cancelled
        end
        submit.press
        assert_match(/potwierdzić wyniku/, @alerts.last)
        assert_match(/Ponów/, submit.header)
        voice.press
        assert File.file?(control.path)
        assert_match(/Ponów/, submit.header)
        control.clip = nil
        voice.press
        refute File.exist?(control.path)
        assert_same editor, form.fields[form.index]
        refute_includes form.fields, submit
      end
    end
  end

  def lose_connection(control, accept: true, retained: true, before_prompt: nil, &during_prompt)
    control.clip = clip
    prompts = 0
    @screen.define_singleton_method(:confirm) do |text|
      next false unless text.start_with?("Utracono połączenie")
      prompts += 1
      during_prompt&.call
      accept
    end
    in_thread do |form, _, _, voice|
      voice.press
      @pipe.reject = :offline
      send_button(form).press
      before_prompt&.call
      form.timer.call
    end
    assert_equal 1, prompts
    assert_equal retained, File.file?(control.path)
  end

  def reconnect_whatsapp(account: @pipe.account, summary: nil)
    @pipe = Pipe.new
    @pipe.account = account
    @pipe.summary = summary
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
  end

  def test_retained_recording_survives_recovery_before_the_form_timer
    recording_session do |control|
      lose_connection(control, before_prompt: -> { reconnect_whatsapp })
      @hub.active = @chat.key
      recorder, = @hub.take_voice_draft(@chat)
      assert_same control.button, recorder.control
      assert recorder.unconfirmed
      refute @pipe.requests.any? { |request| request["op"] == "send_voice" }
      recorder.close
    end
  end

  def test_declining_recording_retention_still_discards_after_recovery
    recording_session do |control|
      lose_connection(control, accept: false, retained: false) { reconnect_whatsapp }
      @hub.active = @chat.key
      assert_nil @hub.take_voice_draft(@chat)
      refute @alerts.any? { |text| text.include?("zachować szkicu") }
    end
  end

  %i[session account group title route].each do |change|
    define_method(:"test_recording_retention_warns_if_#{change}_changes_during_consent") do
      recording_session do |control|
        lose_connection(control, retained: false) do
          case change
          when :session then Session.token = "new session"
          when :account then reconnect_whatsapp(account: "other-account")
          when :group then reconnect_whatsapp(summary: { "group" => true })
          when :title then reconnect_whatsapp(summary: { "title" => "Inna rozmowa" })
          when :route then @hub.configure(%w[messenger whatsapp], false, false, routes: { "messenger" => "beeper", "whatsapp" => "beeper" })
          end
        end
        assert_equal 1, @alerts.count { |text| text.include?("zachować szkicu") }
        @hub.active = @chat.key
        assert_nil @hub.take_voice_draft(@chat)
      end
    end
  end

  def test_retained_recording_is_bound_to_the_same_conversation_and_never_resent_automatically
    recording_session do |control|
      lose_connection(control)
      @pipe = Pipe.new
      @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
      other = @chat.with(id: "different")
      @hub.active = other.key
      assert_nil @hub.take_voice_draft(other)
      assert_nil @hub.take_voice_draft(@chat)
      @screen = ThreadView.new(@hub, @view, @chat)
      @screen.define_singleton_method(:confirm) { |_| true }
      in_thread do |form, _, review, submit|
        assert_same control.button, review
        assert_equal "Wiadomość głosowa", review.header
        assert_same review, form.fields[form.index]
        assert_match(/Ponów/, submit.header)
        refute_includes form.fields.map(&:header), "Załącz"
        refute @pipe.requests.any? { |request| request["op"] == "send_voice" }
      end
      refute File.exist?(control.path)
    end
  end

  def test_retained_recording_is_removed_on_elten_account_change
    recording_session do |control|
      lose_connection(control)
      Session.token = "new session"
      @hub.check_session
      refute File.exist?(control.path)
      assert_nil @hub.take_voice_draft(@chat)
    end
  end

  def test_retained_recording_is_removed_if_a_different_whatsapp_account_connects
    recording_session do |control|
      lose_connection(control)
      @pipe = Pipe.new
      @pipe.account = "other-account"
      @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
      refute File.exist?(control.path)
      @hub.active = @chat.key
      assert_nil @hub.take_voice_draft(@chat)
    end
  end

  def test_only_direct_messenger_returns_the_confirmation_id_for_show_sent
    seen = []
    @screen.define_singleton_method(:show_sent) { |id| seen << id }
    recording_session do |control|
      control.clip = clip
      in_thread do |form, _, _, voice|
        voice.press
        send_button(form).press
      end
    end
    assert_equal [nil], seen
    direct_messenger
    @screen.define_singleton_method(:show_sent) { |id| seen << id }
    @source.define_singleton_method(:send_voice) { |*, **| "confirmed-voice" }
    recording_session do |control|
      control.clip = clip
      in_thread do |form, _, _, voice|
        voice.press
        send_button(form).press
      end
    end
    assert_equal [nil, "confirmed-voice"], seen
  end

  def test_replacing_the_approved_clip_rejects_even_a_well_formed_shorter_file
    @screen.define_singleton_method(:confirm) { |_| true }
    recording_session do |control|
      control.clip = clip(30 * 48_000)
      in_thread do |form, _, _, voice|
        voice.press
        File.binwrite(control.path, clip(10 * 48_000))
        File.utime(Time.now - 10, Time.now - 10, control.path)
        send_button(form).press
        assert_equal :recording_read, @hub.diagnostics.entries.last.result
        refute @pipe.requests.any? { |r| r["op"] == "send_voice" }
      end
    end
  end

  def test_recording_does_not_change_its_reply_target_during_preparation
    recording_session do |session|
      session.clip = clip
      in_thread do |form, list, _, voice|
        list.options_menu.choose(/^Odpowiedz$/)
        voice.press
        session.on_prepare = proc { @screen.send(:set_reply_target, nil) }
        send_button(form).press
        refute @pipe.requests.any? { |r| r["op"] == "send_voice" }
        assert File.file?(session.path)
        session.on_prepare = nil
        send_button(form).press
        sent = @pipe.requests.select { |r| r["op"] == "send_voice" }
        assert_equal 1, sent.size
        refute sent.first.key?("reply_to")
      end
    end
  end

  def test_recording_cannot_cross_sessions
    @screen.define_singleton_method(:confirm) { |prompt| prompt.start_with?("Usunąć niewysłane") }
    recording_session do |control|
      control.clip = clip
      control.on_prepare = proc { Session.token = "other" }
      in_thread do |form, _, _, voice|
        voice.press
        send_button(form).press
      end
      assert_equal [true], control.preparations
      assert_empty @pipe.requests.select { |r| r["op"] == "send_voice" }
    end
  end

  def test_recording_cannot_cross_threads_during_preparation
    @screen.define_singleton_method(:confirm) { |prompt| prompt.start_with?("Usunąć niewysłane") }
    recording_session do |control|
      control.clip = clip
      other = @hub.inbox.visible.find { |chat| chat.key != @chat.key }
      control.on_prepare = proc { @hub.active = other.key }
      in_thread do |form, _, _, voice|
        voice.press
        send_button(form).press
      end
      assert_equal other.key, @hub.active
      assert_equal [true], control.preparations
      assert_empty @pipe.requests.select { |r| r["op"] == "send_voice" }
    end
  end

  def test_empty_audio_only_reports_on_send_and_can_be_replaced_or_deleted
    recording_session do |control|
      control.clip = clip(0)
      in_thread do |form, list, editor, voice|
        voice.press
        assert_empty @alerts
        assert_empty control.preparations
        send_button(form).press
        assert_equal [_("Nagranie jest puste. Nagraj wiadomość ponownie.")], @alerts
        assert_equal :recording_empty, @hub.diagnostics.entries.last.result
        list.options_menu.choose(/^Odpowiedz$/)
        assert_same voice, form.fields[form.index]
        control.clip = clip
        form.enter
        assert_equal control.clip, File.binread(control.path)
        control.clip = nil
        form.enter
        assert_same editor, form.fields[form.index]
        assert_match(/Odpowiadasz/, list.options.first)
        refute File.exist?(control.path)
      end
      refute @pipe.requests.any? { |r| r["op"] == "send_voice" }
    end
  end

  def test_escape_with_unsent_recording_allows_staying_or_discarding
    answers = [false, true]
    @screen.define_singleton_method(:confirm) { |_| answers.shift }
    recording_session do |control|
      control.clip = clip
      in_thread do |form, _, _, voice|
        voice.press
        submit = send_button(form)
        form.cancel_button.press
        assert File.file?(control.path)
        assert_equal "Wyślij", submit.header
        assert_empty control.preparations
      end
      assert_empty answers
      assert_empty @alerts
    end
  end

  def test_hide_shortcut_is_scoped_to_the_message_list_and_preserves_a_text_draft
    commands = []
    @view.define_singleton_method(:chat_action) { |command, **| commands << command; true }
    Form.steps = [proc do |form|
      list, editor = form.fields
      menu = list.options_menu
      assert_same menu.options.fetch("Ukryj rozmowę w EGK"), menu.shortcuts.fetch("h")
      assert_includes list.instance_variable_get(:@tips), Communicator.hide_chat_tip
      editor.set_text("Szkic")
      form.index = editor
      refute form.playback_menu.shortcuts.key?("h")
      menu.shortcuts.fetch("h").call
      assert_empty commands
      form.index = list
      list.options_menu.shortcuts.fetch("h").call
    end]
    @screen.run
    assert_equal [ChatCommand.new(:remove, @chat, @hub.generation)], commands
    assert_equal "Szkic", @hub.drafts[@chat.key]
  end

  def test_hide_shortcut_does_not_discard_an_unsent_recording
    @view.define_singleton_method(:chat_action) { |_| raise "Unexpected chat action" }
    @screen.define_singleton_method(:confirm) { |prompt| prompt.start_with?("Usunąć niewysłane") }
    recording_session do |control|
      control.clip = clip
      in_thread do |form, list, _, voice|
        hide = list.options_menu.shortcuts.fetch("h")
        voice.press
        submit = send_button(form)
        form.index = list
        hide.call
        assert_match(/niewysłane nagranie/, @alerts.last)
        assert File.file?(control.path)
        assert_equal "Wyślij", submit.header
        refute @hub.inbox.hidden?(@chat.key)
      end
    end
  end

  def test_preparation_failure_preserves_draft_without_private_exception_text
    @screen.define_singleton_method(:confirm) { |_| true }
    recording_session do |control|
      control.clip = clip
      control.failure = IOError.new("sensitive exception")
      in_thread do |form, _, editor, voice|
        voice.press
        submit = send_button(form)
        submit.press
        assert_equal :recording_read, @hub.diagnostics.entries.last.result
        assert File.file?(control.path)
        control.failure = RuntimeError.new("sensitive exception")
        submit.press
        assert_equal :recording_encode, @hub.diagnostics.entries.last.result
        assert_match(/result=recording_read point=recording_prepare substep=metadata .*exception=IOError .*get_tags/, @hub.diagnostics.report)
        assert_match(/result=recording_encode point=recording_prepare substep=metadata .*exception=RuntimeError .*get_tags/, @hub.diagnostics.report)
        refute_includes @hub.diagnostics.report, "sensitive"
        refute_includes @hub.diagnostics.report, control.path
        refute_includes @alerts.join, "sensitive"
        refute @pipe.requests.any? { |r| r["op"] == "send_voice" }
        control.clip = nil
        voice.press
        assert_same editor, form.fields.fetch(form.index)
        refute_includes form.fields, submit
        assert_equal "Wiadomość głosowa", form.fields[2].header
      end
    end
  end

  def test_whatsapp_clip_uses_actual_sample_count_including_pre_skip
    assert_equal 1, VoiceNote.from_recording(clip(1)).seconds
    assert_equal 1, VoiceNote.from_recording(clip(48_000)).seconds
    assert_equal 2, VoiceNote.from_recording(clip(48_001)).seconds
    assert_equal 900, VoiceNote.from_recording(clip(900 * 48_000)).seconds
    assert_equal 901, VoiceNote.from_recording(clip(900 * 48_000 + 1)).seconds
    assert_equal 900, VoiceNote.from_recording(clip(900 * 48_000 + 1), kind: :audio).seconds
    assert_equal MediaInfo::MAX_SECONDS, VoiceNote.from_recording(clip(MediaInfo::MAX_SECONDS * 48_000)).seconds
    { recording_empty: [nil, "", opus_header, clip(0)], recording_format: ["xyz", clip.chop, clip + "xxx",
      "A" * (Document::MAX_BYTES + 1), clip(MediaInfo::MAX_SECONDS * 48_000 + 1)] }.each do |reason, inputs|
      inputs.each do |data|
        assert_equal reason, assert_raises(Failure) { VoiceNote.from_recording(data) }.reason
      end
    end
  end

  def add_attachments
    row = { "id" => "m1", "sender" => "Jan", "time" => 1720000000, "mine" => false }
    @pipe.messages = [row, row.merge("id" => "m2", "time" => 1720000020, "attachment" => true,
      "downloadable" => true, "media" => { "kind" => "document", "name" => "Łódź.pdf", "bytes" => 4 })]
    @pipe.response = { "id" => "m2", "name" => "Łódź.pdf", "data" => ["a\0bc"].pack("m0") }
  end

  def test_attachment_follows_selected_message_no_download_on_focus_or_cancel
    add_attachments
    Dir.mktmpdir do |directory|
      choices = [nil, directory, directory]
      @screen.define_singleton_method(:attachment_directory) { choices.shift }
      in_thread do |form, list, files, editor|
        assert_equal "Załączniki", files.header
        assert_match(/Łódź.pdf/, files.options.first)
        editor.set_text("Zostaw szkic")
        files.trigger(:select)
        list.index = 0
        list.trigger(:move)
        assert_same editor, form.fields[1]
        files.trigger(:select)
        assert_equal ["Załącznik zmienił się lub jest niedostępny."], @alerts
        refute @pipe.requests.any? { |request| request["op"] == "download" }
        list.index = 1
        list.trigger(:move)
        assert_same editor, form.fields[2]
        2.times { form.fields[1].trigger(:select) }
        assert_equal "Zostaw szkic", editor.text
      end
      assert_equal ["Łódź (1).pdf", "Łódź.pdf"].sort, Dir.children(directory).sort
      assert_equal "a\0bc".b, File.binread(File.join(directory, "Łódź.pdf"))
      assert_equal 2, @pipe.requests.count { |request| request["op"] == "download" }
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_includes report, "result=cancelled point=media_folder"
      assert_includes report, "result=message_changed action=attachment_save surface=attachments trigger=enter"
      assert_equal 2, report.lines.grep(/result=ok action=attachment_save surface=attachments trigger=enter rename=false/).size
      assert_includes report, "result=ok point=media_download storage=memory size_bucket=small"
      [directory, "Łódź", "Zostaw szkic"].each { |value| refute_includes report, value }
    end
  end

  def test_attachment_stays_between_open_text_and_draft_without_a_download
    add_attachments
    in_thread do |form, list, files, editor|
      list.trigger(:select)
      assert_includes form.fields.first.text, "Łódź.pdf"
      assert_same files, form.fields[1]
      assert_same editor, form.fields[2]
      assert_equal ["Wiadomość głosowa", "Załącz"], form.fields[3, 2].map(&:header)
      form.index = files
      form.cancel_button.press
      assert_same list, form.fields.fetch(form.index)
      assert_same files, form.fields[1]
      refute @pipe.requests.any? { |request| request["op"] == "download" }
    end
  end

  def test_audio_preview_start_failure_closes_and_reports_once
    add_preview("Preview.ogg", @audio, kind: "audio")
    clock = 0.0
    @screen.define_singleton_method(:now) { clock }
    in_thread do |_, _, files, _|
      failed = nil
      Form.steps << proc do |preview|
        failed = preview.fields.first
        failed.define_singleton_method(:status) { :stopped }
        failed.define_singleton_method(:playing?) { false }
        clock += 1.25
        2.times { preview.timer.call }
      end
      files.options_menu.choose(/^Odtwórz audio$/)
      assert failed.closed
      assert_equal ["Nie można odtworzyć tego pliku."], @alerts
      assert_includes @hub.diagnostics.report, "result=audio point=playback_end"
    end
  end

  def test_attachment_audio_trace_confirms_playback_once_then_reports_focus_loss
    add_preview("Prywatna-melodia.ogg", @audio, kind: "audio")
    in_thread do |_, _, files, _|
      Form.steps << proc do |preview|
        sound = preview.fields.first
        sound.position = 1
        3.times { preview.timer.call }
        EltenWindow.active = false
        3.times { preview.timer.call }
        assert sound.paused?
        EltenWindow.active = true
        preview.cancel_button.press
      end
      files.options_menu.choose(/^Odtwórz audio$/)
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_equal 1, report.lines.grep(/result=ok point=playback_check state=playing/).size
      assert_equal 1, report.lines.grep(/result=focus_lost point=playback_end/).size
      assert_includes report, "result=focus_lost action=attachment_preview surface=attachments trigger=menu kind=audio"
      refute_includes report, "Prywatna-melodia"
      refute_includes report, [@audio].pack("m0")
    end
  ensure
    EltenWindow.active = true
  end

  def test_attachment_preview_releases_the_file_even_if_player_close_fails
    add_preview("Audio.ogg", @audio, kind: "audio")
    closed = []
    file = Class.new(DownloadedFile) do
      define_method(:close) do
        closed << :file
        super()
      end
    end.new("Audio.ogg", @audio)
    @hub.define_singleton_method(:download) { |_, _, **| file }
    in_thread do |_, _, files, _|
      Form.steps << proc do |preview|
        preview.fields.first.define_singleton_method(:close) do
          closed << :player
          raise IOError, "private path"
        end
        preview.cancel_button.press
      end
      assert_raises(IOError) { files.options_menu.choose(/^Odtwórz audio$/) }
      assert_equal [:player, :file], closed
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_includes report, "point=playback_control audio_stage=close"
      refute_includes report, "private path"
    end
  end

  def test_save_as_from_either_menu_preserves_file_type_draft_and_existing_files
    add_attachments
    Dir.mktmpdir do |directory|
      replies = [nil, "List", "List.PDF"]
      defaults = []
      @screen.define_singleton_method(:attachment_directory) { directory }
      @screen.define_singleton_method(:input_text) do |_, text:, **|
        defaults << text
        replies.shift
      end
      in_thread do |form, list, files, editor|
        editor.set_text("Szkic")
        list.options_menu.choose(/^Zapisz jako$/)
        refute @pipe.requests.any? { |r| r["op"] == "download" }
        list.options_menu.choose(/^Zapisz jako$/)
        assert_equal "a\0bc".b, File.binread(File.join(directory, "List.pdf"))
        @pipe.response["data"] = ["abcd"].pack("m0")
        files.options_menu.choose(/^Zapisz jako$/)
        assert_equal "a\0bc".b, File.binread(File.join(directory, "List.pdf"))
        assert_equal "abcd", File.binread(File.join(directory, "List (1).PDF"))
        assert_equal ["Łódź.pdf"] * 3, defaults
        assert_equal "Szkic", editor.text
        assert_equal 1, list.index
        report = @hub.diagnostics.report(network: "whatsapp")
        assert_includes report, "result=cancelled point=media_name"
        assert_includes report, "result=ok action=attachment_save surface=messages trigger=menu rename=true"
        assert_includes report, "result=ok action=attachment_save surface=attachments trigger=menu rename=true"
        refute_includes report, "List.pdf"
        assert_equal 2, @pipe.requests.count { |r| r["op"] == "download" }
      end
    end
  end

  def test_save_as_photo_without_a_filename_and_stale_menu
    add_attachments
    @pipe.messages.last["media"] = { "kind" => "photo", "bytes" => 4 }
    @pipe.response["name"] = "attachment.jpg"
    Dir.mktmpdir do |directory|
      @screen.define_singleton_method(:attachment_directory) { directory }
      @screen.define_singleton_method(:input_text) { |_, text:, **| text }
      in_thread do |_, list, files, _|
        menu = list.options_menu
        menu.choose(/^Zapisz jako$/)
        assert_equal ["Zdjęcie.jpg"], Dir.children(directory)
        file_menu = files.options_menu
        list.index = 0
        list.trigger(:move)
        refute_includes list.options_menu.options.keys, "Zapisz jako"
        menu.choose(/^Zapisz jako$/)
        file_menu.choose(/^Zapisz jako$/)
        refute_includes files.options_menu.options.keys, "Zapisz jako"
        assert_equal 1, @pipe.requests.count { |r| r["op"] == "download" }
      end
    end
  end

  def test_unavailable_file_is_described_under_tab_but_unavailable_voice_is_not
    add_attachments
    row = @pipe.messages.last
    row["downloadable"] = false
    row["media"]["bytes"] = Document::MAX_BYTES + 1
    @pipe.messages.first.merge!("attachment" => true, "media" => { "kind" => "voice", "seconds" => 9 })
    in_thread do |form, list, files, editor|
      assert_equal "Załączniki", files.header
      assert_match(/Pobieranie tego załącznika jest niedostępne/, files.options.first)
      refute_includes list.options_menu.options.keys, "Zapisz jako"
      files.trigger(:select)
      assert_match(/Pobieranie tego załącznika jest niedostępne/, @alerts.last)
      list.index = 0
      list.trigger(:move)
      assert_same editor, form.fields[1]
      refute_includes list.options_menu.options.keys, "Zapisz jako"
      refute @pipe.requests.any? { |r| r["op"] == "download" }
    end
  end

  def test_save_as_never_changes_type_or_accepts_a_path
    file = DownloadedFile.new("a.jpg", "data")
    ["../path", "dir\\name", "a.txt", "a.exe", "CON", "a\0.jpg", "x:stream", ".", "..", ".jpg"].each do |bad|
      assert_nil file.renamed(bad), bad.inspect
    end
    assert_equal "Łódź.jpg", file.renamed("Łódź").name
    assert_equal "a.jpg", file.name
  end

  def test_timed_out_photo_does_not_disconnect_or_save_and_can_be_retried
    add_attachments
    @pipe.messages.last["media"] = { "kind" => "photo", "bytes" => 4 }
    @pipe.response["name"] = "attachment.jpg"
    Dir.mktmpdir do |directory|
      @screen.define_singleton_method(:attachment_directory) { directory }
      in_thread do |_, _, files, _|
        [:timeout, :media_missing, :media_response, :media_network, :media_phone, :media_request, :media_mismatch].each do |reason|
          @pipe.reject = reason
          files.trigger(:select)
          assert @hub.whatsapp?
          assert_equal 50, @pipe.download_timeout
          assert_equal :download, @hub.diagnostics.entries.last.stage
          assert_equal reason, @hub.diagnostics.entries.last.result
          assert_empty Dir.children(directory)
        end
        assert_match(/czas pobierania załącznika/, @alerts.first)
        @pipe.reject = nil
        files.trigger(:select)
        assert_equal [:download, :download, :save_attachment, :save_attachment], @hub.diagnostics.entries.last(4).map(&:stage)
        assert_equal :ok, @hub.diagnostics.entries.last.result
        assert_equal ["attachment.jpg"], Dir.children(directory)
        refute_includes @hub.diagnostics.report, directory
        refute_includes @hub.diagnostics.report, "attachment.jpg"
      end
    end
  end

  def test_wrong_attachment_is_never_written
    add_attachments
    Dir.mktmpdir do |directory|
      @screen.define_singleton_method(:attachment_directory) { directory }
      in_thread do |_, _, files, _|
        template = @pipe.response
        [{ "id" => "other" }, { "name" => "../x.pdf" }, { "name" => "test.exe" },
          { "name" => "NUL .txt" }, { "data" => "invalid" }, { "data" => ["abc"].pack("m0") }].each do |change|
          @pipe.response = template.merge(change)
          files.trigger(:select)
        end
        assert_empty Dir.children(directory)
      end
    end
  end

  def test_large_attachment_save_runs_as_a_task_and_removes_only_its_partial_copy_on_cancel
    transfer = AttachmentTransfer.new
    size = 7 * 1024 * 1024 + 19
    transfer.write do |io|
      io.write("start")
      io.seek(size - 3)
      io.write("end")
    end
    file = transfer.downloaded("Raport.pdf", size)
    Dir.mktmpdir do |dir|
      existing = File.join(dir, file.name)
      File.binwrite(existing, "original")
      token = EltenAPI::Tasks::CancellationToken.new
      events = []
      progress = Object.new
      progress.define_singleton_method(:update) do |value, total:|
        events << [value, total]
        token.cancel if events.size == 2
      end
      assert_raises(EltenAPI::Tasks::Cancelled) { file.save_in(dir, token: token, progress: progress) }
      assert_equal [[AttachmentTransfer::CHUNK, size], [2 * AttachmentTransfer::CHUNK, size]], events
      assert_equal [file.name], Dir.children(dir)
      assert_equal "original", File.binread(existing)
      add_attachments
      @pipe.messages.last["media"].merge!("name" => file.name, "bytes" => file.size)
      @hub.define_singleton_method(:download) { |_, _, **| file }
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |_, _, files, _|
        ui = Thread.current[:egk_test_ui] = []
        files.trigger(:select)
        assert ui.any? { |event| event[:title].include?("Zapisywanie załącznika") }
        copy = File.join(dir, "Raport (1).pdf")
        assert_equal size, File.size(copy)
        assert_equal "start", File.binread(copy, 5)
        assert_equal "end", File.binread(copy, 3, size - 3)
        assert_equal "original", File.binread(existing)
        refute transfer.valid?
        report = @hub.diagnostics.report(network: "whatsapp")
        worker = report.lines.find { |line| line.include?("result=start point=task_worker storage=disk") }
        refute_nil worker
        trace = worker[/ trace=([a-f0-9]+-\d+)/, 1]
        refute_nil trace
        assert report.lines.any? { |line| line.include?("action=attachment_save") && line.include?(" trace=#{trace} ") }
        refute_includes report, dir
        refute_includes report, file.name
      end
    end
  ensure
    transfer&.close
  end

  def test_download_refuses_a_replaced_destination_directory
    add_attachments
    Dir.mktmpdir do |root|
      dir = File.join(root, "first")
      moved = File.join(root, "second")
      Dir.mkdir(dir)
      @screen.define_singleton_method(:attachment_directory) { dir }
      @hub.define_singleton_method(:download) do |_, _, **|
        File.rename(dir, moved)
        Dir.mkdir(dir)
        Communicator::DownloadedFile.new("Raport.pdf", "test")
      end
      in_thread do |_, _, files, _|
        files.trigger(:select)
        assert_match(/Sprawdź folder/, @alerts.last)
        assert_empty Dir.children(dir)
        assert_empty Dir.children(moved)
      end
    end
  end

  def test_unavailable_attachment_is_distinct_from_a_disconnected_account
    add_attachments
    Dir.mktmpdir do |directory|
      @screen.define_singleton_method(:attachment_directory) { directory }
      in_thread do |_, _, files, _|
        @pipe.reject = :unavailable
        files.trigger(:select)
        assert_equal ["Załącznik zmienił się lub jest niedostępny."], @alerts
        assert @hub.whatsapp?

        @screen.define_singleton_method(:attachment_directory) do
          @hub.detach("whatsapp")
          directory
        end
        files.trigger(:select)
        refute @hub.whatsapp?
        assert @hub.beeper?
        assert_equal @view.error_text(:unavailable), @alerts.fetch(1)
        assert_equal 1, @pipe.requests.count { |request| request["op"] == "download" }
        assert_empty Dir.children(directory)
      end
    end
  end
end
