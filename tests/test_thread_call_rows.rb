class ThreadCallRowsTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sim"
    MenuSimulation.pages = []
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["whatsapp"], false, false, newest_first: false)
    @pipe = WhatsAppTest::Pipe.new
    @time = Time.now.to_i - 10
    @pipe.messages = %w[Pierwsza Druga].map.with_index do |text, i|
      { "id" => "m#{i + 1}", "text" => text, "sender" => "Jan", "time" => @time - 2 + i * 4,
        "mine" => false, "unread" => true, "forwardable" => true }
    end
    @pipe.preview = "m2"
    @pipe.unread = 2
    @pipe.summary = { "revision" => 1, "time" => @time + 2 }
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
    @chat = @hub.inbox.visible.first
    @view = View.new(@host)
    shown = @shown = []
    @view.define_singleton_method(:show_thread_call) { |chat, entry, action = nil| shown << [chat.key, entry.key, action] }
    @screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    @screen.define_singleton_method(:key_first_pressed?) { |_| true }
    @clock = 0.0
    clock = proc { @clock }
    @screen.define_singleton_method(:now) { clock.call }
  end

  def teardown
    @hub.disconnect
  end

  def call_event(state = "missed", time: @time)
    @hub.calls.receive("whatsapp", { "id" => "a" * 32, "name" => "Jan", "chat" => @chat.id,
      "event" => "call", "video" => false, "state" => state, "time" => time }, Time.now.to_i)
  end

  def open_thread(**options)
    Form.steps = [proc do |form|
      yield form, form.fields.first
      form.cancel_button.press
    end]
    @screen.run(**options)
    assert_empty Form.steps
  ensure
    Form.steps = []
  end

  def dwell(form)
    16.times { @clock += 0.25; form.timer.call }
  end

  def receipts
    @pipe.requests.filter_map { |request| request["id"] if request["op"] == "read_message" }
  end

  def test_newest_first_keeps_receipts_and_attachment_actions_on_the_selected_message
    @hub.define_singleton_method(:newest_first?) { true }
    @pipe.messages.first.merge!("attachment" => true, "downloadable" => true,
      "media" => { "kind" => "document", "name" => "Raport.pdf", "bytes" => 4 })
    open_thread(focus_id: "m1") do |form, list|
      assert_equal %w[m2 m1], list.keys
      assert_equal 1, list.index
      assert_match(/Raport.pdf/, form.fields[1].options.first)
      entry = call_event
      form.timer.call
      assert_equal ["m2", [:call, entry.key], "m1"], list.keys
      assert_equal 2, list.index
      assert_match(/Druga/, list.options.first)
      assert_match(/Nieodebrane/, list.options[1])
      assert_match(/Pierwsza/, list.options.last)
      dwell(form)
      assert_equal ["m1"], receipts
      status = ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa")
      assert list.item_state?(0, status)
      refute list.item_state?(2, status)
      list.options_menu.shortcuts.fetch("u").call
      assert_equal 0, list.index
      dwell(form)
      assert_equal %w[m1 m2], receipts
    end
  end

  def test_incoming_to_missed_keeps_one_row_and_never_acts_as_a_message
    entry = call_event("incoming")
    open_thread do |form, list|
      assert_equal 3, list.keys.size
      list.index = list.keys.index { |key| !%w[m1 m2].include?(key) }
      list.trigger(:move)
      key = list.keys.fetch(list.index)
      original = list.options.fetch(list.index)
      call_event("missed", time: @time + 3)
      dwell(form)
      assert_equal ["m1", key, "m2"], list.keys
      assert_equal 1, list.index
      refute_equal original, list.options.fetch(1)
      assert_match(/nieodebrane/i, list.options.fetch(1))
      status = ListBox.item_status("listbox_itemnew", "Nowa.", "Nowa")
      assert_equal [true, false, true], (0..2).map { |i| list.item_state?(i, status) }
      menu = list.options_menu
      assert_empty(menu.shortcuts.keys & %w[o e c k K])
      assert_empty menu.options.keys.grep(/zakładkę|wiadomości do przekazania|Informacje o wiadomości|Wybierz wiadomości/i)
      list.gesture(:key_right, ctrl: true)
      list.gesture(:key_left)
      list.gesture(:key_space)
      assert_empty @shown
      list.trigger(:select)
      list.gesture(:key_right)
      menu.choose(/^Informacje o połączeniu$/)
      assert_equal [:join, :join, nil].map { |action| [@chat.key, entry.key, action] }, @shown
      assert_empty receipts
      refute @pipe.requests.any? { |request| %w[voice info download].include?(request["op"]) }
      list.options_menu.choose(/^Przejdź do najnowszej wiadomości$/)
      assert_equal "m2", list.keys.fetch(list.index)
      dwell(form)
      assert_equal ["m2"], receipts
      refute (0..2).any? { |i| list.item_state?(i, status) }
    end
  end

  def test_call_row_defers_the_original_message_receipt_until_return
    call_event
    open_thread(focus_id: "m1") do |form, list|
      list.trigger(:focus)
      @clock += 0.5
      list.index = 1
      list.trigger(:move)
      dwell(form)
      assert_empty receipts
      list.index = list.keys.index("m1")
      list.trigger(:move)
      2.times { @clock += 0.25; form.timer.call }
      assert_equal ["m1"], receipts
    end
  end

  def test_deleted_call_does_not_activate_or_read_the_fallback_row
    call_event
    open_thread do |form, list|
      list.index = 1
      list.trigger(:move)
      stale = list.options_menu
      @hub.calls.remove(["whatsapp"])
      form.timer.call
      assert_equal %w[m1 m2], list.keys
      stale.choose(/^Informacje o połączeniu$/)
      list.trigger(:select)
      list.gesture(:key_right)
      dwell(form)
      assert_empty @shown
      assert_nil @screen.display
      assert_same list, form.fields.first
      assert_empty receipts
      list.trigger(:focus)
      dwell(form)
      assert_empty receipts
      list.index = 0
      list.trigger(:move)
      list.trigger(:select)
      assert_equal ["m1"], receipts
      assert_instance_of EditBox, form.fields.first
      form.cancel_button.press
    end
  end

  def test_incoming_call_menu_is_for_that_invitation_only
    @view.define_singleton_method(:live_call_options) { |_| { audio_call: "Zadzwoń" } }
    entry = call_event("incoming")
    open_thread do |form, list|
      list.index = 1
      list.trigger(:move)
      menu = list.options_menu
      assert_includes menu.options.keys, "Wycisz dzwonek w Eltenie"
      refute_includes menu.options.keys, "Zadzwoń"
      menu.choose(/^Wycisz dzwonek/)
      assert_equal [[@chat.key, entry.key, :silence]], @shown
      call_event("answered", time: @time + 3)
      form.timer.call
      assert_includes list.options_menu.options.keys, "Zadzwoń"
      assert_empty receipts
    end
  end

  def test_new_call_after_an_empty_list_can_be_selected
    @pipe.messages.clear
    @pipe.preview = nil
    call_event
    open_thread do |form, list|
      assert_equal 1, list.keys.length
      @hub.calls.remove(["whatsapp"])
      form.timer.call
      assert_empty list.keys
      new_call = call_event("incoming")
      form.timer.call
      list.trigger(:select)
      assert_equal [[@chat.key, new_call.key, :join]], @shown
      assert_empty receipts
    end
  end

  def test_background_call_change_neither_speaks_nor_posts_a_receipt
    entry = call_event("incoming")
    open_thread do |form, list|
      list.index = list.keys.index { |key| !%w[m1 m2].include?(key) }
      list.trigger(:move)
      EltenWindow.active = false
      call_event("missed", time: @time + 3)
      dwell(form)
      list.trigger(:select)
      assert_empty @shown
      assert_nil @screen.notice
      assert_empty receipts
      EltenWindow.active = true
      form.timer.call
      assert_match(/nieodebrane/i, list.options.fetch(list.index))
      list.trigger(:select)
      assert_equal [[@chat.key, entry.key, :join]], @shown
      assert_empty receipts
    end
  ensure
    EltenWindow.active = true
  end

  def test_call_added_before_a_message_preserves_focus_attachment_and_forwarding_labels
    @pipe.messages.last.merge!("attachment" => true, "downloadable" => true,
      "media" => { "kind" => "document", "name" => "Plik.pdf", "bytes" => 4 })
    open_thread(focus_id: "m2") do |form, list|
      files, editor = form.fields[1, 2]
      assert_equal "Załączniki", files.header
      form.index = editor
      editor.set_text("Szkic")
      call_event
      form.timer.call
      assert_equal 2, list.index
      assert_equal "m2", list.keys.fetch(list.index)
      assert_same editor, form.fields.fetch(form.index)
      assert_same files, form.fields[1]
      Form.steps << proc do |dialog|
        messages = dialog.fields.first
        assert_equal %w[m1 m2], messages.keys
        assert_match(/Pierwsza/, messages.options.first)
        assert_match(/Druga/, messages.options.last)
        assert_equal [false, true], messages.selected
        dialog.cancel_button.press
      end
      list.options_menu.choose(/^Wybierz wiadomości$/)
      list.index = 1
      list.trigger(:move)
      assert_same editor, form.fields[1]
      assert_equal "Szkic", editor.text
      refute list.options_menu.options.key?("Zapisz jako")
      list.options_menu.shortcuts.fetch("r").call
      assert_equal 1, list.index
      assert_empty receipts
    end
  end

  def test_return_from_call_keeps_new_messages_even_when_next_snapshot_has_the_same_revision
    @view.define_singleton_method(:live_call_options) { |_| { audio_call: "Test" } }
    pipe, hub, time = @pipe, @hub, @time
    @view.define_singleton_method(:start_call) do |chat, _action|
      entry = hub.calls.outgoing(chat)
      entry.time = time + 3
      hub.send_text(chat, "W czasie rozmowy", keep_draft: true)
      pipe.messages << { "id" => "m3", "text" => "W czasie rozmowy", "mine" => true, "time" => time + 4 }
      pipe.summary = { "revision" => 2, "time" => time + 4, "last_mine" => true }
      pipe.preview = nil
      2.times { hub.tick }
      entry.state = "ended"
      entry.duration = 61
    end
    open_thread(focus_id: "m1") do |form, list|
      editor = form.fields[1]
      editor.set_text("Szkic w głównym oknie")
      list.options_menu.choose(/^Test$/)
      assert_equal 4, list.keys.size
      assert_equal "m1", list.keys.fetch(list.index)
      assert_equal "m3", list.keys.last
      assert_match(/W czasie rozmowy/, list.options.last)
      assert_match(/1 minuta i 1 sekunda/, list.options.fetch(2))
      2.times { form.timer.call }
      assert_equal "m3", list.keys.last
      assert_equal "Szkic w głównym oknie", editor.text
      assert_empty receipts
    end
  end
