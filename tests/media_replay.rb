# frozen_string_literal: true

module MediaReplay
  include Communicator
  include VideoSample

  def with_replay_profile(network)
    previous = Session.token
    Session.token = "simulated-replay"
    # Windows Ruby may reject renames at 260 characters in a long sandbox TEMP.
    workspace = File.expand_path("../tmp", __dir__)
    Dir.mktmpdir("egk-replay-", File.directory?(workspace) ? workspace : nil) do |root|
      cache = File.join(root, "cache")
      data = File.join(root, "data")
      @exports = File.join(root, "exports")
      [cache, data, @exports].each { |dir| Dir.mkdir(dir, 0o700) }
      @host = Host.new
      @host.define_singleton_method(:cache_path) { |name = ""| File.join(cache, name) }
      @host.define_singleton_method(:data_path) { |name = ""| File.join(data, name) }
      start_replay_hub(network)
      yield
      refute_includes @hub.diagnostics.report, root
    ensure
      @hub&.disconnect
      @hub&.diagnostics&.close
    end
  ensure
    Session.token = previous
    Form.steps = []
  end

  def start_replay_hub(network)
    @hub = @host.hub = Hub.new(@host)
    @hub.configure([network], false, false, routes: { network => "direct" })
  end

  def replay_thread(voice: false)
    chat = @hub.inbox.visible.fetch(0)
    @screen = Communicator::ThreadView.new(@hub, Communicator::View.new(@host), chat)
    enable_playback(@screen)
    directory = @exports
    alerts = @alerts = []
    @screen.define_singleton_method(:alert) { |text| alerts << text }
    @screen.define_singleton_method(:notify) { |text| alerts << text }
    @screen.define_singleton_method(:confirm) do |_|
      raise "Unexpected voice confirmation" if voice && chat.account.network == "telegram"
      true
    end
    @screen.define_singleton_method(:attachment_directory) { directory }
    if voice
      clock = -> { @replay_time }
      @replay_time = 0.0
      @screen.define_singleton_method(:now) { clock.call }
      @screen.define_singleton_method(:speech_actived) { false }
      @screen.define_singleton_method(:speak) { |*, **| nil }
    end
    Form.steps = [proc do |form|
      list, files = form.fields
      assert_equal "Załączniki", files.header unless voice
      yield form, list, files
      form.cancel_button.press
    end]
    @screen.run
    assert_empty Form.steps
    assert_nil @hub.active
  end

  def play_movie_to_end(form, control, bytes = movie)
    control.gesture(:key_space)
    player = @screen.instance_variable_get(:@voice)
    assert player&.playing?, @alerts.inspect
    assert_equal bytes, File.binread(player.file)
    player.position = player.duration
    form.timer.call
    assert player.closed
    refute File.exist?(player.file)
    assert_nil @screen.instance_variable_get(:@voice)
  end
end

