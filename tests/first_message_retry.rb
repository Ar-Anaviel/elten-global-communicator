class NewConversationTest
  def test_too_long_first_message_does_not_consume_recipient
    connect
    person = @hub.search_contacts("whatsapp", "+12025550143").first
    assert_raises(MessageLimits::TooLong) { @hub.start_chat(person, "a" * 65_537) }
    @hub.start_chat(person, "Krócej")
    assert_equal "Krócej", @pipe.sent
  end

  def test_first_message_can_be_corrected_in_place_before_confirmation
    connect
    @dialog.approve = true
    body = "🚲" * 32_768
    Form.steps = [proc do |form|
      editor, send = form.fields
      editor.set_text(body + "x")
      send.press
      assert_nil @dialog.prompts
      assert_match(/65536/, @dialog.feedback)
      assert_nil @pipe.sent
      refute form.instance_variable_get(:@resumed)
      assert_equal body + "x", editor.message_text
      assert_same editor, form.fields[form.index]
      editor.set_text(body)
      editor.enter(0x11)
    end, proc { |form| form.cancel_button.press }]
    @dialog.run
    assert_empty Form.steps
    assert_equal body, @pipe.sent
    report = @hub.diagnostics.report
    assert_match(/result=message_too_long point=send_check .*action=new_chat/, report)
    assert_match(/point=send_result action=new_chat accepted=true/, report)
    refute_match(/🚲|12025550143/, report)
    assert_equal 1, @pipe.requests.count { |row| row["op"] == "start_chat" }
  end

  def test_unknown_first_send_keeps_text_without_resubmitting_even_from_the_old_button
    connect
    @pipe.uncertain = true
    @dialog.approve = true
    field = nil
    Form.steps = [proc do |form|
      field, send = form.fields
      field.set_text("Mój tekst")
      send.press
      assert_match(/potwierdzić wyniku/, @dialog.feedback)
      assert_equal [field, form.cancel_button], form.fields
      assert_same field, form.fields[form.index]
      refute form.instance_variable_get(:@resumed)
      assert_equal "Mój tekst", field.message_text
      field.enter(0x11)
      send.press
      assert_equal 1, @dialog.prompts.size
      @dialog.approve = false
      form.cancel_button.press
      refute form.instance_variable_get(:@resumed)
      assert_equal "Mój tekst", field.message_text
      @dialog.approve = true
      form.cancel_button.press
    end]
    @dialog.run
    assert_equal 1, @pipe.requests.count { |row| row["op"] == "start_chat" }
    assert_empty field.message_text
    assert_empty @hub.drafts
    refute_includes @hub.diagnostics.report + @host.state.inspect, "Mój tekst"
  end

  def test_a_replaced_selection_during_confirmation_never_rebinds_by_name_or_identical_token
    connect
    hub = @hub
    confirmations = 0
    @dialog.define_singleton_method(:confirm) do |_|
      confirmations += 1
      hub.search_contacts("whatsapp", "+12025550143") if confirmations == 1
      true
    end
    Form.steps = [proc do |form|
      field, send = form.fields
      field.set_text("Zachowaj")
      send.press
      assert_match(/potwierdzić odbiorcy/, @dialog.feedback)
      refute form.instance_variable_get(:@resumed)
      assert_equal "Zachowaj", field.message_text
      send.press
      field.enter(0x11)
      assert_equal 1, confirmations
      form.cancel_button.press
    end]
    @dialog.run
    assert_nil @pipe.sent
    assert_equal 2, @pipe.requests.count { |row| row["op"] == "probe_phone" }
  end

  def test_a_new_session_cannot_see_or_retry_the_previous_message
    connect
    @dialog.define_singleton_method(:confirm) do |_|
      Session.token = "different"
      true
    end
    field = nil
    Form.steps = [proc do |form|
      field = form.fields.first
      field.set_text("Prywatna treść")
      field.enter(0x11)
    end]
    @dialog.run
    assert_empty field.message_text
    assert_empty @hub.drafts
    assert_nil @pipe.sent
  end
end
