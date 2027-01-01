class ForwardingTest < Minitest::Test
  include Communicator

  class Pipe < WhatsAppTest::Pipe
    attr_accessor :reject, :before_info, :fail_at, :change_target
    attr_reader :forwards

    def initialize
      super
      @forwards = []
      @messages = %w[first second third].each_with_index.map do |body, i|
        { "id" => "m#{i + 1}", "time" => 1720000000 + i, "sender" => "Ala", "text" => body, "mine" => false,
          "forwardable" => true, "forward_token" => i.to_s * 32 }
      end
    end

    def call(data, token, **options)
      token.raise_if_cancelled!
      case data.fetch("op")
      when "snapshot"
        result = super
        result["items"] << { "id" => "target", "title" => "Zespół", "group" => true, "time" => 1720000001, "unread" => 0 }
        result
      when "info"
        @requests << data
        @before_info&.call(data)
        item = @messages.find { |row| row["id"] == data["id"] }
        raise Communicator::Failure.new(:unavailable) unless item
        { "message" => item.merge("forwardable" => item["id"] != @reject) }
      when "forward"
        @requests << data
        @forwards << data
        raise Communicator::Failure.new(:uncertain) if @fail_at == @forwards.size
        @change_target&.call
        { "id" => "new-#{@forwards.size}" }
      else super
      end
    end
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @hub.configure(["whatsapp"], false, true, newest_first: false)
    @pipe = Pipe.new
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
    @chat = @hub.inbox.visible.find { |row| row.id == "test-thread" }
    @target = @hub.inbox.visible.find { |row| row.id == "target" }
    @items = @hub.history(@chat).items
    @screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    @screen.choice = 0
    questions = @questions = []
    @screen.define_singleton_method(:confirm) { |prompt| questions << prompt; true }
  end

  def run_screen(*steps, &block)
    Form.steps = [proc do |form|
      block.call(*form.fields.first(2))
      form.cancel_button.press
    end, *steps]
    @screen.run
    assert_empty Form.steps
  end

  def test_forward_checks_write_access_on_the_destination_not_the_source
    source = @chat.with(readonly: true)
    @hub.inbox.chats[source.key] = source
    result = @hub.forward_messages(source, @items.take(1), @target)
    assert_equal [@items.first.id], result.accepted
    assert_equal [@target.id], @pipe.forwards.map { |request| request["target"] }
    @hub.inbox.chats[@target.key] = @target.with(readonly: true)
    assert_raises(Failure) { @hub.forward_messages(source, @items.take(1), @target) }
    assert_equal 1, @pipe.forwards.size
  end

  def test_forward_a_single_message_with_a_group_and_preserve_both_drafts
    @hub.save_draft(@target.key, "Unrelated")
    run_screen do |list, edit|
      edit.set_text("Source")
      list.index = 1
      list.options_menu.choose(/^Przekaż wiadomość$/)
      assert_equal 1, list.index
      assert_equal ["Grupa. Zespół, WhatsApp"], @screen.matches
      assert_match(/Zespół/, @questions.fetch(0))
      assert_equal "Przekazano.", @screen.notice
    end
    assert_equal "Source", @hub.drafts[@chat.key]
    assert_equal "Unrelated", @hub.drafts[@target.key]
    assert_equal @target.key, @hub.inbox.visible.first.key
    assert_equal [{ "op" => "forward", "chat" => @chat.id, "id" => "m2", "target" => @target.id, "text" => "second",
      "forward_token" => "1" * 32 }], @pipe.forwards
    refute @pipe.requests.any? { |request| request["op"] == "send" }
    refute_includes @hub.diagnostics.report, "second"
    refute_includes @hub.diagnostics.report, "1" * 32
  end

  def test_multiple_selection_stays_in_display_order_when_new_message_arrives
    select = proc do |form|
      list = form.fields.first
      tips = list.instance_variable_get(:@tips).join(" ")
      assert_includes tips, "Tab"
      refute_includes tips, "Delete"
      assert_equal [false, false, true], list.selected
      assert_equal 2, list.index
      list.selected[0] = true
      @screen.send(:update_history, Page.new(@items + [@items.last.with(id: "m4", text: "Later")], nil))
      assert_equal %w[m1 m2 m3], list.keys
      form.accept_button.press
    end
    run_screen(select) { |list| list.options_menu.choose(/^Wybierz wiadomości$/) }
    assert_equal %w[m1 m3], @pipe.forwards.map { |request| request["id"] }
    assert_match(/2/, @questions.fetch(0))
    assert_equal 1, @questions.size
  end

  def test_f1_in_read_only_thread_omits_reply_and_recording
    chat = @chat.with(readonly: true)
    @hub.inbox.chats[chat.key] = chat
    @screen = ThreadActionsTest::Screen.new(@hub, @view, chat)
    run_screen do |list|
      tips = list.instance_variable_get(:@tips).join(" ")
      assert_includes tips, "CTRL+U"
      refute_includes tips, "CTRL+O"
      refute_includes tips, "CTRL+Shift+R"
    end
  end

  def test_newest_first_selects_by_visible_id_and_forwards_in_chronological_order
    @hub.define_singleton_method(:newest_first?) { true }
    choose = proc do |form|
      list = form.fields.first
      assert_equal %w[m3 m2 m1], list.keys
      assert_equal [true, false, false], list.selected
      assert_equal 0, list.index
      assert_includes list.options.first, @items.last.text
      list.selected[2] = true
      form.accept_button.press
    end
    run_screen(choose) { |list| list.options_menu.choose(/^Wybierz wiadomości$/) }
    assert_equal %w[m1 m3], @pipe.forwards.map { |request| request["id"] }
  end

  def test_cancelling_selection_recipient_or_confirmation_never_sends
    choose = proc do |form|
      list = form.fields.first
      list.selected.fill(false)
      form.accept_button.press
      assert_match(/co najmniej/, @screen.notice)
      list.selected[1] = true
      @screen.choice = -1
      form.accept_button.press
      assert list.selected[1]
      @screen.choice = 0
      @screen.define_singleton_method(:confirm) { |_| false }
      form.accept_button.press
      assert list.selected[1]
      form.cancel_button.press
    end
    run_screen(choose) { |list| list.options_menu.choose(/^Wybierz wiadomości$/) }
    assert_empty @pipe.forwards
  end

  def test_all_selected_messages_are_preflighted_before_the_first_send
    @pipe.reject = "m3"
    assert_equal :denied, assert_raises(Failure) { @hub.forward_messages(@chat, @items, @target) }.reason
    @pipe.reject = nil
    @pipe.messages[1]["forward_token"] = "f" * 32
    assert_equal :unavailable, assert_raises(Failure) { @hub.forward_messages(@chat, @items, @target) }.reason
    @pipe.messages.pop
    assert_raises(Failure) { @hub.forward_messages(@chat, [@items.first, @items.last], @target) }
    assert_empty @pipe.forwards
  end

  def test_cancel_after_user_confirms_changed_content_or_changed_destination
    screen, items, hub, target = @screen, @items, @hub, @target
    @screen.define_singleton_method(:confirm) do |_|
      screen.send(:update_history, Page.new(items[0..1] + [items.last.with(text: "Edited")], nil))
      true
    end
    run_screen { |list| list.options_menu.choose(/^Przekaż wiadomość$/) }
    @screen.define_singleton_method(:confirm) { |_| hub.inbox.hide(target.key, true); true }
    run_screen { |list| list.options_menu.choose(/^Przekaż wiadomość$/) }
    assert_empty @pipe.forwards
  end

  def test_stops_after_first_unconfirmed_operation_and_does_not_repeat
    @pipe.fail_at = 2
    result = @hub.forward_messages(@chat, @items, @target)
    assert_equal ["m1"], result.accepted
    assert_equal :uncertain, result.reason
    assert_equal %w[m1 m2], @pipe.forwards.map { |request| request["id"] }
  end

  def test_destination_hidden_between_sends_stops_the_batch
    @pipe.change_target = proc { @hub.inbox.hide(@target.key, true) }
    result = @hub.forward_messages(@chat, @items, @target)
    assert_equal ["m1"], result.accepted
    assert_equal :unavailable, result.reason
    assert_equal 1, @pipe.forwards.size
  end

  def test_blocked_messages_and_unrelated_destinations
    [@items.first.with(forwardable: false), @items.first.with(status: "PENDING"), @items.first.with(status: "FAIL_RETRIABLE")].each do |item|
      refute @hub.forwardable?(@chat, item)
    end
    assert_raises(Failure) { @hub.forward_messages(@chat, [@items.first] * 2, @target) }
    assert_raises(Failure) { @hub.forward_messages(@chat, @items, @chat) }
    other = @target.with(account: @target.account.with(id: "elsewhere"))
    @hub.inbox.chats[other.key] = other
    assert_raises(Failure) { @hub.forward_messages(@chat, @items, other) }
    @hub.inbox.chats[@target.key] = @target.with(readonly: true)
    assert_empty @hub.forward_destinations(@chat)
    assert_empty @pipe.forwards
  end

  def test_forward_destinations_exclude_other_services
    @hub.disconnect
    @hub.configure(NETWORKS.keys, false, false)
    Communicator::FixtureClient.connect(@hub)
    chat = @hub.inbox.visible.find { |entry| entry.account.network == "telegram" }
    assert_equal ["telegram"], @hub.forward_destinations(chat).map { |entry| entry.account.network }
    target = @hub.forward_destinations(chat).first
    items = @hub.history(chat).items
    result = @hub.forward_messages(chat, items, target)
    assert_equal items.map(&:id), result.accepted
    assert_equal items.map(&:text), @hub.history(target).items.last(items.size).map(&:text)
    assert_empty @pipe.forwards
  end

  def test_both_target_changes_and_session_end_cancel_before_transmission
    @pipe.before_info = proc { @hub.inbox.chats[@target.key] = @target.with(title: "Renamed") }
    assert_raises(Failure) { @hub.forward_messages(@chat, @items, @target) }
    assert_empty @pipe.forwards
    @hub.inbox.chats[@target.key] = @target
    @pipe.before_info = nil
    @screen.define_singleton_method(:confirm) { |_| Session.token = "new session"; true }
    run_screen { |list| list.options_menu.choose(/^Przekaż wiadomość$/) }
    assert_empty @pipe.forwards
  end

  def test_old_attachments_without_forward_permissions_are_excluded_and_never_resent_as_text
    @pipe.messages[1].merge!("attachment" => true, "forwardable" => false, "text" => "Private caption")
    choose = proc do |form|
      list = form.fields.first
      assert_equal %w[m1 m3], list.keys
      refute list.selected.any?
      form.cancel_button.press
    end
    run_screen(choose) do |list|
      list.index = 1
      refute list.options_menu.options.key?("Przekaż wiadomość")
      list.options_menu.choose(/^Wybierz wiadomości$/)
    end
    assert_empty @pipe.forwards
  end

  def test_forwarding_rejects_case_only_differences_before_asking_for_confirmation
    other = @target.with(id: "other", title: @target.title.upcase)
    @hub.inbox.chats[other.key] = other
    run_screen { |list| list.options_menu.choose(/^Przekaż wiadomość$/) }
    assert_match(/samą nazwę/, @screen.notice)
    assert_empty @questions
    assert_empty @pipe.forwards
  end

  def test_message_selection_preserves_the_ampersand_in_the_message
    @pipe.messages.last["text"] = "A&B"
    select = proc do |form|
      list = form.fields.first
      assert_includes list.option_plain_text(list.index), "A&B"
      form.cancel_button.press
    end
    run_screen(select) { |list| list.options_menu.choose(/^Wybierz wiadomości$/) }
    assert_empty @pipe.forwards
  end

  def test_no_accidental_choice_when_two_destinations_have_the_same_name
    other = @target.with(id: "other")
    @hub.inbox.chats[other.key] = other
    run_screen { |list| list.options_menu.choose(/^Przekaż wiadomość$/) }
    assert_match(/samą nazwę/, @screen.notice)
    assert_empty @questions
    assert_empty @pipe.forwards
  end