class MediaReplayTest < Minitest::Test
  include Communicator
  include MediaReplay

  def whatsapp_movie(forwardable: true, revision: "a" * 32)
    @pipe = MediaWorkflowTest::Pipe.new
    @pipe.unread = 0
    @pipe.messages = [{ "id" => "m1", "sender" => "Jan", "time" => 1_720_000_000, "mine" => false,
      "attachment" => true, "downloadable" => true, "forwardable" => forwardable,
      "media" => { "kind" => "video", "name" => "PoufnyFilm.mp4", "bytes" => movie.bytesize } }]
    @pipe.messages.first["forward_token"] = revision if forwardable
    @pipe.response = { "id" => "m1", "name" => "PoufnyFilm.mp4", "data" => [movie].pack("m0") }
    assert @hub.pair_whatsapp("12025550143", WhatsApp.new(@pipe, @hub.diagnostics)) { true }
    @pipe.messages.first
  end

  def test_media_replay_after_completion_reopening_and_export_downloads_whatsapp_video_once
    with_replay_profile("whatsapp") do
      row = whatsapp_movie
      replay_thread do |form, list, files|
        play_movie_to_end(form, list)
        play_movie_to_end(form, files)
      end
      replay_thread do |form, list, files|
        play_movie_to_end(form, list)
        files.trigger(:select)
        assert_equal movie, File.binread(File.join(@exports, "PoufnyFilm.mp4"))
      end
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
      assert_operator @pipe.requests.count { |q| q["op"] == "info" }, :>=, 3
      assert_operator @hub.media_cache.size, :>, 0
      [row["forward_token"], row["media"]["name"], @pipe.response["data"]].each do |private_value|
        refute_includes @hub.diagnostics.report, private_value
      end
    end
  end

  def test_media_replay_survives_a_restart_and_a_new_whatsapp_forward_token
    with_replay_profile("whatsapp") do
      row = whatsapp_movie
      replay_thread { |form, list| play_movie_to_end(form, list) }
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
      @hub.disconnect
      @hub.diagnostics.close
      root = @host.cache_path
      entries = Dir.glob("**/*", File::FNM_DOTMATCH, base: root).select { |name| File.file?(File.join(root, name)) }
      refute_empty entries
      entries.each do |name|
        stored = File.binread(File.join(root, name))
        [row["media"]["name"], row["forward_token"], "synthetic"].each do |private_value|
          refute_includes name, private_value
          refute stored.include?(private_value), "Private data in media cache"
        end
      end
      Session.token = "simulated-restart"
      start_replay_hub("whatsapp")
      whatsapp_movie(revision: "b" * 32)
      replay_thread { |form, list| play_movie_to_end(form, list) }
      assert_empty @pipe.requests.select { |q| q["op"] == "download" }
      assert @pipe.requests.any? { |q| q["op"] == "info" }
    end
  end

  def test_media_replay_whatsapp_without_forward_permission_never_persists_the_movie
    with_replay_profile("whatsapp") do
      whatsapp_movie(forwardable: false)
      replay_thread do |form, list, files|
        play_movie_to_end(form, list)
        play_movie_to_end(form, files)
      end
      assert_equal 2, @pipe.requests.count { |q| q["op"] == "download" }
      assert_equal 0, @hub.media_cache.size
    end
  end

  def test_media_replay_after_token_renewal_uses_the_new_log_for_the_same_profile
    with_replay_profile("whatsapp") do
      whatsapp_movie
      replay_thread { |form, list| play_movie_to_end(form, list) }
      old_log = @hub.diagnostics
      Session.token = "simulated-renewal"
      @hub.check_session
      refute_same old_log, @hub.diagnostics
      whatsapp_movie(revision: "e" * 32)
      replay_thread { |form, list| play_movie_to_end(form, list) }
      refute @pipe.requests.any? { |q| q["op"] == "download" }
      assert_includes @hub.diagnostics.report, "point=media_reuse"
    end
  end

  def test_media_replay_switching_elten_profiles_neither_shares_nor_clears_the_first_copy
    owner = Session.method(:name)
    with_replay_profile("whatsapp") do
      whatsapp_movie
      replay_thread { |form, list| play_movie_to_end(form, list) }
      Session.token = nil
      @hub.check_session
      refute @hub.media_cache.available?
      Session.define_singleton_method(:name) { "second-profile" }
      Session.token = "simulated-other"
      @hub.check_session
      assert_equal 0, @hub.media_cache.size
      whatsapp_movie
      replay_thread { |form, list| play_movie_to_end(form, list) }
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
      assert @hub.media_cache.clear
      Session.define_singleton_method(:name, owner)
      Session.token = "simulated-return"
      @hub.check_session
      whatsapp_movie
      replay_thread { |form, list| play_movie_to_end(form, list) }
      refute @pipe.requests.any? { |q| q["op"] == "download" }
    end
  ensure
    Session.define_singleton_method(:name, owner)
  end

  def test_media_replay_blocks_whatsapp_video_when_the_service_changes_the_message
    with_replay_profile("whatsapp") do
      row = whatsapp_movie
      replay_thread do |form, list, files|
        play_movie_to_end(form, list)
        row["text"] = "Zmieniony podpis"
        files.gesture(:key_space)
        assert_nil @screen.instance_variable_get(:@voice)
        assert_includes @alerts, "Załącznik zmienił się lub jest niedostępny."
      end
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
      refute_includes @hub.diagnostics.report, row["text"]
    end
  end

  def test_media_replay_rechecks_whatsapp_privacy_before_exporting_a_completed_movie
    with_replay_profile("whatsapp") do
      row = whatsapp_movie
      replay_thread do |form, list, files|
        play_movie_to_end(form, list)
        row["forwardable"] = false
        files.trigger(:select)
        assert_empty Dir.children(@exports)
        assert_includes @alerts, "Załącznik zmienił się lub jest niedostępny."
      end
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
    end
  end

  def test_media_replay_whatsapp_transcription_reuses_the_recording_after_playback
    with_replay_profile("whatsapp") do
      sample = "OggS".b + "\0" * 22 + "\x01\x13OpusHead" + "\0" * 11
      pipe = ThreadExtrasTest::VoicePipe.new
      pipe.messages = [{ "time" => 1_720_000_000, "mine" => false, "id" => "m1", "sender" => "Jan",
        "voice" => true, "duration" => 15, "attachment" => true, "forwardable" => true, "forward_token" => "c" * 32 }]
      pipe.result = { "id" => "m1", "audio" => [sample].pack("m0") }
      @hub.pair_whatsapp(nil, WhatsApp.new(pipe, @hub.diagnostics), restore: true)
      engine, frames = Object.new, []
      engine.define_singleton_method(:prepare) { |_| true }
      engine.define_singleton_method(:transcribe) do |bytes|
        frames << bytes
        +"Tekst z nagrania" if bytes == sample
      end
      @hub.define_singleton_method(:transcriber) { engine }
      replay_thread(voice: true) do |form, list|
        list.gesture(:key_space)
        player = @screen.instance_variable_get(:@voice)
        assert_equal sample, player.stream
        player.position = player.duration
        form.timer.call
        assert player.closed
        list.options_menu.shortcuts.fetch("T").call
        assert_equal "Tekst z nagrania", form.fields.first.text
        form.cancel_button.press
      end
      assert_equal 1, pipe.requests.count { |q| q["op"] == "voice" }
      assert_equal 1, frames.size
      assert_empty frames.first
      refute_includes @hub.diagnostics.report, "Tekst z nagrania"
    end
  end

  def messenger_movies(bodies, album: false)
    pipe = MessengerProbeTest::Pipe.new(Messenger.profile => "test-owner")
    media = { "kind" => "video", "name" => "Film.mp4" }
    pipe.message.merge!("attachment" => true, "downloadable" => true, "media" => media)
    if album
      pipe.message.merge!("album" => true, "attachments" => bodies.keys.map do |key|
        media.merge("token" => key, "downloadable" => true)
      end)
    else
      pipe.message["media_token"] = bodies.keys.first
    end
    pipe.define_singleton_method(:call) do |request, token, **options|
      next super(request, token, **options) unless request["op"] == "media"
      token.raise_if_cancelled!
      @requests << request
      key = request["attachment_token"]
      bytes = bodies.fetch(key || message.fetch("media_token"))
      next { "id" => "recent", "data" => [bytes].pack("m0") } if message["voice"] && !request["transfer"]
      transfer = request.fetch("transfer")
      raise "Invalid transfer" unless transfer.match?(/\A[0-9a-f]{32}\z/)
      path = File.join(Dir.tmpdir, "egk-transfer-#{transfer}", "payload")
      File.open(path, "wbx", 0o600) { |io| io.write(bytes) }
      { "id" => "recent", "size" => bytes.bytesize, "name" => "Film.mp4", "transfer" => transfer,
        "attachment_token" => key }.compact
    end
    token = EltenAPI::Tasks::CancellationToken.new
    client = Messenger.new(pipe, @hub.diagnostics)
    client.start(Messenger.profile, true, token)
    @hub.send(:attach, Connections.new(messenger: client), client.snapshot(["messenger"], 40, token), ["messenger"])
    pipe
  end

  def test_media_replay_messenger_rejects_replaced_media_even_when_the_filename_is_identical
    with_replay_profile("messenger") do
      bodies = ["a", "b"].to_h { |key| [key * 32, movie + mp4_box("free", key)] }
      pipe = messenger_movies(bodies)
      replay_thread do |form, list, files|
        play_movie_to_end(form, list, bodies.values.first)
        play_movie_to_end(form, files, bodies.values.first)
        assert_equal 1, pipe.ops.count("media")
        pipe.message["media_token"] = bodies.keys.last
        files.trigger(:select)
        assert_empty Dir.children(@exports)
        assert_includes @alerts, "Załącznik zmienił się lub jest niedostępny."
      end
      replay_thread { |form, list| play_movie_to_end(form, list, bodies.values.last) }
      assert_equal 2, pipe.ops.count("media")
      bodies.each_key { |key| refute_includes @hub.diagnostics.report, key }
    end
  end

  def refresh_messenger_media(pipe, revision, unread: false)
    pipe.message.merge!("media_token" => revision, "unread" => unread)
    source = @screen.instance_variable_get(:@source)
    updated = source.send(:message, pipe.message)
    assert_equal revision, updated.media_revision
    @screen.send(:update_history, Page.new([updated], nil))
  end

  def test_media_replay_messenger_paused_movie_survives_read_receipt_but_not_replacement
    with_replay_profile("messenger") do
      bodies = ["a", "b"].to_h { |key| [key * 32, movie + mp4_box("free", key)] }
      pipe = messenger_movies(bodies)
      replay_thread do |form, list|
        list.gesture(:key_space)
        first = @screen.instance_variable_get(:@voice)
        list.gesture(:key_space)
        assert first.paused?
        refresh_messenger_media(pipe, bodies.keys.first)
        form.timer.call
        list.gesture(:key_space)
        assert first.playing?
        list.gesture(:key_space)
        refresh_messenger_media(pipe, bodies.keys.last)
        list.gesture(:key_space)
        assert first.closed
        refute File.exist?(first.file)
        current = @screen.instance_variable_get(:@voice)
        assert current.playing?
        assert_equal bodies.values.last, File.binread(current.file)
        assert_equal 2, pipe.ops.count("media")
      end
    end
  end

  def test_media_replay_messenger_replacement_invalidates_pending_autoplay_and_running_voice
    with_replay_profile("messenger") do
      @hub.configure(["messenger"], false, false, voice_autoplay: "always")
      bodies = ["a", "b"].to_h { |key| [key * 32, "\xff\xfb\x90\x00".b + key * 140] }
      pipe = messenger_movies(bodies)
      pipe.message.merge!("voice" => true, "duration" => 2, "media" => { "kind" => "voice", "seconds" => 2 })
      replay_thread(voice: true) do |form, list|
        @screen.define_singleton_method(:speech_actived) { true }
        list.trigger(:focus)
        @replay_time = 1.0
        form.timer.call
        refute_nil @screen.instance_variable_get(:@auto_task)
        refresh_messenger_media(pipe, bodies.keys.last)
        list.gesture(:key_space)
        current = @screen.instance_variable_get(:@voice)
        assert current&.playing?, @alerts.inspect
        assert_equal bodies.values.last, current.stream
        assert_equal 2, pipe.ops.count("media")
        refresh_messenger_media(pipe, bodies.keys.first)
        form.timer.call
        assert current.closed
      end
    end
  end

  def test_media_replay_messenger_album_uses_tokens_for_identically_named_movies
    with_replay_profile("messenger") do
      bodies = ["a", "b"].to_h { |key| [key * 32, movie + mp4_box("free", key)] }
      pipe = messenger_movies(bodies, album: true)
      replay_thread do |form, _, files|
        form.index = files
        [0, 1, 0].each do |index|
          files.index = index
          files.trigger(:move)
          play_movie_to_end(form, files, bodies.values[index])
        end
        files.index = 1
        files.trigger(:move)
        files.trigger(:select)
        assert_equal bodies.values.last, File.binread(File.join(@exports, "Film.mp4"))
      end
      requests = pipe.requests.select { |q| q["op"] == "media" }
      assert_equal bodies.keys, requests.map { |q| q["attachment_token"] }
      bodies.each_key { |key| refute_includes @hub.diagnostics.report, key }
    end
  end
