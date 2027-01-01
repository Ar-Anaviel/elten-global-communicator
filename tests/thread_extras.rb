class ThreadExtrasTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    Communicator::FixtureClient.connect(@hub)
    @box = @hub.inbox
    @chat = @box.visible.find { |chat| chat.account.network == "whatsapp" }
    @screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
  end

  def test_bookmarks_move_by_message_id_and_reset_on_exit
    Form.steps = [proc do |form|
      list = form.fields.first
      list.options_menu.choose(/^Dodaj zakładkę/)
      assert_match(/Zakładka.*\r\n\r\n\d\d:\d\d\z/, list.options.first)
      list.options_menu.choose(/^Przejdź do cytowanej/)
      assert_equal 1, list.index
      @screen.choice = 0
      list.options_menu.choose(/^Zakładki we/)
      assert_equal 0, list.index
      form.cancel_button.press
    end]
    @screen.run
    @box.filter = :bookmarks
    @hub.refresh
    assert_equal [@chat], @box.visible
    assert @box.bookmarked?(@chat.key, "2")
    refute @box.bookmarked?(@chat.key, "1")
    @hub.disconnect
    refute @box.bookmarked?(@chat.key)
  end

  def test_draft_copy_does_not_send_or_replace_text
    target = @box.visible.first
    @hub.save_draft(target.key, "Pierwsza linia")
    before = @hub.history(target).items
    @screen.choice = 0
    answers = [false, true]
    @screen.define_singleton_method(:confirm) { |_| answers.shift }
    Form.steps = [proc do |form|
      list, editor = form.fields
      editor.set_text("Szkic źródłowy")
      list.options_menu.choose(/^Wstaw tekst/)
      assert_equal "Pierwsza linia", @hub.drafts[target.key]
      list.options_menu.choose(/^Wstaw tekst/)
      assert_equal "Pierwsza linia\nTak, przy wejściu od strony parku.", @hub.drafts[target.key]
      assert_equal "Szkic źródłowy", editor.text
      form.cancel_button.press
    end]
    @screen.run
    assert_equal before, @hub.history(target).items
    @box.filter = :drafts
    assert_equal [target, @chat], @box.visible
    @view.confirmation = true
    @view.chat_action(ChatCommand.new(:discard_draft, target, @hub.generation))
    assert_equal [@chat], @box.visible
  end

  def test_windows_line_endings_count_as_one_character_in_the_draft
    target = @box.visible.first
    extra = @hub.history(@chat).items.last.text
    limit = MessageLimits::DEFAULTS.fetch(target.account.network)
    body = "a\r\nb\r\n" + "c" * (limit - extra.size - 5)
    @screen.choice = 0
    @screen.define_singleton_method(:confirm) { |_| true }
    Form.steps = [proc do |form|
      @hub.save_draft(target.key, body + "x")
      list = form.fields.first
      list.options_menu.choose(/^Wstaw tekst/)
      assert_equal body + "x", @hub.drafts[target.key]
      @hub.save_draft(target.key, body)
      list.options_menu.choose(/^Wstaw tekst/)
      assert_equal body.delete("\r") + "\n" + extra, @hub.drafts[target.key]
      assert_equal limit, @hub.drafts[target.key].size
      form.cancel_button.press
    end]
    @screen.run
  end

  def sample
    "OggS".b + "\x00".b * 22 + "\x01\x13OpusHead".b + "\x00".b * 11
  end

  def test_invalid_audio_never_opens_player
    controller = VoicePlayer.new
    opened = false
    controller.define_singleton_method(:open_player) { |_| opened = true }
    assert_equal :audio, assert_raises(Failure) { controller.open("invalid") }.reason
    assert_raises(Failure) { controller.open(sample + "x" * VoicePlayer::MAX_BYTES) }
    refute opened
  end

  class VoicePipe < WhatsAppTest::Pipe
    attr_accessor :result

    def call(data, token, **options)
      return super if data["op"] != "voice"
      @requests << data
      transfer_copy(result)
    end
  end

  def test_whatsapp_voice_download_is_explicit_and_checks_the_response
    @hub.disconnect
    @hub.configure(["whatsapp"], false, false)
    pipe = VoicePipe.new
    pipe.messages = [{ "time" => 1720000000, "mine" => false, "id" => "m1", "sender" => "Jan",
      "voice" => true, "duration" => 71, "attachment" => true }]
    @hub.pair_whatsapp(nil, WhatsApp.new(pipe, @hub.diagnostics), restore: true)
    chat = @box.visible.first
    Form.steps = [proc do |form|
      list = form.fields.first
      assert_match(/Wiadomość głosowa\. 1 min 11 s\r\n\r\n.*\d\d:\d\d\z/, list.options.first)
      assert_includes list.options_menu.options.keys, "Odtwórz wiadomość głosową"
      form.cancel_button.press
    end]
    ThreadView.new(@hub, @view, chat).run
    refute pipe.requests.any? { |request| request["op"] == "voice" }
    item = @hub.history(chat).items.first
    pipe.result = { "id" => "m1", "audio" => [sample].pack("m0") }
    assert_equal sample, @hub.voice(chat, item)
    assert_equal({ "op" => "voice", "chat" => chat.id, "id" => "m1" }, pipe.requests.last)
    pipe.result["id"] = "alien"
    assert_raises(Failure) { @hub.voice(chat, item) }
    pipe.result = { "id" => "m1", "audio" => "!!!!" }
    assert_raises(Failure) { @hub.voice(chat, item) }
    refute_includes @hub.diagnostics.report, [sample].pack("m0")
  end
end
