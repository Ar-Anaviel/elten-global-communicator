class MessageLimitsTest < Minitest::Test
  include Communicator

  def test_caption_limits_and_blank_text
    { "whatsapp" => 1024, "messenger" => 20_000 }.each do |network, limit|
      input = "🚲" * (limit / 2)
      assert MessageLimits.validate_caption!(network, input)
      assert_raises(MessageLimits::TooLong) { MessageLimits.validate_caption!(network, input + "x") }
      assert MessageLimits.validate_caption!(network, nil)
      assert MessageLimits.validate_caption!(network, "")
      ["\n\t", " ", "A\0B", "\xff".b, 3].each do |invalid|
        assert_equal :format, assert_raises(Failure) { MessageLimits.validate_caption!(network, invalid) }.reason
      end
    end
    assert MessageLimits.validate_caption!("telegram", "🚲" * 1024)
    assert_raises(MessageLimits::TooLong) { MessageLimits.validate_caption!("telegram", "🚲" * 1025) }
    client = Struct.new(:message_caption_limit).new(2048)
    assert MessageLimits.validate_caption!("telegram", "🚲" * 2048, client: client)
  end

  def test_meta_limits_include_surrogate_pairs
    { "whatsapp" => 65_536, "messenger" => 20_000 }.each do |network, limit|
      ["ą" * limit, "🚲" * (limit / 2), "遠" * (limit - 2) + "🚲"].each do |body|
        assert MessageLimits.validate!(network, body)
        failure = assert_raises(MessageLimits::TooLong) { MessageLimits.validate!(network, body + "a") }
        assert_equal :message_too_long, failure.reason
        assert_includes failure.hint, limit.to_s
      end
    end
  end

  def test_telegram_counts_codepoints_and_protects_the_tdlib_input_buffer
    body = "🚲" * 4096
    assert MessageLimits.validate!("telegram", body)
    assert_raises(MessageLimits::TooLong) { MessageLimits.validate!("telegram", body + "b") }
    client = Struct.new(:message_text_limit).new(16_384)
    assert MessageLimits.validate!("telegram", "🚲" * 8750, client: client)
    assert_raises(MessageLimits::TooLong) { MessageLimits.validate!("telegram", "🚲" * 8751, client: client) }
  end

  def test_invalid_or_empty_input_cannot_be_sent_as_text
    [nil, "", "\n\t", "x\0y", "\xff".b].each do |body|
      assert_equal :format, assert_raises(Failure) { MessageLimits.validate!("whatsapp", body) }.reason
    end
    assert MessageLimits.validate!("whatsapp", "", attachment: true)
  end

  def test_only_text_operations_have_room_for_worst_case_json_escaping
    { WhatsAppPipe => 65_536, MessengerPipe => 20_000 }.each do |type, limit|
      pipe = type.new(Host.new)
      text = "a" + "\x01" * (limit - 1)
      %w[send edit start_chat forward].each do |operation|
        frame = { "op" => operation, "text" => text }
        assert_equal text, JSON.parse(pipe.send(:encode, frame))["text"]
        assert pipe.send(:sensitive?, frame)
      end
      assert_raises(Failure) { pipe.send(:encode, { "op" => "info", "text" => text }) }
    end
    pipe = TelegramPipe.new(Host.new)
    %w[sendMessage sendMessageAlbum editMessageText].each do |operation|
      query = { "@type" => operation, "text" => "\x01" * 35_000 }
      frame = { "op" => "send", "query" => query }
      assert_equal query, JSON.parse(pipe.send(:encode, frame))["query"]
      assert pipe.send(:sensitive?, frame)
    end
  end

  def test_captioned_album_frames_are_sensitive_and_leave_the_original_budget_for_names
    { WhatsAppPipe => 1024, MessengerPipe => 20_000 }.each do |type, limit|
      pipe = type.new(Host.new)
      frame = { "op" => "album", "items" => [{ "name" => "a" * 65_420 }], "text" => "\x01" * limit }
      assert_equal frame, JSON.parse(pipe.send(:encode, frame))
      assert pipe.send(:sensitive?, frame)
      frame["items"].first["name"] << "b" * 100
      assert_raises(Failure) { pipe.send(:encode, frame) }
      assert_raises(Failure) { pipe.send(:encode, frame.except("text")) }
    end
  end
end

class TelegramAPITest
  def test_message_limits_read_only_the_tdlib_integer_option
    connect
    assert_equal 4096, @api.message_text_limit
    ["8192", 16_384].each do |limit|
      value = { "@type" => "optionValueInteger", "value" => limit }
      @pipe.event("updateOption", "name" => "message_text_length_max", "value" => value)
      @api.drain(@token)
      assert_equal limit.to_i, @api.message_text_limit
    end
    [0, -1, "999999999", nil, "1234.5", "1024a"].each do |invalid|
      @pipe.event("updateOption", "name" => "message_text_length_max",
        "value" => { "@type" => "optionValueInteger", "value" => invalid })
    end
    @pipe.event("updateOption", "name" => "message_text_length_max", "value" => { "@type" => "optionValueString", "value" => "777" })
    @pipe.event("updateOption", "name" => "message_caption_length_max", "value" => { "@type" => "optionValueInteger", "value" => "777" })
    @api.drain(@token)
    assert_equal 16_384, @api.message_text_limit
  end
end