end

class CallTest
  class TimelineTransport
    def configure_audio(preferences) = @preferences = preferences

    attr_accessor :state, :participants, :failure
    attr_reader :closed
    def initialize = @state = "ringing"
    def start_live(*) = { "state" => state }
    def control_live(*)
      raise Communicator::Failure.new(:offline) if state == "lost"
      { "state" => state, "participants" => participants, "failure" => failure }
    end
    def end_live(*) = @closed = true
  end

  def with_invitation_thread(network, group: false, voice: true)
    with_voice_support do
      @chat = handoff_chat(network, group: group, voice_codec: "pcm48")
      @source = @hub.live_source(network)
      items = @items = []
      @source.define_singleton_method(:history) { |*| Page.new(items.dup, nil) }
      transport = @transport = TimelineTransport.new
      transport.state = "connected"
      starts = @starts = []
      transport.define_singleton_method(:start_live) do |_, target, invitation, _token|
        starts << [target.key, invitation&.key]
        { "state" => state }
      end
      @source.define_singleton_method(:voice_stream) { |_| transport }
      @offer = event("incoming", network == "whatsapp" ? "a" * 32 : "b" * 64)
        .merge("group" => group, "voice" => voice, "rejectable" => false)
      @pipe.events << @offer
      @hub.tick_calls
      @invitation = @hub.calls.list.fetch(0)
      @live = TelegramTest::LiveScreen.new(@view, @hub)
      @live.answers = [false]
      details = @details = Screen.new(@view, @hub, from_thread: true)
      prompts = @alternatives = []
      details.define_singleton_method(:confirm) { |text| prompts << text; false }
      @view.define_singleton_method(:show_thread_call) do |chat, entry, action = nil|
        details.show_from_thread(chat, entry, action)
      end
      thread = ThreadActionsTest::Screen.new(@hub, @view, @chat)
      thread.define_singleton_method(:key_first_pressed?) { |_| true }
      live = @live
      LiveCallView.define_singleton_method(:new) { |*| live }
      begin
        Form.steps = [proc do |form|
          list = form.fields.first
          if network == "messenger"
            assert_equal [{ "op" => "history", "account" => @chat.account.id, "chat" => @chat.id,
              "opening" => true, "cursor" => nil }], @pipe.openings
          else
            assert_empty @pipe.openings
          end
          assert_equal [[:call, @invitation.key]], list.keys
          yield form, list
          form.cancel_button.press
        end]
        thread.run
        assert_empty Form.steps
        assert_empty @pipe.requests
        assert_nil @details.url
      ensure
        LiveCallView.singleton_class.remove_method(:new)
      end
    end
  end

  def expect_joined_invitation
    @live.answers = [true]
    Form.steps << proc do |live_form|
      assert_equal [[@chat.key, @invitation.key]], @starts
      assert_equal "active", @invitation.state
      assert_equal [[:call, @invitation.key]], live_form.fields[1].keys
      assert_match(/W trakcie/, live_form.fields[1].options.first)
      if @chat.group
        members = live_form.fields.first
        @transport.participants = ["Ada", "Ola", "Ada", ""]
        2.times { live_form.timer.call }
        assert_equal ["Grupa #{@chat.title}", "Ada, osoba 1", "Ola", "Ada, osoba 2", "Nieznany uczestnik", "Ty"], members.options
        members.index = 2
        @transport.participants = ["Ola"]
        2.times { live_form.timer.call }
        assert_equal "Ola", members.options[members.index]
        assert_equal 1, members.index
        refute members.options_menu.shortcuts.key?("m")
        refute_includes members.options_menu.options.keys, "Wycisz odsłuch całej grupy"
        members.index = 0
        assert_includes members.options_menu.options.keys, "Wycisz odsłuch całej grupy"
      end
      @transport.state = "ended"
      2.times { live_form.timer.call }
    end
  end

  def test_whatsapp_group_notice_upgrades_in_place_and_enter_joins_only_the_original_invitation
    with_invitation_thread("whatsapp", group: true, voice: false) do |form, list|
      key = list.keys.first
      refute @hub.live_available?(chat: @chat)
      refute @hub.live_available?(invitation: @invitation)
      list.trigger(:select)
      if Communicator.binary_target.start_with?("windows-")
        assert_equal 1, @alternatives.size
        assert_match(/Otworzyć aplikację WhatsApp/, @alternatives.first)
      else
        assert_empty @alternatives
        assert_match(/Nie można dołączyć/, @details.message)
      end
      assert_nil @live.prompts
      assert_empty @starts
      @alternatives.clear
      @pipe.events << @offer.merge("voice" => true)
      form.timer.call
      assert_same @invitation, @hub.calls.list.fetch(0)
      assert_equal [key], list.keys
      assert_match(/Możesz dołączyć do rozmowy grupowej w EGK/, list.options.first)
      assert_equal 1, @host.notices.size
      assert @hub.live_available?(invitation: @invitation)
      refute @hub.live_available?(chat: @chat)
      assert_includes list.options_menu.options.keys, "Dołącz w EGK"
      expect_joined_invitation
      list.trigger(:select)
      assert @transport.closed
      assert_equal 1, @live.prompts.size
      assert_match(/mikrofonu.*Dołączyć do rozmowy głosowej w tej grupie/, @live.prompts.first)
      assert_equal [key], list.keys
      assert_equal "ended", @invitation.state
      list.gesture(:key_right)
      assert_equal "Połączenie nie jest już dostępne.", @details.message
      assert_equal [[@chat.key, @invitation.key]], @starts
      assert_empty @alternatives
    end
  end

  def test_declining_whatsapp_group_microphone_confirmation_and_late_join_never_dial
    with_invitation_thread("whatsapp", group: true) do |_, list|
      list.gesture(:key_right)
      assert_equal 1, @live.prompts.size
      assert @invitation.incoming?
      assert_empty @starts
      @pipe.events << @offer.merge("state" => "ended")
      list.trigger(:select)
      assert_equal "Połączenie nie jest już dostępne.", @details.message
      assert_equal 1, @live.prompts.size
      assert_empty @alternatives
      assert_empty @starts
    end
  end

  def test_whatsapp_group_offer_must_match_the_chat_and_arrive_before_expiry
    with_invitation_thread("whatsapp", group: true, voice: false) do |form, list|
      @source.define_singleton_method(:call_handoff?) { |*| false }
      @pipe.events << @offer.merge("voice" => true, "chat" => "other-group")
      form.timer.call
      list.trigger(:select)
      assert_equal "Nie można dołączyć do tej rozmowy w EGK.", @details.message
      refute @invitation.voice
      @hub.calls.expire(@now + CallHistory::LIFETIME)
      @pipe.events << @offer.merge("voice" => true)
      list.gesture(:key_right)
      assert_equal "Połączenie nie jest już dostępne.", @details.message
      assert_equal "ended", @invitation.state
      assert_nil @live.prompts
      assert_empty @starts
      assert_empty @alternatives
    end
  end

  def test_whatsapp_invitation_answered_during_confirmation_never_starts_an_outgoing_call
    with_invitation_thread("whatsapp") do |_, list|
      events, terminal = @pipe.events, @offer.merge("state" => "answered")
      @live.answers = [true]
      @live.define_singleton_method(:confirm) do |text|
        events << terminal
        super(text)
      end
      list.trigger(:select)
      assert_equal 1, @live.prompts.size
      assert_equal "answered", @invitation.state
      assert_empty @starts
      assert_empty @alternatives
    end
  end

  def test_messenger_group_join_uses_one_prompt_and_explains_a_membership_disconnect
    with_invitation_thread("messenger", group: true, voice: false) do |form, list|
      key = list.keys.first
      refute @hub.live_available?(invitation: @invitation)
      assert_match(/Zaproszenie do rozmowy grupowej/, list.options.first)
      @pipe.events << @offer.merge("voice" => true)
      form.timer.call
      assert_same @invitation, @hub.calls.list.fetch(0)
      assert_equal [key], list.keys
      assert_match(/Możesz dołączyć do rozmowy grupowej w EGK/, list.options.first)
      assert_includes list.options_menu.options.keys, "Dołącz w EGK"
      assert @hub.live_available?(invitation: @invitation)
      refute @hub.live_available?(chat: @chat)
      @live.answers = [true]
      Form.steps << proc do |live_form|
        assert_equal [[@chat.key, @invitation.key]], @starts
        assert_equal "active", @invitation.state
        @transport.participants = ["Zofia", "Ada", ""]
        2.times { live_form.timer.call }
        assert_equal ["Grupa #{@chat.title}", "Zofia", "Ada", "Nieznany uczestnik", "Ty"], live_form.fields.first.options
        @transport.state, @transport.failure = "failed", :group_changed
        2.times { live_form.timer.call }
      end
      list.gesture(:key_right)
      assert @transport.closed
      assert_equal 1, @live.prompts.size
      assert_match(/Messenger.*mikrofonu.*jeśli nie uda się bezpiecznie potwierdzić nowego składu.*Dołączyć do rozmowy głosowej w tej grupie/, @live.prompts.first)
      assert_match(/Rozłączono po zmianie składu rozmowy/, @live.spoken.last)
      assert_equal "failed", @invitation.state
      assert_match(/Rozłączono po zmianie składu rozmowy/, @screen.send(:label, @invitation))
      assert @hub.diagnostics.entries.any? { |e| e.stage == :ms_call_end && e.result == :group_changed }
      refute_includes @hub.diagnostics.report, "Zofia"
      assert_empty list.keys
      assert_empty @alternatives
    end
  end

  def test_messenger_group_confirmation_does_not_authorise_a_later_unencrypted_chat
    with_invitation_thread("messenger", group: true) do |_, list|
      bridge, source = @pipe, @source
      @live.answers = [true]
      @live.define_singleton_method(:confirm) do |text|
        bridge.encrypted = false
        source.snapshot(["messenger"], 40, EltenAPI::Tasks::CancellationToken.new)
        super(text)
      end
      list.trigger(:select)
      assert_equal 1, @live.prompts.size
      assert_empty @starts
      assert_empty @alternatives
      refute @hub.live_available?(invitation: @invitation)
    end
  end

  def test_messenger_right_arrow_joins_then_only_the_original_call_card_remains
    with_invitation_thread("messenger") do |form, list|
      expect_joined_invitation
      list.gesture(:key_right)
      assert @transport.closed
      assert_equal 1, @live.prompts.size
      assert_match(/Messenger.*mikrofonu.*Odebrać połączenie/, @live.prompts.first)
      assert_equal "ended", @invitation.state
      assert_empty list.keys
      @items << @source.send(:message, { "id" => "server-card", "sender" => "Anna", "time" => @now,
        "mine" => false, "call" => { "state" => "ended", "duration" => 61, "video" => false } })
      2.times { form.timer.call }
      assert_equal ["server-card"], list.keys
      assert_match(/Połączenie głosowe.*1 minuta i 1 sekunda/, list.options.first)
      assert_equal [[@chat.key, @invitation.key]], @starts
      assert_empty @alternatives
    end
  end

  def test_whatsapp_media_timeout_is_not_a_missed_answer_after_accept
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      source = @hub.live_source("whatsapp")
      transport = TimelineTransport.new
      source.define_singleton_method(:voice_stream) { |_| transport }
      @pipe.events << event.merge("voice" => true)
      @hub.tick_calls
      invitation = @hub.calls.list.first
      transport.state = "connecting"
      @hub.with_live_call(chat, invitation) do |session|
        transport.state = "missed"
        2.times { session.poll }
        assert_equal "failed", session.status["state"]
      end
      assert_equal "failed", invitation.state
      assert_nil invitation.duration
      assert_equal 1, @hub.calls.for_chat(chat).size
      assert_includes @hub.diagnostics.report, "stage=wa_call_end result=call_failed"
      transport.state = "ringing"
      @hub.with_live_call(chat, nil) do |session|
        transport.state = "missed"
        2.times { session.poll }
      end
      assert_equal "missed", @hub.calls.list.first.state
      assert_nil @hub.calls.list.first.duration
      assert_includes @hub.diagnostics.report, "stage=wa_call_end result=call_missed"
    end
  end

  def test_whatsapp_device_control_failure_is_visible_as_a_failure_in_the_thread
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      source = @hub.live_source("whatsapp")
      transport = TimelineTransport.new
      transport.state = "connected"
      source.define_singleton_method(:voice_stream) { |_| transport }
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true]
      Form.steps = [proc do |form|
        transport.state = "lost"
        form.fields.first.options_menu.shortcuts.fetch("M").call
      end]
      screen.run(chat)
      assert transport.closed
      timeline = CallTimeline.new(@hub, chat)
      timeline.refresh([])
      assert_match(/Błąd połączenia/, timeline.labels([]).first)
      assert_equal "failed", timeline.call(0).state
      assert_includes @hub.diagnostics.report, "stage=wa_call_end result=call_failed"
    end
  end

  def test_whatsapp_only_losing_the_active_source_records_a_call_failure
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      source = @hub.live_source("whatsapp")
      transport = TimelineTransport.new
      transport.state = "connected"
      source.define_singleton_method(:voice_stream) { |_| transport }
      @hub.with_live_call(chat, nil) do |session|
        @hub.detach("messenger", :offline)
        assert @hub.live_call?
        refute transport.closed
        @hub.detach("whatsapp", :offline)
        assert transport.closed
        assert_equal "failed", session.entry.state
      end
      assert_equal 1, @hub.diagnostics.report.scan(/stage=wa_call_end result=call_failed/).size
    end
  end

  %w[whatsapp messenger].each do |network|
    define_method("test_#{network}_newest_first_during_live_calls_keeps_focus_while_reading") do
      @hub.define_singleton_method(:newest_first?) { true }
      with_invitation_thread(network, group: true) do |_, list|
        @live.answers = [true]
        Form.steps << proc do |live_form|
          history = live_form.fields[1]
          item = Message.new(id: "m1", time: Time.at(@now + 1), text: "Pierwsza", mine: false,
            sender: "Ewa", attachment: nil, reply_to: nil, unread: false, status: nil, actions: nil, voice_seconds: nil)
          @items << item << item.with(id: "m2", text: "Druga")
          2.times { live_form.timer.call }
          assert_equal ["Ewa Druga", "Ewa Pierwsza"], history.options.first(2)
          assert_equal 0, history.index
          live_form.index = history
          @items << item.with(id: "m3", text: "Trzecia")
          @hub.inbox.chats[@chat.key] = @chat.with(preview: "m3")
          2.times { live_form.timer.call }
          assert_equal "Ewa Trzecia", history.options.first
          assert_equal "m2", history.keys.fetch(history.index)
          @transport.state = "ended"
          2.times { live_form.timer.call }
        end
        list.trigger(:select)
      end
    end

    define_method("test_#{network}_group_call_history_identifies_the_sender") do
      with_invitation_thread(network, group: true) do |_, list|
        @live.answers = [true]
        Form.steps << proc do |live_form|
          item = Message.new(id: "m1", time: Time.at(@now - 3), text: "Pierwsza", mine: false,
            sender: "Ewa", attachment: nil, reply_to: nil, unread: false, status: nil, actions: nil, voice_seconds: nil)
          @items << item
          @items << item.with(id: "m2", sender: "", text: "Druga")
          @items << item.with(id: "m3", mine: true, text: "Trzecia")
          2.times { live_form.timer.call }
          history = live_form.fields[1]
          assert_equal ["Ewa Pierwsza", "Nieznany nadawca Druga", "Ty Trzecia"], history.options.first(3)
          @transport.state = "ended"
          2.times { live_form.timer.call }
        end
        list.trigger(:select)
      end
    end
  end

  def test_failed_call_summary_cannot_leave_the_media_transport_open
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      transport = TimelineTransport.new
      transport.state = "connected"
      @hub.live_source("whatsapp").define_singleton_method(:voice_stream) { |_| transport }
      failure = assert_raises(RuntimeError) do
        @hub.with_live_call(chat, nil) do
          @hub.diagnostics.define_singleton_method(:record) do |stage, *args, **options|
            raise "synthetic history failure" if stage == :wa_call_end
            super(stage, *args, **options)
          end
        end
      end
      assert_equal "synthetic history failure", failure.message
      refute @hub.live_call?
      assert transport.closed
    end
  end

  def test_whatsapp_call_in_progress_to_ended_while_text_is_sent
    with_voice_support do
      chat = handoff_chat("whatsapp", voice_codec: "pcm48")
      source = @hub.live_source("whatsapp")
      transport = TimelineTransport.new
      source.define_singleton_method(:voice_stream) { |_| transport }
      first = Message.new(id: "m1", time: Time.at(@now - 3), text: "Przed", mine: false,
        sender: "Test", attachment: nil, reply_to: nil, unread: false, status: nil, actions: nil, voice_seconds: nil)
      items = [first]
      source.define_singleton_method(:history) { |*| Page.new(items.dup, nil) }
      source.define_singleton_method(:copyable_message) { |_, id, *, **| items.find { |item| item.id == id } }
      sent = []
      source.define_singleton_method(:send_text) do |current, text, _, **|
        sent << current
        items << first.with(id: "m2", time: Time.now + 1, text: text, mine: true)
      end
      screen = TelegramTest::LiveScreen.new(@view, @hub)
      screen.answers = [true, true]
      @hub.save_draft(chat.key, "Oddzielny szkic")
      key = nil
      Form.steps = [proc do |form|
        history, input = form.fields[1, 2]
        assert_equal 1, history.keys.size
        assert_match(/Dzwoni/, history.options.first)
        key = history.keys.first
        refute history.options_menu.shortcuts.key?("c")
        # A previous history task is still pending when the send completes.
        form.timer.call
        current = @hub.inbox.chats[chat.key] = chat.with(title: "Nowa nazwa")
        input.set_text("Tekst podczas połączenia")
        input.trigger(:select)
        assert_equal [current], sent
        assert_equal "", input.text
        transport.state = "connected"
        3.times { form.timer.call }
        assert_equal ["m1", key, "m2"], history.keys
        assert_equal 2, history.index
        assert_match(/W trakcie/, history.options[1])
        assert_match(/Tekst podczas połączenia/, history.options.last)
        assert history.options_menu.shortcuts.key?("c")
        history.options_menu.shortcuts.fetch("c").call
        assert_equal "Tekst podczas połączenia", screen.copied
        history.index = 1
        refute history.options_menu.shortcuts.key?("c")
        session = screen.instance_variable_get(:@session)
        clock = session.instance_variable_get(:@connected_at) + 22
        session.define_singleton_method(:monotonic) { clock }
        history.trigger(:select)
        assert_match(/22 sekundy/, screen.spoken.last)
        form.cancel_button.press
      end]
      screen.run(chat)
      assert transport.closed
      assert_equal "Oddzielny szkic", @hub.drafts[chat.key]
      timeline = CallTimeline.new(@hub, chat)
      timeline.refresh(items)
      assert_equal ["m1", key, "m2"], timeline.keys
      label = timeline.labels(%w[a b])[1]
      assert_match(/Wychodzące.*Zakończone, 22 sekundy, \d\d:\d\d\z/, label)
      150.times { @hub.diagnostics.record(:poll, :ok) }
      report = @hub.diagnostics.report
      assert_includes report, "stage=wa_call_text result=ok"
      assert_equal 1, report.scan(/stage=wa_call_end result=disconnected/).size
      [chat.title, chat.account.id, key.last, "Tekst podczas", "Oddzielny"].each { |value| refute_includes report, value }
      @hub.diagnostics.clear
      refute_includes @hub.diagnostics.report, "module=whatsapp"
    end
  end

  def test_whatsapp_group_entry_cannot_dial_or_reopen_the_same_thread
    chat = handoff_chat("whatsapp", group: true, voice_codec: "pcm48")
    @pipe.events << event.merge("rejectable" => false)
    @hub.tick_calls
    timeline = CallTimeline.new(@hub, chat)
    assert timeline.refresh([])
    entry = timeline.call(0)
    assert_match(/Zaproszenie do rozmowy grupowej/, timeline.labels([]).first)
    refute timeline.refresh([])
    options = @view.thread_call_options(entry)
    assert_empty options.keys & [:answer, :redial, :thread]
    assert options.key?(:handoff) if Communicator.binary_target.start_with?("windows-")
    Form.steps = [proc do |form|
      buttons = form.fields.grep(Button).map(&:label)
      assert_empty buttons.grep(/Otwórz rozmowę w EGK|Odbierz|Zadzwoń|Dołącz/)
      assert_includes buttons, "Otwórz aplikację WhatsApp" if Communicator.binary_target.start_with?("windows-")
      form.cancel_button.press
    end]
    @view.show_thread_call(chat, entry)
    assert_empty Form.steps
    assert_empty @pipe.requests
    @hub.calls.expire(@now + 61)
    assert timeline.refresh([])
    assert_match(/Zaproszenie zakończone/, timeline.labels([]).first)
    assert_empty @view.thread_call_options(entry)
    refute @hub.handoff_source(chat, entry)
    @hub.calls.remove(["whatsapp"])
    assert_raises(Failure) { @view.show_thread_call(chat, entry) }
    assert_empty @pipe.requests
  end

  def test_whatsapp_timeline_keys_are_scoped_to_account_and_keep_same_second_order
    chat = handoff_chat("whatsapp")
    @pipe.events << event << event("answered") << event("missed")
    @hub.tick_calls
    call = @hub.calls.list.first
    other = @hub.calls.outgoing(chat)
    other.time, other.state = call.time, "missed"
    first = Message.new(id: call.key, time: Time.at(call.time), text: "1", mine: true,
      sender: "Test", attachment: nil, reply_to: nil, unread: false, status: nil, actions: nil, voice_seconds: nil)
    items = [first, first.with(id: "2")]
    timeline = CallTimeline.new(@hub, chat)
    timeline.refresh(items)
    assert_equal 4, timeline.keys.uniq.size
    assert_equal [call, other, *items], timeline.rows
    labels = timeline.labels(%w[a b])
    assert_match(/Odebrane na innym urządzeniu/, labels.first)
    assert_match(/Połączenie głosowe bez odpowiedzi/, labels[1])
    assert_equal %w[a b], labels.last(2)
    @hub.define_singleton_method(:newest_first?) { true }
    assert timeline.refresh(items)
    assert_equal [items.last, first, other, call], timeline.rows
    assert_equal %w[b a], timeline.labels(%w[a b]).first(2)
    assert_equal 0, timeline.newest_index
    assert_equal 1, timeline.message_index(first.id)
    @hub.define_singleton_method(:newest_first?) { false }
    [chat.with(account: chat.account.with(id: "other")), chat.with(id: "other"),
      chat.with(account: BeeperWhatsAppAccount.new("whatsapp", chat.account.id, ""))].each do |wrong|
      unrelated = CallTimeline.new(@hub, wrong)
      unrelated.refresh(items)
      assert_equal items, unrelated.rows
    end
  end
end
