module VideoSample
  def mp4_box(type, contents)
    [contents.bytesize + 8].pack("N") + type + contents
  end

  def mp4_header(types = %w[vide soun])
    tracks = types.map do |handler|
      mp4_box("trak", mp4_box("mdia", mp4_box("hdlr", "\0" * 8 + handler)))
    end
    mp4_box("ftyp", "isom\0\0\0\0") + mp4_box("moov", tracks.join)
  end

  def movie(types = %w[vide soun])
    mp4_header(types) + mp4_box("mdat", "synthetic")
  end

  def enable_playback(screen)
    screen.define_singleton_method(:key_first_pressed?) { |key| key == :key_space }
    screen.define_singleton_method(:key_held?) { |key| key == :key_up }
  end
end

class MediaWorkflowTest
  include VideoSample

  def video_results
    @hub.diagnostics.entries.select { |entry| entry.stage == :video_playback }.map(&:result)
  end

  def test_save_only_attachment_notice_is_independent_of_the_extension
    add_preview("Raport.pdf", "test")
    enable_playback(@screen)
    in_thread do |form, list, files, editor|
      editor.set_text("Szkic")
      list.gesture(:key_space)
      files.gesture(:key_space)
      list.trigger(:select)
      form.fields.first.gesture(:key_space)
      refute editor.handles?(:key_space)
      assert_equal "Szkic", editor.text
      assert_equal ["Podgląd tego załącznika jest niedostępny. Możesz go tylko zapisać."] * 3, @alerts
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      form.cancel_button.press
    end
  end

  def test_attachment_notice_does_not_offer_saving_an_unavailable_attachment
    add_preview("Raport.pdf", "test")
    @pipe.messages.last["downloadable"] = false
    enable_playback(@screen)
    in_thread do |_, list, files|
      list.gesture(:key_space)
      files.gesture(:key_space)
      assert_equal [Language.text("This attachment cannot be downloaded.")] * 2, @alerts
      refute @pipe.requests.any? { |request| request["op"] == "download" }
    end
  end

  def test_playback_wait_is_specific_to_playing_an_attachment
    add_preview("Dźwięk.ogg", @audio, kind: "audio")
    enable_playback(@screen)
    in_thread do |_, list, _|
      calls = Thread.current[:egk_test_ui] = []
      list.gesture(:key_space)
      assert @screen.instance_variable_get(:@voice).playing?
      download = calls.find { |task| task[:title] == "Pobieranie załącznika" }
      assert_instance_of PlaybackWait, download.fetch(:ui)
      calls.clear
      file = @hub.download(@chat, @screen.send(:selected_message))
      assert_equal :automatic, calls.find { |task| task[:title] == "Pobieranie załącznika" }.fetch(:ui)
    ensure
      file&.close
    end
  end

  def test_track_space_reuses_a_whatsapp_audio_player_across_tab_focus_and_read_only_detail
    # WhatsApp can supply the actual audio name only on download.
    add_preview(nil, @audio, kind: "audio")
    enable_playback(@screen)
    in_thread do |form, list, files, editor|
      editor.set_text("Szkic")
      assert_equal [list, files, editor], form.fields.first(3)
      refute editor.handles?(:key_space)
      EltenWindow.active = false
      list.gesture(:key_space)
      EltenWindow.active = true
      list.gesture(:key_space, shift: true)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player&.playing?, @alerts.inspect
      assert_equal @audio, File.binread(player.file)
      player.position = 2
      form.timer.call
      list.trigger(:blur)
      form.index = files
      assert player.paused?
      3.times do
        files.gesture(:key_space)
        assert player.playing?
        assert_same player, @screen.instance_variable_get(:@voice)
        assert_equal 2, player.position
        files.gesture(:key_space)
        assert player.paused?
      end
      files.options_menu.choose(/^Wznów odtwarzanie audio$/)
      assert player.playing?
      files.trigger(:blur)
      form.index = list
      assert player.paused?
      list.trigger(:select)
      detail = form.fields.first
      assert_instance_of EditBox, detail
      assert_same files, form.fields[1]
      assert_same editor, form.fields[2]
      detail.gesture(:key_space)
      assert player.playing?
      detail.gesture(:key_space)
      assert player.paused?
      form.cancel_button.press
      detail.gesture(:key_space)
      assert player.paused?
      list.gesture(:key_space)
      assert player.playing?
      assert_equal 2, player.position
      assert_equal "Szkic", editor.text
      assert_equal 1, @pipe.requests.count { |request| request["op"] == "download" }
      assert_empty video_results
      assert_includes @hub.diagnostics.report, "action=audio surface=message_detail trigger=space"
      refute_match(/attachment\.ogg|OpusHead|Szkic/, @hub.diagnostics.report)
      player.position = player.duration
      form.timer.call
      assert player.closed
      refute File.exist?(player.file)
    end
  ensure
    EltenWindow.active = true
  end

  def test_track_space_handles_a_large_mp3_with_a_tag_beyond_the_probe_buffer
    add_attachments
    transfer = AttachmentTransfer.new
    # An ID3v2 tag with 1024 bytes of padding followed by an MPEG audio frame.
    bytes = DownloadedFile::PREVIEW_BYTES + 1
    transfer.write do |io|
      io.write("ID3\x04\x00\x00\x00\x00\x08\x00".b, "\0" * 1024, "\xff\xfb\x90\x64".b)
      io.seek(bytes - 1)
      io.write("\0")
    end
    file = transfer.downloaded("Muzyka.MP3", bytes)
    @pipe.messages.last["media"].merge!("kind" => "audio", "name" => file.name, "bytes" => file.size)
    downloads = 0
    @hub.define_singleton_method(:download) { |_, _, **| downloads += 1; file }
    enable_playback(@screen)
    player = nil
    in_thread do |_form, list, files|
      files.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player&.playing?, @alerts.inspect
      assert_nil player.stream
      assert_equal bytes, File.size(player.file)
      assert_equal ".mp3", File.extname(player.file)
      files.gesture(:key_space)
      assert player.paused?
      list.gesture(:key_space)
      assert player.playing?
      assert_equal 1, downloads
      list.index = 0
      list.trigger(:move)
      assert player.paused?
    end
    assert player.closed
    refute File.exist?(player.file)
  ensure
    transfer&.close
  end

  def test_track_action_uses_the_same_file_player_at_the_preview_limit
    check_track_action(DownloadedFile::PREVIEW_BYTES)
  end

  def test_track_action_uses_the_same_file_player_above_the_preview_limit
    check_track_action(DownloadedFile::PREVIEW_BYTES + 1)
  end

  def check_track_action(bytes)
    add_attachments
    @pipe.messages.last["media"].merge!("kind" => "audio", "name" => "Song.mp3", "bytes" => bytes)
    @screen.define_singleton_method(:attachment_action) { |info| :play if info.name == "Song.mp3" && info.size == bytes }
    @hub.define_singleton_method(:download) do |_, _, **|
      transfer = AttachmentTransfer.new
      transfer.write do |io|
        io.write("\xff\xfb\x90\x64".b)
        io.seek(bytes - 1)
        io.write("\0")
      end
      transfer.downloaded("Song.mp3", bytes)
    end
    in_thread do |form, list, files|
      form.index = files
      assert_includes list.options_menu.options.keys, "Odtwórz audio"
      [:enter, :menu].each do |trigger|
        player = nil
        Form.steps << proc do |preview|
          player = preview.fields.first
          assert player.playing?
          assert_nil player.stream
          assert_equal bytes, File.size(player.file)
          preview.cancel_button.press
        end
        trigger == :enter ? files.trigger(:select) : files.options_menu.choose(/^Odtwórz audio$/)
        assert player.closed
        refute File.exist?(player.file)
      end
    end
  end

  def test_track_action_without_a_name_offers_save_and_play_before_any_transfer
    add_preview(nil, @audio, kind: "audio")
    choices = [-1, 1]
    prompts = []
    @screen.define_singleton_method(:choose_index) { |labels, **| prompts << labels; choices.shift }
    in_thread do |form, _, files|
      form.index = files
      files.trigger(:select)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      Form.steps << proc do |preview|
        assert preview.fields.first.playing?
        preview.cancel_button.press
      end
      files.trigger(:select)
      assert_equal [["Zapisz", "Odtwórz audio"]] * 2, prompts
      assert_empty Form.steps
    end
  end

  def test_large_audio_document_can_be_previewed_without_becoming_a_native_track
    data = "\xff\xfb\x90\x64".b + "x" * Document::MAX_BYTES
    add_preview("Music.mp3", data)
    enable_playback(@screen)
    path = nil
    in_thread do |_, _, files|
      files.gesture(:key_space)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      Form.steps << proc do |preview|
        player = preview.fields.first
        assert player.playing?
        path = player.file
        assert_equal data, File.binread(path)
        preview.cancel_button.press
      end
      files.options_menu.choose(/^Odtwórz audio$/)
      assert_empty Form.steps
    end
    refute File.exist?(File.dirname(path))
  end

  def test_track_space_does_not_convert_a_whatsapp_mp3_document_to_native_audio
    add_preview("Plik.mp3", "\xff\xfb\x90\x64".b + "\0" * 24)
    enable_playback(@screen)
    in_thread do |form, list, files|
      [list, files].each do |control|
        assert_includes control.options_menu.options.keys, "Odtwórz audio"
        control.gesture(:key_space)
      end
      list.trigger(:select)
      assert_same files, form.fields[1]
      refute form.fields.first.handles?(:key_space)
      assert_empty @alerts
      form.cancel_button.press
      assert_nil @screen.instance_variable_get(:@voice)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
    end
  end

  def test_track_space_rejects_an_unsupported_name_and_a_disguised_playlist_or_video
    add_preview("Plik.txt", @audio, kind: "audio")
    enable_playback(@screen)
    in_thread do |_, list, files|
      list.gesture(:key_space)
      files.gesture(:key_space)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
    end
    [["Lista.mp3", "#EXTM3U\nnieaudio\n"], ["Film.m4a", movie]].each do |name, data|
      file = DownloadedFile.new(name, data)
      assert_equal :media_mismatch, assert_raises(Failure) { VoicePlayer.new.open_track(file) }.reason
    ensure
      file&.close
    end
  end

  def test_video_space_finishes_a_whatsapp_video_request_after_losing_keyboard_focus
    add_preview("Private.mp4", movie, kind: "video")
    @pipe.messages.last["mine"] = true
    enable_playback(@screen)
    @hub.define_singleton_method(:download) do |*args, **opts|
      file = super(*args, **opts)
      EltenWindow.active = false
      file
    end
    in_thread do |form, list, files|
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player&.playing?
      assert_equal movie, File.binread(player.file)
      player.position = 2
      form.timer.call
      assert_equal [:ok], video_results
      assert player.playing?
      report = @hub.diagnostics.report
      assert_includes report, "result=background point=playback_focus phase=after keyboard_active=false minimized=false active_or_child=false kind=video accepted=true"
      assert_includes report, "result=ok point=playback_check state=playing"
      refute_match(/Private\.mp4|point=playback_notify|point=media_cleanup/, report)
      EltenWindow.active = true
      list.gesture(:key_space)
      assert player.paused?
      files.gesture(:key_space)
      assert player.playing?
      assert_equal 2, player.position
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
    end
  ensure
    EltenWindow.active = true
  end

  def test_video_space_starts_when_minimized_during_open_and_save_reuses_the_download
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    @pipe.messages.shift
    @screen.define_singleton_method(:media_phase) do |point, **fields, &block|
      result = super(point, **fields, &block)
      EltenWindow.minimized = true if point == :playback_open
      result
    end
    player = nil
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |form, list, files|
        list.gesture(:key_space)
        player = @screen.instance_variable_get(:@voice)
        assert player&.playing?
        player.position = 1
        form.timer.call
        EltenWindow.minimized = false
        files.trigger(:select)
        assert_equal movie, File.binread(File.join(dir, "Film.mp4"))
        assert File.file?(player.file)
        assert player.playing?
        assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
        assert_equal 1, @pipe.requests.count { |q| q["op"] == "info" }
        report = @hub.diagnostics.report
        assert_includes report, "result=background point=playback_focus phase=execute keyboard_active=true minimized=true"
        assert_match(/result=ok point=video_cache elapsed_ms=\d+ phase=check cached=true/, report)
        refute_includes report, player.file
      end
      refute File.exist?(player.file)
      assert_equal movie, File.binread(File.join(dir, "Film.mp4"))
    end
  ensure
    EltenWindow.minimized = false
  end

  def test_video_trace_links_space_to_the_download_and_later_player_events_without_repeated_ticks
    add_preview("Prywatny-film.mp4", movie, kind: "video")
    enable_playback(@screen)
    in_thread do |form, list, files, editor|
      editor.set_text("Mój prywatny szkic")
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      state = :stalled
      player.define_singleton_method(:status) { state }
      4.times { form.timer.call }
      state = :playing
      player.position = 2
      4.times { form.timer.call }
      state = :stalled
      3.times { form.timer.call }
      state = :playing
      3.times { form.timer.call }
      files.options_menu.choose(/^Wstrzymaj dźwięk filmu$/)
      files.gesture(:key_space)
      player.position = player.duration
      form.timer.call
      report = @hub.diagnostics.report(network: "whatsapp")
      start = report.lines.find { |line| line.include?("result=start action=video surface=messages trigger=space") }
      refute_nil start
      trace = start[/ trace=([a-f0-9]+-\d+)/, 1]
      refute_nil trace
      lines = report.lines.select { |line| line.include?(" trace=#{trace} ") }
      assert_equal 1, lines.grep(/result=stalled point=playback_check state=stalled/).size
      assert_equal 1, lines.grep(/result=ok point=playback_check state=playing/).size
      assert_equal 1, lines.grep(/result=stalled point=playback_state/).size
      assert_equal 1, lines.grep(/result=resumed point=playback_state .*gap_ms=/).size
      assert_equal 1, lines.grep(/result=ok point=media_download storage=disk size_bucket=small/).size
      assert_equal 1, lines.grep(/result=start point=media_probe kind=video video_ext=mp4 phase=execute/).size
      assert_equal 1, lines.grep(/result=ok point=media_validate kind=video payload=true video_track=true audio_track=true/).size
      assert_equal 1, lines.grep(/result=ok point=playback_output elapsed_ms=\d+/).size
      assert_equal 1, lines.grep(/point=playback_notify kind=video/).size
      assert_equal 1, lines.grep(/stage=download result=ok/).size
      assert_equal 1, lines.grep(/result=paused point=playback_end/).size
      assert_includes report, "result=paused action=video surface=attachments trigger=menu"
      assert_includes report, "result=pending action=video surface=attachments trigger=space"
      assert_includes report, "result=completed point=playback_end"
      transfer = @pipe.requests.find { |request| request["op"] == "download" }.fetch("transfer")
      ["Prywatny-film", "Mój prywatny szkic", player.file, transfer, @pipe.response["data"]].each do |private_value|
        refute_includes report, private_value
      end
    end
  end

  def test_external_video_trace_distinguishes_decline_saved_file_and_failed_launch
    add_preview("Prywatny-film.mp4", movie, kind: "video")
    consent = false
    @screen.define_singleton_method(:confirm) { |_| consent }
    @screen.define_singleton_method(:platform_open_url) { |_| false }
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |_, list, files, _|
        list.options_menu.choose(/^Zapisz i otwórz film/)
        assert_empty @pipe.requests.select { |request| request["op"] == "download" }
        consent = true
        files.options_menu.choose(/^Zapisz i otwórz film/)
        assert_equal ["Prywatny-film.mp4"], Dir.children(dir)
        report = @hub.diagnostics.report(network: "whatsapp")
        assert_includes report, "result=declined action=video_open surface=messages trigger=menu"
        assert_includes report, "result=declined point=media_consent"
        assert_includes report, "result=ok point=media_save"
        assert_includes report, "result=open_failed point=media_open"
        assert_includes report, "result=open_failed action=video_open surface=attachments trigger=menu"
        refute_includes report, dir
        refute_includes report, "Prywatny-film"
      end
    end
  end

  def test_native_video_formats_are_not_document_permissions
    VideoFile::EXTENSIONS.each do |extension|
      %w[document file].each do |kind|
        file = DownloadableMedia.build(kind, "Film#{extension.upcase}", 100, nil)
        assert VideoFile.document?(file)
        refute VideoFile.available?(MediaGroup::Part.new(file, nil))
      end
    end
    %w[mov 3gp 3g2 m4v webm mkv avi wmv mpeg mpg ts ogv flv video].each do |ext|
      name = "Film.#{ext}"
      refute Document.valid_name?(name)
      refute DownloadedFile.valid_name?(name, video: false)
      assert DownloadedFile.valid_name?(name)
      %w[document file audio video video_note].each do |kind|
        media = DownloadableMedia.build(kind, name, 240, 1)
        assert_equal %w[video video_note].include?(kind), VideoFile.available?(MediaGroup::Part.new(media, nil))
      end
      locked = MediaInfo.build("video", name, 240, 1)
      refute VideoFile.available?(MediaGroup::Part.new(locked, nil))
    end
    refute VideoFile.name?("Film.mp4.exe")
    refute VideoFile.external_name?("Film.video")
    refute VideoFile.external_name?("Film.ts")
    assert VideoFile.external_name?("Film.3gp")
    assert_nil VideoFile.received_name("../film.avi", "video/avi", fallback: "T")
    assert_nil VideoFile.received_name("nazwa.mp4", "text/html", fallback: "T")
    assert_equal "T.video", VideoFile.received_name("nazwa.exe", "video/x-custom", fallback: "T")
    assert_equal "T.3gp", VideoFile.received_name("Film.exe", "Video/3gpp; codecs=avc1", fallback: "T")
  end

  def test_native_video_with_no_name_uses_3gp_from_download_on_both_lists
    sample = movie.sub("isom", "3gp6")
    add_preview("attachment.3gp", sample, kind: "video")
    @pipe.messages.last.fetch("media").delete("name")
    enable_playback(@screen)
    path = nil
    in_thread do |_, list, files, _|
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player&.playing?, @alerts.inspect
      path = player.file
      assert_equal ".3gp", File.extname(path)
      assert_equal sample, File.binread(path)
      files.gesture(:key_space)
      assert player.paused?
    end
    refute File.exist?(path)
  end

  def test_quicktime_without_ftyp_and_large_video_use_original_extension
    %w[.mov .MOV .3g2 .m4v].each do |ext|
      sample = ext.downcase == ".mov" ? movie[16..] : movie
      transfer = AttachmentTransfer.new
      transfer.write { |out| out.write(sample) }
      file = transfer.downloaded("Film#{ext}", sample.bytesize)
      path = VideoFile.checked_path(file, audio: true)
      assert_equal ext.downcase, File.extname(path)
      assert_equal path, VideoFile.checked_path(file)
      assert_equal sample, File.binread(path)
      file.close
      refute File.exist?(path)
    ensure
      transfer&.close
    end
  end

  def test_unknown_native_container_goes_only_to_the_decoder
    sample = "\x1a\x45\xdf\xa3".b + "webm" + "synthetic"
    %w[webm video].each do |ext|
      file = DownloadedFile.new("Film.#{ext}", sample)
      voice = VoicePlayer.new.open_video(file)
      assert_equal ".#{ext}", File.extname(voice.file)
      if ext == "webm"
        assert_equal voice.file, VideoFile.checked_path(file)
      else
        assert_raises(Failure) { VideoFile.checked_path(file) }
      end
    ensure
      voice&.close
      file&.close
    end
    %w[mov webm avi video].each do |ext|
      file = DownloadedFile.new("Film.#{ext}", "MZ" + "synthetic" * 25)
      assert_raises(Failure) { VideoFile.checked_path(file) }
      assert_raises(Failure) { VideoFile.checked_path(file, audio: true) }
    ensure
      file&.close
    end
  end

  def test_native_video_does_not_open_playlists_or_pass_them_to_the_decoder
    ["\xef\xbb\xbf  #EXTM3U\n", "[playlist]\n", "   https://example.invalid/", "<ASX>"].each do |data|
      file = DownloadedFile.new("Film.video", data.b)
      assert_raises(Failure) { VideoFile.checked_path(file, audio: true) }
      assert_raises(Failure) { VideoFile.checked_path(file) }
    ensure
      file&.close
    end
  end

  def test_video_space_from_message_and_files_reuses_one_player_and_releases_the_file
    add_preview("Nad morzem.MP4", movie, kind: "video")
    enable_playback(@screen)
    in_thread do |form, list, files, editor|
      editor.set_text("Szkic")
      [list, files].each do |control|
        assert_includes control.options_menu.options.keys, "Odtwórz dźwięk filmu"
        refute_includes control.options_menu.options.keys, "Transkrybuj na tym komputerze"
      end
      list.gesture(:key_space, ctrl: true)
      form.timer.call
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player.playing?
      assert_nil player.stream
      assert_equal movie, File.binread(player.file)
      player.position = 2
      list.gesture(:key_space)
      assert player.paused?
      assert_includes files.options_menu.options.keys, "Odczytaj postęp filmu"
      files.gesture(:key_space)
      assert player.playing?
      assert_equal 2, player.position
      list.gesture(:key_right)
      files.gesture(:key_left)
      files.gesture(:keyr_control, ctrl: true)
      list.gesture(:keyr_shift, shift: true)
      assert_equal 4, player.updates
      files.options_menu.choose(/^Wstrzymaj dźwięk filmu$/)
      assert player.paused?
      list.options_menu.choose(/^Wznów dźwięk filmu$/)
      assert player.playing?
      assert_equal 1, @pipe.requests.count { |request| request["op"] == "download" }
      assert_equal "Szkic", editor.text
      player.position = player.duration
      form.timer.call
      assert player.closed
      refute File.exist?(player.file)
    end
  end

  def test_video_large_movie_with_extended_size_and_trailing_metadata_streams_from_disk
    add_attachments
    transfer = AttachmentTransfer.new
    bytes = 7 * 1024 * 1024
    header = mp4_header
    transfer.write do |io|
      io.write(header[0, 16], [1, "mdat", 16 + bytes].pack("Na4Q>"))
      io.seek(bytes, IO::SEEK_CUR)
      io.write(header[16..])
    end
    file = transfer.downloaded("Film.mp4", header.bytesize + 16 + bytes)
    @pipe.messages.last["media"].merge!("kind" => "video", "name" => file.name, "bytes" => file.size)
    @hub.define_singleton_method(:download) { |_, _, **| file }
    enable_playback(@screen)
    player = nil
    in_thread do |_form, list, files, _|
      files.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player.playing?
      assert_equal file.size, File.size(player.file)
      assert_operator file.size, :>, 6 * 1024 * 1024
      list.index = 0
      list.trigger(:move)
      assert player.paused?
    end
    assert player.closed
    refute File.exist?(player.file)
  ensure
    transfer&.close
  end

  def test_video_enter_opens_the_message_and_keeps_tab_even_for_an_uncaptioned_film
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    in_thread do |form, list, files, editor|
      assert_same files, form.fields[1]
      list.trigger(:select)
      assert_instance_of EditBox, form.fields.first
      assert_includes form.fields.first.text, "Film.mp4"
      assert_same files, form.fields[1]
      assert_same editor, form.fields[2]
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      form.cancel_button.press
      assert_same list, form.fields.first
      assert_same files, form.fields[1]
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player&.playing?, @alerts.inspect
      list.gesture(:key_space)
      assert player.paused?
      files.options_menu.choose(/^Wznów dźwięk filmu$/)
      assert player.playing?
      list.gesture(:key_space)
      assert player.paused?
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
    end
  end

  def test_video_space_also_works_in_read_only_message_without_stealing_editor_space
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    in_thread do |form, list, files, editor|
      editor.set_text("Szkic")
      list.trigger(:select)
      detail = form.fields.first
      assert_instance_of EditBox, detail
      assert_includes detail.text, "Film.mp4"
      refute detail.key_processed(:space)
      refute editor.handles?(:key_space)
      detail.gesture(:key_space, ctrl: true)
      refute @pipe.requests.any? { |q| q["op"] == "download" }
      detail.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      assert player.playing?
      assert_includes @hub.diagnostics.report, "action=video surface=message_detail trigger=space"
      detail.gesture(:key_space)
      assert player.paused?
      form.cancel_button.press
      detail.gesture(:key_space)
      assert player.paused?
      files.gesture(:key_space)
      assert player.playing?
      assert_equal "Szkic", editor.text
      assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
    end
  end

  def test_video_save_rejects_revoked_access_instead_of_exporting_the_player_file
    add_preview("Film.mp4", movie, kind: "video")
    @pipe.messages.shift
    enable_playback(@screen)
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |_, list, files|
        list.gesture(:key_space)
        assert @screen.instance_variable_get(:@voice).playing?
        @pipe.messages.first["downloadable"] = false
        files.trigger(:select)
        assert_empty Dir.children(dir)
        assert_includes @hub.diagnostics.report, "result=unavailable point=video_cache"
        assert_equal 1, @pipe.requests.count { |q| q["op"] == "download" }
      end
    end
  end

  def test_video_document_only_saves_from_the_same_attachment_control_before_and_after_enter
    add_preview("Wakacje.MP4", movie, kind: "document")
    @pipe.messages.last["mine"] = true
    enable_playback(@screen)
    @screen.define_singleton_method(:platform_open_url) { |_| raise "unexpected open" }
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |form, list, files, editor|
        editor.set_text("Szkic")
        assert_same files, form.fields[1]
        assert_match(/Wideo.*Dokument.*Wakacje.MP4/, files.options.first)
        [list, files].each do |control|
          labels = control.options_menu.options.keys
          assert_includes labels, "Zapisz jako"
          assert_empty labels.grep(/dźwięk filmu|otwórz film|Odtwórz audio/)
          control.gesture(:key_space)
        end
        list.trigger(:select)
        detail = form.fields.first
        assert_instance_of EditBox, detail
        assert_includes detail.text, "Dokument. Wakacje.MP4"
        assert_same files, form.fields[1]
        assert_same editor, form.fields[2]
        detail.gesture(:key_space)
        assert_equal ["Podgląd tego załącznika jest niedostępny. Możesz go tylko zapisać."] * 3, @alerts
        assert_nil @screen.instance_variable_get(:@voice)
        refute @pipe.requests.any? { |request| request["op"] == "download" }
        form.index = files
        files.trigger(:select)
        path = File.join(dir, "Wakacje.MP4")
        assert_equal movie, File.binread(path)
        item = @screen.send(:selected_message)
        part = @screen.send(:selected_attachment_part, files)
        denied = assert_raises(Failure) { @screen.send(:launch_video, item, part, path, nil) }
        assert_equal :unavailable, denied.reason
        assert_equal "Szkic", editor.text
        assert_equal 1, @pipe.requests.count { |request| request["op"] == "download" }
        assert_includes @hub.diagnostics.report, "point=media_selection reason=document"
        refute_includes @hub.diagnostics.report, "Wakacje.MP4"
        form.cancel_button.press
      end
    end
  end

  def test_enter_on_audio_uses_eltens_action_before_download_and_retains_the_draft
    check_attachment_action("Dźwięk.ogg", @audio, :play)
  end

  def test_enter_on_text_uses_eltens_action_before_download_and_retains_the_draft
    check_attachment_action("Treść.txt", "Zażółć", :view)
  end

  def check_attachment_action(name, data, choice)
    add_preview(name, data)
    actions = [nil, choice, :save]
    infos = []
    @screen.define_singleton_method(:attachment_action) { |info| infos << [info.name, info.size]; actions.shift }
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |form, list, files, editor|
        editor.set_text("Szkic")
        list.trigger(:select)
        assert_same files, form.fields[1]
        form.index = files
        files.trigger(:select)
        refute @pipe.requests.any? { |request| request["op"] == "download" }
        Form.steps << proc do |preview|
          field = preview.fields.first
          choice == :play ? assert(field.playing?) : assert_equal(data, field.text)
          preview.cancel_button.press
        end
        files.trigger(:select)
        assert_empty Form.steps
        assert_empty Dir.children(dir)
        files.trigger(:select)
        assert_equal data.b, File.binread(File.join(dir, name))
        assert_equal [[name, data.bytesize]] * 3, infos
        assert_same files, form.fields[form.index]
        assert_equal "Szkic", editor.text
        form.cancel_button.press
      end
    end
  end

  def test_attachment_action_does_not_download_after_the_selection_changes
    add_preview("Tekst.txt", "Treść")
    in_thread do |_, list, files|
      @screen.define_singleton_method(:attachment_action) do |_|
        list.index = 0
        list.trigger(:move)
        :view
      end
      files.trigger(:select)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      assert_equal ["Załącznik zmienił się lub jest niedostępny."], @alerts
    end
  end

  def test_video_enter_keeps_a_caption_accessible_without_downloading
    add_preview("Film.mp4", movie, kind: "video")
    @pipe.messages.last["text"] = "Podpis filmu"
    in_thread do |form, list, _, _|
      @hub.diagnostics.mark_fragment
      list.trigger(:select)
      assert_includes form.fields.first.text, "Podpis filmu"
      refute @pipe.requests.any? { |q| q["op"] == "download" }
      rows = @hub.diagnostics.fragment.rows
      selected = rows.find { |line| line.include?("action=message_select surface=messages trigger=enter") }
      trace = selected[/ trace=\S+ /]
      assert rows.any? { |line| line.include?(trace) && line.include?("result=skipped point=media_selection kind=video reason=caption") }
      refute_match(/Film\.mp4|Podpis filmu|point=playback_request/, rows.join)
      form.cancel_button.press
      assert_same list, form.fields.first
    end
  end

  def test_video_enter_distinguishes_documents_animation_and_unavailable_media
    [["document", true, :video, :document], ["animation", true, :animation, :media_kind],
     ["video", false, :video, :unavailable]].each do |kind, downloadable, video, reason|
      add_preview("Film.mp4", movie, kind: kind)
      @pipe.messages.last["downloadable"] = downloadable
      in_thread do |form, list, _, _|
        @hub.diagnostics.mark_fragment
        list.trigger(:select)
        assert_instance_of EditBox, form.fields.first
        rows = @hub.diagnostics.fragment.rows
        assert_equal 1, rows.grep(/result=skipped point=media_selection kind=#{video} reason=#{reason} /).size
        refute_match(/Film\.mp4|point=media_download|point=playback_request/, rows.join)
        form.cancel_button.press
      end
    end
  end

  def test_small_whatsapp_video_can_be_saved_after_a_phone_timeout
    add_preview("Film.mp4", movie, kind: "video")
    Dir.mktmpdir do |directory|
      @screen.define_singleton_method(:attachment_directory) { directory }
      in_thread do |_, _, files, _|
        @pipe.reject = :media_phone
        files.trigger(:select)
        assert_equal @view.error_text(:media_phone), @alerts.last
        assert_empty Dir.children(directory)
        assert @hub.whatsapp?
        @pipe.reject = nil
        files.trigger(:select)
        assert_equal AttachmentTransfer::PIPE_TIMEOUT, @pipe.download_timeout
        assert_equal ["Film.mp4"], Dir.children(directory)
        assert_equal movie, File.binread(File.join(directory, "Film.mp4"))
        requests = @pipe.requests.select { |req| req["op"] == "download" }
        assert_equal 2, requests.map { |req| req.fetch("transfer") }.uniq.size
        requests.each { |req| refute Dir.exist?(File.join(Dir.tmpdir, "egk-transfer-#{req['transfer']}")) }
        assert_empty video_results
      end
    end
  end

  def test_video_download_failure_and_silent_start_failure_are_distinct
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    tick = 0.0
    @screen.define_singleton_method(:now) { tick }
    in_thread do |form, list, files, _|
      @pipe.reject = :media_phone
      list.gesture(:key_space)
      assert_equal @view.error_text(:media_phone), @alerts.last
      assert_empty video_results
      @pipe.reject = nil
      files.options_menu.choose(/^Odtwórz dźwięk filmu$/)
      player = @screen.instance_variable_get(:@voice)
      player.define_singleton_method(:status) { :stopped }
      player.define_singleton_method(:playing?) { false }
      refute player.paused?
      tick += 0.25
      form.timer.call
      refute player.closed
      tick += 1
      form.timer.call
      assert player.closed
      refute File.exist?(player.file)
      assert_nil @screen.instance_variable_get(:@voice)
      assert_includes list.options_menu.options, "Odtwórz dźwięk filmu"
      assert_match(/Elten nie rozpoczął.*Enter/, @alerts.last)
      form.timer.call
      assert_equal [:video_start_failed], video_results
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_includes report, "result=media_phone action=video surface=messages trigger=space"
      assert_match(/result=media_phone point=media_download elapsed_ms=\d+ .*exception=Communicator::Failure/, report)
      assert_includes report, "result=video_start_failed point=playback_check state=stopped"
      assert_includes report, "result=video_start_failed point=playback_end elapsed_ms=1250"
      refute_includes report, "Film.mp4"
    end
  end

  def test_video_background_failure_is_reported_once_on_return_to_the_same_message
    add_preview("Film.mp4", movie(%w[vide]), kind: "video")
    enable_playback(@screen)
    @hub.define_singleton_method(:download) do |*args, **opts|
      super(*args, **opts).tap { EltenWindow.active = false }
    end
    in_thread do |form, list, files|
      list.gesture(:key_space)
      2.times { form.timer.call }
      assert_empty @alerts
      assert_equal [:video_no_audio], video_results
      EltenWindow.active = true
      2.times { form.timer.call }
      assert_equal 1, @alerts.grep(/Film nie ma ścieżki/).size
      files.gesture(:key_space)
      list.index = 0
      list.trigger(:move)
      EltenWindow.active = true
      form.timer.call
      assert_equal 1, @alerts.grep(/Film nie ma ścieżki/).size
      report = @hub.diagnostics.report
      assert_includes report, "result=queued point=playback_notify kind=video phase=enqueue"
      assert_equal 1, report.lines.grep(/result=ready point=playback_notify kind=video phase=take/).size
    end
  ensure
    EltenWindow.active = true
  end

  def test_playing_video_with_zero_position_records_one_stall_and_no_premature_success
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    clock = 0.0
    @screen.define_singleton_method(:now) { clock }
    in_thread do |form, list, _, _|
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      16.times { form.timer.call; clock += 0.25 }
      assert_empty video_results
      report = @hub.diagnostics.report
      assert_equal 1, report.lines.grep(/result=stalled point=playback_progress/).size
      refute_includes report, "point=playback_notify"
      player.position = 0.25
      form.timer.call
      assert_equal [:ok], video_results
      report = @hub.diagnostics.report
      assert_equal 1, report.lines.grep(/result=resumed point=playback_progress .*gap_ms=4000/).size
      assert_equal 1, report.lines.grep(/point=playback_notify/).size
      refute_includes report, "Film.mp4"
    end
  end

  def test_video_start_ignores_buffering_pause_and_completion_but_checks_resume
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    tick = 0.0
    @screen.define_singleton_method(:now) { tick }
    in_thread do |form, list, files, _|
      files.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      state = :stalled
      player.define_singleton_method(:status) { state }
      player.define_singleton_method(:playing?) { state == :playing }
      tick += 2
      form.timer.call
      assert_empty video_results
      state = :playing
      player.position = 0.5
      form.timer.call
      assert_equal [:ok], video_results
      list.gesture(:key_space)
      state = :paused
      tick += 2
      form.timer.call
      assert player.paused?
      assert_equal [:ok], video_results
      files.gesture(:key_space)
      form.timer.call
      refute player.closed
      tick += 2
      form.timer.call
      assert player.closed
      assert_equal [:ok, :video_start_failed], video_results
      list.gesture(:key_space)
      next_player = @screen.instance_variable_get(:@voice)
      next_player.position = next_player.duration
      tick += 2
      form.timer.call
      assert next_player.closed
      assert_equal [:ok, :video_start_failed, :ok], video_results
    end
  end

  def test_video_cannot_resume_in_background_and_a_resume_exception_releases_the_file
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    in_thread do |form, list, files, _|
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      list.gesture(:key_space)
      assert player.paused?
      EltenWindow.active = false
      form.timer.call
      assert player.paused?
      files.gesture(:key_space)
      assert player.paused?
      EltenWindow.active = true
      form.timer.call
      assert player.paused?
      player.define_singleton_method(:play) { raise IOError, "private path" }
      list.options_menu.choose(/^Wznów dźwięk filmu$/)
      assert_equal [:video_start_failed], video_results
      assert player.closed
      refute File.exist?(player.file)
      assert_match(/Elten nie rozpoczął/, @alerts.last)
      refute_includes @hub.diagnostics.report, "private path"
    end
  ensure
    EltenWindow.active = true
  end

  def test_video_decoder_rejection_is_reported_separately
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    create = Player.method(:new)
    player = nil
    Player.define_singleton_method(:new) do |*args, **options|
      player = create.call(*args, **options)
      player.duration = 0
      player
    end
    in_thread do |_, list, _, _|
      list.gesture(:key_space)
      assert player.closed
      refute File.exist?(player.file)
      assert_equal [:audio], video_results
      assert_match(/Nie można odtworzyć dźwięku filmu/, @alerts.last)
    end
  ensure
    Player.define_singleton_method(:new, create) if create
  end

  def test_video_telegram_consent_and_no_voice_receipt_for_playing_a_movie
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    consent = false
    player = nil
    @view.define_singleton_method(:telegram?) { |_| true }
    @screen.define_singleton_method(:confirm) { |_| consent }
    @hub.define_singleton_method(:voice_played) { |*| raise "unexpected voice receipt" }
    in_thread do |form, list, _, _|
      list.trigger(:select)
      assert_instance_of EditBox, form.fields.first
      form.cancel_button.press
      list.gesture(:key_space)
      refute @pipe.requests.any? { |request| request["op"] == "download" }
      consent = true
      list.gesture(:key_space)
      player = @screen.instance_variable_get(:@voice)
      player.position = 3
      form.timer.call
      Session.token = "next"
      form.timer.call
    end
    assert player.closed
    refute File.exist?(player.file)
  end

  def test_video_open_requires_intent_and_validates_mp4_even_for_muted_movies
    contents = movie(["vide"])
    add_preview("Wakacje.mp4", contents, kind: "video")
    enable_playback(@screen)
    opened = []
    consent = false
    @screen.define_singleton_method(:confirm) { |_| consent }
    @screen.define_singleton_method(:platform_open_url) { |path| opened << File.expand_path(path); true }
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |_, list, files, _|
        files.options_menu.choose(/^Zapisz i otwórz film/)
        assert_empty opened
        assert_empty Dir.children(dir)
        refute @pipe.requests.any? { |request| request["op"] == "download" }
        files.gesture(:key_space)
        assert_match(/Film nie ma ścieżki dźwiękowej/, @alerts.last)
        assert_equal [:video_no_audio], video_results
        assert_includes @hub.diagnostics.report, "result=video_no_audio point=media_validate kind=video payload=true video_track=true audio_track=false"
        files.trigger(:select)
        assert_equal contents, File.binread(File.join(dir, "Wakacje.mp4"))
        assert_empty opened
        consent = true
        list.options_menu.choose(/^Zapisz i otwórz film/)
        assert_equal [File.expand_path("Wakacje (1).mp4", dir)], opened
        assert_equal contents, File.binread(opened.first)
        @pipe.response["data"] = ["x" * contents.bytesize].pack("m0")
        list.options_menu.choose(/^Zapisz i otwórz film/)
        assert_equal 1, opened.size
        assert_equal 2, Dir.children(dir).size
      end
    end
  end

  def test_video_rejects_nonvideo_malformed_or_truncated_files_and_a_wrong_name
    [movie(["soun"]), movie[0...-1], mp4_header + [1, "mdat"].pack("Na4"),
      movie.sub("ftyp", "xxxx"), movie.sub("hdlr", "xxxx")].each do |data|
      file = DownloadedFile.new("Film.mp4", data)
      path = file.playback_path
      assert_equal :media_mismatch, assert_raises(Failure) { VideoFile.checked_path(file) }.reason
      file.close
      refute File.exist?(path)
    ensure
      file&.close
    end
    add_preview("Film.mp4", movie, kind: "video")
    @pipe.response["name"] = "Dane.zip"
    @screen.define_singleton_method(:confirm) { |_| true }
    @screen.define_singleton_method(:platform_open_url) { |_| raise "unexpected opener" }
    Dir.mktmpdir do |dir|
      @screen.define_singleton_method(:attachment_directory) { dir }
      in_thread do |_, list, _, _|
        list.options_menu.choose(/^Zapisz i otwórz film/)
        assert_empty Dir.children(dir)
      end
    end
  end

  def test_video_does_not_consume_a_download_after_focus_changed
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    file = DownloadedFile.new("Film.mp4", movie)
    path = file.playback_path
    in_thread do |_, list, files, _|
      @hub.define_singleton_method(:download) do |_, _, **|
        list.index = 0
        list.trigger(:move)
        file
      end
      files.gesture(:key_space)
      assert_nil @screen.instance_variable_get(:@voice)
      refute File.exist?(path)
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_includes report, "result=message_changed point=media_selection"
      refute_includes report, "point=playback_request"
      refute_includes report, path
    end
  ensure
    file&.close
  end

  def test_video_switched_account_during_transfer_never_opens_the_payload
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    transfer = nil
    @hub.define_singleton_method(:download) do |*args, **opts|
      file = super(*args, **opts)
      transfer = file.bytes
      Session.token = "next"
      EltenWindow.active = false
      file
    end
    in_thread do |_, list, _|
      list.gesture(:key_space)
      assert_nil @screen.instance_variable_get(:@voice)
      refute transfer.valid?
      refute Dir.exist?(File.join(Dir.tmpdir, "egk-transfer-#{transfer.id}"))
    end
  ensure
    EltenWindow.active = true
    transfer&.close
  end

  def test_video_changed_message_during_open_releases_the_file_even_if_player_close_fails
    add_preview("Film.mp4", movie, kind: "video")
    enable_playback(@screen)
    file = DownloadedFile.new("Film.mp4", movie)
    @hub.define_singleton_method(:download) { |_, _, **| file }
    @screen.define_singleton_method(:media_phase) do |point, **fields, &block|
      result = super(point, **fields, &block)
      if point == :playback_open
        result.define_singleton_method(:close) { raise IOError, "private path" }
        @list.index = 0
        EltenWindow.active = false
      end
      result
    end
    in_thread do |_, list, _, _|
      path = file.playback_path
      assert_raises(IOError) { list.gesture(:key_space) }
      assert_nil @screen.instance_variable_get(:@voice)
      refute File.exist?(path)
      report = @hub.diagnostics.report(network: "whatsapp")
      assert_includes report, "point=playback_control audio_stage=close"
      refute_includes report, "private path"
    end
  ensure
    EltenWindow.active = true
    file&.close
  end
end

class TelegramTest
  def test_track_space_telegram_requires_consent_and_never_acknowledges_a_voice_message
    with_replay_profile("telegram") do
      file_fixture("audio", nil, mime: "audio/ogg")
      @private["unread_count"] = 0
      @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
      prompts = []
      replay_thread do |form, list, files|
        @screen.define_singleton_method(:confirm) { |prompt| prompts << prompt; prompts.length > 1 }
        files.gesture(:key_space)
        assert_equal 1, prompts.size
        assert_match(/plik audio.*Telegram.*tymczasowy/, prompts.first)
        refute_includes @api.methods_called, "downloadFile"
        list.gesture(:key_space)
        player = @screen.instance_variable_get(:@voice)
        assert player&.playing?, @alerts.inspect
        assert_equal @api.binary, File.binread(player.file)
        player.position = 2
        form.timer.call
        list.gesture(:key_space)
        assert player.paused?
        files.gesture(:key_space)
        assert player.playing?
        assert_equal 2, prompts.size
        player.position = player.duration
        form.timer.call
        assert player.closed
        refute File.exist?(player.file)
      end
      assert_equal 1, @api.methods_called.count("downloadFile")
      assert_equal 1, @api.methods_called.count("readFilePart")
      refute_includes @api.methods_called, "openMessageContent"
      assert_empty Dir.children(@exports)
    end
  end

  def test_video_telegram_document_with_video_mime_is_save_only
    with_replay_profile("telegram") do
      file_fixture("document", "Film.mp4", mime: "video/mp4")
      @api.binary = movie
      @api.file["size"] = movie.bytesize
      @private["unread_count"] = 0
      @hub.send(:attach, Connections.new(telegram: @client), snapshot, ["telegram"])
      replay_thread do |form, list, files|
        list.gesture(:key_space)
        assert_equal "Podgląd tego załącznika jest niedostępny. Możesz go tylko zapisać.", @alerts.last
        refute_includes @api.methods_called, "downloadFile"
        assert_empty files.options_menu.options.keys.grep(/dźwięk filmu|otwórz film/)
        list.trigger(:select)
        assert_instance_of EditBox, form.fields.first
        assert_same files, form.fields[1]
        assert_match(/Wideo.*Dokument.*Film.mp4/, files.options.first)
        files.trigger(:select)
        assert_equal movie, File.binread(File.join(@exports, "Film.mp4"))
        assert_equal 1, @api.methods_called.count("downloadFile")
        form.cancel_button.press
      end
    end
  end
end

class MessengerProbeTest
  include VideoSample

  def test_track_space_messenger_uses_audio_token_not_same_named_file_or_video
    pipe = album_session
    parts = pipe.message.fetch("attachments")
    parts[0].merge!("kind" => "file", "name" => "Sample.m4a")
    parts[1].merge!("kind" => "audio", "name" => "Sample.m4a")
    parts[2].merge!("kind" => "video", "name" => "Sample.mp4")
    data = movie(%w[soun])
    downloads = []
    @hub.define_singleton_method(:download) do |_, _, part:, **|
      downloads << part.token
      Communicator::DownloadedFile.new(part.media.name, data)
    end
    with_album_screen do |screen, _, list, files, editor|
      enable_playback(screen)
      editor.set_text("Szkic")
      files.index = 0
      files.gesture(:key_space)
      assert_empty downloads
      files.index = 1
      files.trigger(:move)
      files.gesture(:key_space)
      player = screen.instance_variable_get(:@voice)
      assert player&.playing?
      assert_equal ".m4a", File.extname(player.file)
      files.index = 0
      files.trigger(:move)
      assert player.paused?
      files.gesture(:key_space)
      assert player.paused?
      list.gesture(:key_space)
      assert player.playing?
      assert_equal [parts[1].fetch("token")], downloads
      assert_equal "Szkic", editor.text
      report = @hub.diagnostics.report(network: "messenger")
      assert_includes report, "point=media_download kind=audio grouped=true"
      refute_match(/Sample|Szkic/, report)
      parts.each { |part| refute_includes report, part.fetch("token") }
    end
  end

  def test_video_album_distinguishes_a_file_from_a_movie_even_when_both_have_the_same_name
    pipe = album_session
    parts = pipe.message.fetch("attachments")
    parts.first.merge!("kind" => "file", "name" => "Film.mp4")
    parts.last.merge!("kind" => "video", "name" => "Film.mp4")
    data = movie
    requests = []
    @hub.define_singleton_method(:download) do |_, _, part:, **|
      requests << part.token
      Communicator::DownloadedFile.new(part.media.name, data)
    end
    with_album_screen do |screen, _, list, files, _|
      enable_playback(screen)
      assert_match(/Wideo.*Film.mp4/, files.options.first)
      assert_includes files.options_menu.options.keys, "Zapisz jako"
      assert_empty files.options_menu.options.keys.grep(/dźwięk filmu|otwórz film/)
      files.gesture(:key_space)
      assert_equal "Podgląd tego załącznika jest niedostępny. Możesz go tylko zapisać.", screen.notice
      assert_empty requests
      assert_includes list.options_menu.options.keys, "Odtwórz dźwięk filmu"
      files.index = 2
      files.trigger(:move)
      assert_includes files.options_menu.options.keys, "Odtwórz dźwięk filmu"
      files.gesture(:key_space)
      assert_equal [parts.last.fetch("token")], requests
      assert screen.instance_variable_get(:@voice).playing?
    end
  end

  def test_video_album_enter_explains_the_text_view_without_fetching_any_part
    pipe = album_session
    pipe.message.fetch("attachments").last.merge!("kind" => "video", "name" => "Film.mp4")
    with_album_screen do |screen, _, list, _, _|
      @hub.diagnostics.mark_fragment
      list.trigger(:select)
      form = screen.instance_variable_get(:@form)
      assert_includes form.fields.first.text, "Wakacje"
      rows = @hub.diagnostics.fragment.rows
      assert rows.any? { |row| row.include?("module=messenger") && row.include?("point=media_selection kind=video reason=grouped") }
      refute_match(/Wakacje|Film\.mp4|point=media_download/, rows.join)
      form.cancel_button.press
    end
  end

  def test_video_album_selects_and_pauses_each_movie_by_token
    pipe = album_session
    parts = pipe.message.fetch("attachments")
    [0, 2].each { |i| parts[i].merge!("kind" => "video", "name" => "Film#{i}.#{i.zero? ? 'mp4' : 'mov'}") }
    data = movie
    requests = []
    @hub.define_singleton_method(:download) do |_, _, part:, **|
      requests << part.token
      Communicator::DownloadedFile.new(part.media.name, data)
    end
    with_album_screen do |screen, _, list, files, _|
      enable_playback(screen)
      screen.choice = -1
      list.gesture(:key_space)
      assert_empty requests
      screen.choice = 1
      list.gesture(:key_space)
      assert_equal [parts[2]["token"]], requests
      first = screen.instance_variable_get(:@voice)
      assert_equal ".mov", File.extname(first.file)
      files.index = 1
      files.trigger(:move)
      assert first.paused?
      refute_includes files.options_menu.options.keys, "Odtwórz dźwięk filmu"
      files.gesture(:key_space)
      assert_equal "Podgląd tego załącznika jest niedostępny. Możesz go tylko zapisać.", screen.notice
      assert first.paused?
      files.index = 0
      files.gesture(:key_space)
      assert first.closed
      refute File.exist?(first.file)
      assert_equal [parts[2]["token"], parts[0]["token"]], requests
      report = @hub.diagnostics.report(network: "messenger")
      assert_includes report, "result=cancelled action=video surface=messages trigger=space"
      assert_includes report, "result=skipped action=attachment_preview surface=attachments trigger=space"
      assert_includes report, "result=message_changed point=playback_end"
      assert_equal 2, report.lines.grep(/result=start point=media_download kind=video grouped=true/).size
      parts.each { |part| refute_includes report, part.fetch("token") }
    end
  end

  def test_video_album_space_starts_in_background_and_resumes_the_same_player
    with_background_album_movie do |screen, files, pipe, player|
      checks = pipe.ops.count("info")
      files.gesture(:key_space)
      assert player.paused?
      files.gesture(:key_space)
      assert_same player, screen.instance_variable_get(:@voice)
      assert player.playing?
      assert_equal checks, pipe.ops.count("info")
    end
  end

  def test_video_album_menu_starts_in_background_and_save_borrows_the_playing_movie
    with_background_album_movie(menu: true) do |_, files, pipe, player, dir|
      checks = pipe.ops.count("info")
      files.trigger(:select)
      assert_equal checks + 1, pipe.ops.count("info")
      assert_equal File.binread(player.file), File.binread(File.join(dir, "Film.mp4"))
      assert player.playing?
    end
  end

  def test_video_album_move_pauses_and_save_reuses_only_the_matching_token
    with_background_album_movie(count: 2) do |_, files, pipe, player, dir, bodies|
      files.index = 2
      files.trigger(:move)
      assert player.paused?
      files.trigger(:select)
      assert_equal bodies.last, File.binread(File.join(dir, "Film.mp4"))
      files.index = 0
      files.trigger(:move)
      checks = pipe.ops.count("info")
      files.trigger(:select)
      assert_equal checks + 1, pipe.ops.count("info")
      assert_equal bodies.first, File.binread(File.join(dir, "Film (1).mp4"))
      assert player.paused?
      assert File.file?(player.file)
    end
  end

  private

  def with_background_album_movie(menu: false, count: 1)
    pipe = album_session
    parts = pipe.message.fetch("attachments")
    # Identical names and sizes. Only the token identifies the selected film.
    bodies = [0, 2].to_h do |i|
      parts[i].merge!("kind" => "video", "name" => "Film.mp4")
      [parts[i].fetch("token"), movie + mp4_box("free", i.to_s)]
    end
    downloads = []
    @hub.define_singleton_method(:download) do |_, _, part:, **|
      data = bodies.fetch(part.token)
      transfer = Communicator::AttachmentTransfer.new
      transfer.write { |out| out.write(data) }
      file = transfer.downloaded(part.media.name, data.bytesize)
      downloads << [part.token, file]
      EltenWindow.active = false if downloads.one?
      file
    ensure
      transfer&.close unless file
    end
    with_album_screen do |screen, dir, _, files, _|
      enable_playback(screen)
      form = screen.instance_variable_get(:@form)
      form.index = files
      menu ? files.options_menu.choose(/^Odtwórz dźwięk filmu$/) : files.gesture(:key_space)
      assert_equal [bodies.keys.first], downloads.map(&:first)
      refute Communicator.foreground?
      player = screen.instance_variable_get(:@voice)
      assert player&.playing?
      form.timer.call
      assert player.playing?
      EltenWindow.active = true
      yield screen, files, pipe, player, dir, bodies.values
      assert_equal bodies.keys.take(count), downloads.map(&:first)
    end
    downloads.each { |_, file| refute Dir.exist?(File.join(Dir.tmpdir, "egk-transfer-#{file.bytes.id}")) }
    report = @hub.diagnostics.report(network: "messenger")
    bodies.each_key { |token| refute_includes report, token }
    refute_includes report, "Film.mp4"
  ensure
    EltenWindow.active = true
    downloads&.each { |_, file| file.close }
  end
end