end

class TelegramTest
  include MediaReplay

  def test_media_replay_telegram_enter_cannot_download_or_acknowledge_a_protected_voice
    with_replay_profile("telegram") do
      @private["unread_count"] = 0
      voice_fixture
      @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
      replay_thread(voice: true) do |form, list|
        @api.properties["can_be_saved"] = false
        list.trigger(:select)
        assert_nil @screen.instance_variable_get(:@voice)
        assert_includes form.fields.first.text, "Wiadomość głosowa"
        form.timer.call
        form.cancel_button.press
      end
      refute_includes @api.methods_called, "downloadFile"
      refute_includes @api.methods_called, "readFilePart"
      refute_includes @api.methods_called, "openMessageContent"
    end
  end

  def test_media_replay_telegram_autoplay_rechecks_rights_and_confirms_only_after_progress
    with_replay_profile("telegram") do
      @private["unread_count"] = 0
      voice_fixture
      @private["last_message"]["content"]["caption"] = { "text" => "Podpis wiadomości" }
      @hub.configure(["telegram"], false, false, voice_autoplay: "without_transcription")
      @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
      replay_thread(voice: true) do |form, list|
        list.trigger(:focus)
        list.gesture(:key_space)
        player = @screen.instance_variable_get(:@voice)
        assert_equal @api.binary, player.stream
        assert player.playing?
        form.timer.call
        refute_includes @api.methods_called, "openMessageContent"
      end
      # Start a new client without the previous player's pending receipt.
      @client = Telegram.new(@api, @hub.diagnostics)
      @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
      replay_thread(voice: true) do |form, list|
        list.trigger(:focus)
        assert_includes list.voice_prompt.call(@screen.send(:selected_message)), "Podpis wiadomości"
        @replay_time = 1.0
        form.timer.call
        player = @screen.instance_variable_get(:@voice)
        assert player&.playing?, @alerts.inspect
        assert_equal @api.binary, player.stream
        refute_includes @api.methods_called, "openMessageContent"
        player.position = 1
        form.timer.call
        receipts = @api.requests.select { |q| q["@type"] == "openMessageContent" }
        assert_equal [[2, 63]], receipts.map { |q| q.values_at("chat_id", "message_id") }
        @private["last_message"]["content"]["is_listened"] = true
        player.position = player.duration
        form.timer.call
        assert player.closed
        list.gesture(:key_space)
        again = @screen.instance_variable_get(:@voice)
        assert_equal @api.binary, again.stream
        again.position = again.duration
        form.timer.call
        assert again.closed
        assert_empty @alerts
        @api.properties["can_be_saved"] = false
        list.gesture(:key_space)
        assert_nil @screen.instance_variable_get(:@voice)
        refute_empty @alerts
      end
      assert_equal 1, @api.methods_called.count("openMessageContent")
      assert_equal 1, @api.methods_called.count("readFilePart")
      assert_equal 1, @api.methods_called.count("downloadFile")
    end
  end

  def test_media_replay_rechecks_telegram_save_rights_after_the_movie_has_finished
    with_replay_profile("telegram") do
      file_fixture("video", "Film.mp4", mime: "video/mp4")
      @api.binary = movie
      @api.file["size"] = movie.bytesize
      @private["unread_count"] = 0
      @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
      replay_thread do |form, list, files|
        play_movie_to_end(form, list)
        play_movie_to_end(form, files)
        @api.properties["can_be_saved"] = false
        files.trigger(:select)
        assert_empty Dir.children(@exports)
        assert_includes @alerts, "Załącznik zmienił się lub jest niedostępny."
      end
      assert_equal 1, @api.methods_called.count("readFilePart")
      refute_includes @api.methods_called, "openMessageContent"
    end
  end
end
