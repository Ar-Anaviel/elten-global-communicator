class SecretInputTest < Minitest::Test
  include Communicator
  include Communicator::SecretInput

  # Capture the exact strings the native EditBox would pass to NVDA, its
  # event listeners and its undo stack. Don't use a real keyboard or NVDA.
  class NativeField < Communicator::EditBox
    attr_reader :updates
    attr_accessor :paste_value

    def paste = einsert(paste_value)

    def initialize
      super("Test", text: +"", type: Communicator::EditBox::Flags::Password, max_length: 6)
      @updates = []
    end

    def einsert(value, at, undo)
      @updates << [:insert, value, undo]
      @text.insert(at, value)
      @index = @check = at + value.length
    end

    def edelete(first, last, undo)
      @updates << [:delete, @text.slice!(first..last), undo]
      @index = @check = first
    end

    def espeech(value) = @updates << [:speech, value, false]
  end

  def test_rejected_pastes_and_edits_do_not_record_order_or_number_of_attempts
    field = NativeField.new.extend(MaskedInput)
    field.einsert("masked")
    field.einsert("overflow")
    field.paste_value = "forbidden\n"
    8.times { field.paste }
    field.paste_value = "too-long"
    field.paste
    field.einsert("\xff".b.force_encoding("UTF-8"))
    assert_equal [[:paste, :control], [:paste, :limit], [:entry, :encoding], [:entry, :limit]],
      field.enum_for(:each_rejection).to_a
    assert_equal "masked", field.take_secret
    assert_equal [[:insert, "******", false]], field.updates
  end

  def test_empty_paste_is_distinct_from_empty_typing_and_does_not_replace_the_selection
    field = NativeField.new.extend(MaskedInput)
    field.einsert("secret")
    field.check = 0
    field.einsert("")
    assert_empty field.enum_for(:each_rejection).to_a
    field.paste_value = ""
    3.times { field.paste }
    assert_equal [[:paste, :empty]], field.enum_for(:each_rejection).to_a
    assert_equal "secret", field.take_secret
    assert_equal [[:insert, "******", false]], field.updates
  end

  def test_rejection_trace_is_deferred_to_form_close_and_contains_only_categories
    log = Diagnostics.new
    @hub = Struct.new(:diagnostics, :check_session).new(log, 1)
    Form.steps = [proc do |form|
      field = form.fields.first
      4.times { field.einsert("secret-fragment\n") }
      field.einsert("secret-overflow")
      assert_empty log.report.lines.grep(/point=auth_input/)
      form.cancel_button.press
    end]
    assert_nil auth_secret("beeper", :token, 1, "private-label", max_length: 6)
    report = log.report
    assert_equal 2, report.scan("point=auth_input").size
    assert_match(/module=beeper .*point=auth_input auth_field=token auth_issue=control auth_source=entry/, report)
    assert_includes report, "auth_field=token auth_issue=limit"
    assert_includes report, "result=cancelled point=auth_dialog auth_field=token"
    refute_match(/secret-fragment|secret-overflow|private-label|count=|attempts=|size_bucket=|duration_ms=/, report)
  end

  def test_auth_failure_is_attributed_to_field_without_exception_message_or_path
    log = Diagnostics.new
    @hub = Struct.new(:diagnostics, :check_session).new(log, 1)
    assert_raises(IOError) do
      auth_flow("telegram") do
        auth_input("telegram", :phone, 1) { raise IOError, "private-login C:/private/data" }
      end
    end
    report = log.report
    assert_match(/result=error point=auth_dialog auth_field=phone .*exception=IOError/, report)
    assert_equal 1, report.scan(/ trace=\S+/).uniq.size
    refute_match(/private-login|private\/data/, report)
    assert_nil Diagnostics.current
  end

  def test_interrupted_confirmation_preserves_the_field_and_stops_before_submit
    log = Diagnostics.new
    @hub = Struct.new(:diagnostics, :check_session).new(log, 1)
    define_singleton_method(:confirm) { |_| raise Failure.new(:interrupted) }
    assert_raises(Failure) { auth_confirm("messenger", :warning, "private-prompt", 1) }
    assert_includes log.report, "result=interrupted point=auth_dialog auth_field=warning"
    refute_match(/private-prompt|point=auth_submit/, log.report)
  end

  def test_native_field_receives_only_masks_during_typing_paste_and_selection
    field = NativeField.new.extend(MaskedInput)
    field.einsert("ą")
    field.espeech("ą")
    field.einsert("ab🤫cd")
    assert_equal "******", field.text
    field.index, field.check = 4, 1
    field.einsert("Xy")
    field.edelete(3, 3)
    field.einsert("overflow")
    field.einsert("!\n")
    assert_equal "****", field.text
    field.updates.each do |_, text, undo|
      assert_match(/\A\*+\z/, text)
      refute undo
    end
    assert_equal "ąXyd", field.take_secret
    assert_empty field.take_secret
    menu = TestMenu.new
    field.context(menu)
    assert_equal ["v"], menu.shortcuts.keys
  end

  def test_native_password_form_releases_data_on_cancel_errors_and_both_accept_paths
    [:cancel, :exception, :enter, :button].each do |action|
      buffer = +"synthetic"
      Form.steps = [proc do |form|
        field = form.fields.first
        assert_kind_of MaskedInput, field
        assert_equal EditBox::Flags::Password, field.type
        assert_equal 32, field.max_length
        field.instance_variable_set(:@secret, buffer)
        refute_includes field.inspect, buffer
        case action
        when :exception then raise Failure.new(:interrupted)
        when :cancel then form.cancel_button.press
        when :enter then field.trigger(:select)
        when :button then form.accept_button.press
        end
      end]
      if action == :exception
        assert_raises(Failure) { secret_input("Test", max_length: 32) }
      elsif action == :cancel
        assert_nil secret_input("Test", max_length: 32)
      else
        value = secret_input("Test", max_length: 32)
        assert_same buffer, value
        Secrets.erase(value)
      end
      assert_empty buffer
    end
  end

  def test_bad_telegram_hash_is_erased_before_a_request_exists
    hub = Object.new
    log = Diagnostics.new
    hub.define_singleton_method(:diagnostics) { log }
    hub.define_singleton_method(:check_session) { 1 }
    login = TelegramLogin.new(hub)
    id, hash = +"5", +"invalid-hash"
    login.define_singleton_method(:input_text) { |*, **| id }
    login.define_singleton_method(:secret_input) { |*, **| hash }
    assert_equal :format, assert_raises(Failure) { login.send(:ask, :td_parameters, 1) }.reason
    assert_empty hash
    assert_empty id
    assert_match(/result=format point=auth_validation auth_field=api_hash auth_issue=invalid_format/, log.report)
    refute_includes log.report, "invalid-hash"
    refute_includes log.report, "point=auth_submit"
  end
end