end

class MessengerProbeTest
  def test_message_forwarding_never_switches_encryption_or_uses_copy
    pipe = login_with("device")
    pipe.message.merge!("forwardable" => true, "forward_token" => "3" * 32)
    protection = { "chat" => true, "group" => true, "plain" => false, "unknown" => nil }
    pipe.define_singleton_method(:call) do |request, token, **options|
      if request["op"] == "forward"
        @requests << request
        next { "id" => request.fetch("id") }
      end
      result = super(request, token, **options)
      if request["op"] == "snapshot"
        result["items"] = protection.map do |id, e2ee|
          result["items"].first.merge("id" => id, "title" => "Group #{id}", "e2ee" => e2ee, "group" => id == "group")
        end
      end
      result
    end
    @hub.refresh
    chat = @hub.inbox.chats.values.find { |item| item.id == "chat" }
    items = @hub.history(chat).items.select { |item| item.id == "recent" }
    targets = @hub.forward_destinations(chat)
    assert_equal ["group"], targets.map(&:id)
    assert_equal ["recent"], @hub.forward_messages(chat, items, targets.first).accepted
    forwards = pipe.requests.select { |request| request["op"] == "forward" }
    assert_equal 1, forwards.size
    assert_equal ["chat", "group", "recent", true, "3" * 32], forwards.first.values_at("chat", "target", "id", "e2ee", "forward_token")
    refute forwards.first.key?("reply_to")
    protection["group"] = false
    @hub.refresh
    assert_raises(Failure) { @hub.forward_messages(chat, items, targets.first) }
    refute pipe.requests.any? { |request| request["op"] == "send" }
    assert_equal 1, pipe.requests.count { |request| request["op"] == "forward" }
  end
end