class TelegramTest
  def test_message_limits_apply_to_send_and_edit_without_splitting
    @api.define_singleton_method(:message_text_limit) { 5000 }
    @api.messages[2].first["is_outgoing"] = true
    @api.properties["can_be_edited"] = true
    row = chat
    message = @client.history(row, nil, @token).items.last
    text = "🚲" * 5000
    assert_raises(MessageLimits::TooLong) { @client.send_text(row, text + "x", @token) }
    assert_raises(MessageLimits::TooLong) { @client.edit_message(row, message, text + "x", @token) }
    @client.send_text(row, text, @token)
    assert_equal text, @api.requests.last.dig("input_message_content", "text", "text")
    @client.edit_message(row, message, text, @token)
    assert_equal text, @client.history(row, nil, @token).items.last.text
    assert_equal 1, @api.methods_called.count("sendMessage")
    assert_equal 1, @api.methods_called.count("editMessageText")
  end
end

class WhatsAppTest
  def test_message_limits_cover_reply_and_edit_and_preserve_draft
    chat = connect
    @pipe.messages = [{ "id" => "m1", "time" => 1720000000, "text" => "Before", "mine" => true, "can_edit" => true }]
    message = @hub.history(chat).items.first
    body = "🚲" * 32_768
    @hub.save_draft(chat.key, body + "x")
    assert_raises(MessageLimits::TooLong) { @hub.send_text(chat, body + "x", reply_to: message.id) }
    assert_raises(MessageLimits::TooLong) { @hub.edit_message(chat, message, body + "x") }
    assert_equal body + "x", @hub.drafts[chat.key]
    @hub.send_text(chat, body, reply_to: message.id)
    @hub.edit_message(chat, message, body)
    assert_equal [body, body], @pipe.requests.filter_map { |row| row["text"] }
    assert_nil @hub.drafts[chat.key]
  end
end

class BeeperActionsTest < Minitest::Test
  def test_message_limits_use_the_current_chat_capability_for_send_and_edit
    text = "🚲" * 2500
    @caps["maxTextLength"] = 5000
    assert_raises(MessageLimits::TooLong) { @client.send_text(@chat, text + "x", @token) }
    assert_raises(MessageLimits::TooLong) { @client.edit_message(@chat, item, text + "x", @token) }
    assert_nil @api.write
    assert_empty @api.requests.filter_map { |_, body| body }
    @client.send_text(@chat, text, @token)
    assert_equal text, @api.requests.last[1]["text"]
    @client.edit_message(@chat, item, text, @token)
    assert_equal text, @api.write.last["text"]
    @caps["maxTextLength"] = 99_999
    assert_raises(MessageLimits::TooLong) { @client.send_text(@chat, "x" * 20_001, @token) }
    @caps["maxTextLength"] = "5000"
    assert_equal :format, assert_raises(Failure) { @client.send_text(@chat, text, @token) }.reason
  end
end

class ForwardingTest < Minitest::Test
  def test_message_limits_keep_the_multi_selection_when_a_message_is_too_long
    @pipe.messages.last["text"] = ("x " * 32_768) + "y"
    choose = proc do |form|
      list = form.fields.first
      list.selected[0] = true
      form.accept_button.press
      assert_match(/65536/, @screen.notice)
      assert_empty @pipe.forwards
      refute form.instance_variable_get(:@resumed)
      assert_equal [true, false, true], list.selected
      list.selected[2] = false
      form.accept_button.press
    end
    run_screen(choose) { |list| list.options_menu.choose(/^Wybierz wiadomości$/) }
    assert_equal ["first"], @pipe.forwards.map { |row| row["text"] }
  end

  def test_message_limits_block_an_oversized_later_item_before_sending_the_first
    @pipe.messages.last["text"] = "a" * 65_537
    messages = @hub.history(@chat).items
    assert_raises(MessageLimits::TooLong) { @hub.forward_messages(@chat, messages, @target) }
    assert_empty @pipe.forwards
    @pipe.messages.last["text"] = "a" * 65_536
    messages = @hub.history(@chat).items
    @hub.forward_messages(@chat, messages, @target)
    assert_equal @pipe.messages.map { |m| m["text"] }, @pipe.forwards.map { |row| row["text"] }
  end
end

class ConversationCommandsTest < Minitest::Test
  def test_message_limits_keep_the_editor_open_for_correction
    @hub.send_text(@chat, "Oryginał")
    screen = ThreadActionsTest::Screen.new(@hub, @view, @chat)
    text = "a" * MessageLimits::DEFAULTS.fetch(@chat.account.network)
    Form.steps = [proc do |form|
      list, editor = form.fields
      editor.set_text(text + "x")
      editor.enter(0x11)
      assert_equal text + "x", editor.message_text
      list.index = 2
      Form.steps << proc do |modal|
        field = modal.fields.first
        field.set_text(text + "x")
        field.enter(0x11)
        assert_equal text + "x", field.message_text
        refute modal.instance_variable_get(:@resumed)
        assert_equal "Oryginał", @hub.history(@chat).items.last.text
        field.set_text(text)
        field.enter(0x11)
      end
      list.options_menu.choose(/^Edytuj/)
      assert_equal text, @hub.history(@chat).items.last.text
      assert_equal text + "x", editor.message_text
      form.cancel_button.press
    end]
    screen.run
    assert_empty Form.steps
  end
end
