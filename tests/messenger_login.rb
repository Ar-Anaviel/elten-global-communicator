class MessengerLoginTest < Minitest::Test
  include Communicator

  class HubDouble
    attr_accessor :version, :connected, :direct, :saved, :needs_pin, :steps, :outcome
    attr_reader :answers, :pins, :attempts

    def initialize
      @version, @attempts = 0, 0
      @answers, @pins, @steps = [], [], []
      @direct = @outcome = true
      @connected = @saved = @needs_pin = false
    end

    def check_session = @version
    def messenger? = @connected
    def direct?(network) = network == "messenger" && @direct
    def saved_messenger? = @saved
    def ms_auto = true
    def messenger_needs_pin? = @needs_pin

    def connect_messenger
      @attempts += 1
      @steps.each_with_index do |step, index|
        answer = yield step
        return false unless answer
        @answers << answer
        if step["step"] == "browser"
          @steps = @steps.drop(index + 1)
          return false
        end
      end
      @connected = @outcome
    end

    def restore_messenger_history(pin) = @pins << pin.dup
  end

  class Login < Communicator::MessengerLogin
    attr_reader :fields, :notices, :inputs, :confirmations, :prompts

    def initialize(hub, screen)
      super
      @fields, @notices, @inputs, @confirmations, @prompts = [], [], [], [], []
    end

    def confirm(text)
      @prompts << text
      answer = @confirmations.shift
      answer.respond_to?(:call) ? answer.call : answer
    end

    def input_text(label, **options)
      @fields << [label, options]
      raise "Unexpected prompt" if @inputs.empty?
      input = @inputs.shift
      input.respond_to?(:call) ? input.call : input
    end

    def secret_input(label, max_length:)
      input_text(label, secret: true, max_length: max_length)
    end

    def alert(text) = @notices << text
  end

  def setup
    @hub = HubDouble.new
    @steps = []
    steps = @steps
    screen = Object.new
    screen.define_singleton_method(:messenger_verification) do |step|
      steps << step
      %w[device web].include?(step["kind"]) ? :check : "001234"
    end
    @login = Login.new(@hub, screen)
    Form.steps = []
  end

  def test_direct_and_consent_are_required
    @hub.direct = false
    @login.run
    assert_empty @login.prompts
    @hub.direct = true
    @login.confirmations << false
    @login.run
    assert_match(/nieoficjalny.*Meta.*klucze.*historię rozmów/, @login.prompts.first)
    assert_match(/zablokować konto.*na własną odpowiedzialność/, @login.prompts.first)
    assert_equal 1, @login.prompts.size
    assert_empty @login.fields
    assert_equal 0, @hub.attempts
  end

  def test_facebook_warning_precedes_connection_and_can_be_declined
    original = Programs.method(:platform_target)
    @hub.steps = [{ "step" => "credentials" }]
    MessengerBuild::DIGESTS.each_key do |target|
      Programs.define_singleton_method(:platform_target) { target }
      @login.prompts.clear
      @login.confirmations.push(true, false)
      @login.run
      assert_equal 2, @login.prompts.size, target
      assert_match(/Facebook.*próbę włamania.*przerwać połączenie.*e-mailem.*ponowne logowanie w EGK/, @login.prompts.last, target)
      assert_empty @login.fields, target
      assert_equal 0, @hub.attempts, target
    end
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_account_change_at_facebook_warning_stops_the_login
    @login.confirmations.push(true, proc { @hub.version += 1; true })
    @login.run
    assert_empty @login.confirmations
    assert_empty @login.fields
    assert_equal 0, @hub.attempts
  end

  def test_credential_fields_and_second_factor
    @hub.steps = [{ "step" => "credentials" }, { "step" => "method", "methods" => %w[unknown email device sms totp whatsapp] },
      { "step" => "code", "channel" => "email" }]
    @login.confirmations.push(true, true)
    user, password = +" sample@example.test ", +" secret test "
    @login.inputs.push(user, password)
    Form.steps << proc do |form|
      list = form.fields.first
      assert_equal 5, list.options.size
      list.index = list.options.index("Kod z e-maila")
      list.trigger(:select)
    end
    @login.run
    assert_equal [{ "username" => "sample@example.test", "password" => " secret test " }, "email", "001234"], @hub.answers
    assert @login.fields.last.last[:secret]
    assert @login.fields.first.last[:escapable]
    assert_empty user
    assert_empty password
    assert_equal [{ "kind" => "otp", "channel" => "email" }], @steps
    refute_includes (@login.notices + @login.prompts).join, "secret test"
  end

  def test_credentials_cancel_and_session_change
    @hub.steps = [{ "step" => "credentials" }]
    @login.confirmations.push(true, true, true, true)
    @login.inputs.push(+"name", nil)
    @login.run
    assert_empty @hub.answers
    password = +"dummy"
    @login.inputs.push(+"name", proc { @hub.version += 1; password })
    @login.run
    assert_empty password
    assert_empty @hub.answers
    refute @hub.connected
    assert_equal 2, @login.prompts.grep(/próbę włamania/).size
  end

  def test_phone_number_is_explained_before_asking_for_a_password
    @hub.steps = [{ "step" => "credentials" }]
    @login.confirmations.push(true, true)
    number = +"+48 000 123 000"
    @login.inputs.push(number, +"abc", +"password")
    @login.run
    assert_empty number
    assert_match(/nie obsługuje logowania numerem telefonu/, @login.notices.first)
    assert_equal ["Facebook. E-mail lub nazwa użytkownika"] * 2 + ["Hasło do Facebooka"], @login.fields.map(&:first)
    assert_equal [{ "username" => "abc", "password" => "password" }], @hub.answers
    assert_equal 1, @hub.attempts
  end

  def test_invalid_local_input_stays_in_login_and_escape_stops
    log = Diagnostics.new
    @hub.define_singleton_method(:diagnostics) { log }
    @hub.steps = [{ "step" => "credentials" }]
    @login.confirmations.push(true, true)
    @login.inputs.push(+" ", +"bad:name", +"abc", +"", nil)
    @login.run
    assert_empty @hub.answers
    assert_empty @login.inputs
    assert_equal 1, @hub.attempts
    assert_equal 3, @login.notices.length
    refute @hub.connected
    report = log.report
    assert_includes report, "point=auth_validation auth_field=login auth_issue=invalid_format"
    assert_includes report, "point=auth_validation auth_field=password auth_issue=empty"
    assert_includes report, "result=cancelled point=auth_dialog auth_field=login"
    assert_equal 1, report.scan(/ trace=\S+/).uniq.size
    refute_match(/bad:name|point=auth_submit|attempts=|count=/, report)
  end

  def test_saved_session_uses_no_password_and_pin_can_be_deferred
    @hub.saved = @hub.needs_pin = true
    @login.confirmations.push(true, false)
    @login.run
    assert_match(/Wznowić/, @login.prompts.first)
    assert_match(/Przywrócić starsze wiadomości/, @login.prompts.last)
    refute_match(/próbę włamania/, @login.prompts.join)
    refute_match(/odpowiedzialność|zablokować konto/, @login.prompts.first)
    assert_empty @login.fields
    assert_empty @hub.pins
    assert @hub.connected
    pin = +"012345"
    @login.inputs << pin
    @login.restore_history
    assert_equal ["012345"], @hub.pins
    assert @login.fields.last.last[:secret]
    assert_empty pin
  end

  def test_invalid_or_cancelled_pin_never_attempts_restore
    log = Diagnostics.new
    @hub.define_singleton_method(:diagnostics) { log }
    @hub.needs_pin = true
    @login.restore_history
    assert_empty @login.fields
    @hub.connected = true
    @login.inputs.push(+"123", nil, proc { @hub.version += 1; +"123456" })
    3.times { @login.restore_history }
    assert_empty @hub.pins
    report = log.report
    assert_includes report, "point=auth_validation auth_field=pin auth_issue=invalid_format"
    assert_includes report, "result=cancelled point=auth_dialog auth_field=pin"
    assert_includes report, "result=session_changed point=auth_dialog auth_field=pin"
    refute_includes report, "point=auth_submit"
  end

  def test_meta_restrictions_keep_the_saved_session
    @hub.saved = true
    @hub.define_singleton_method(:connected_network?) { |_| false }
    @hub.define_singleton_method(:waiting_to_resume?) { |_| false }
    @hub.define_singleton_method(:resuming_messenger?) { false }
    view = Object.new.extend(ConnectionStatus)
    view.instance_variable_set(:@hub, @hub)
    pipe = MessengerPipe.new(nil)
    { account_suspended: /zawies/i, sms_unavailable: /SMS/, rate_limited: /Zbyt wiele prób/ }.each do |reason, explanation|
      assert_equal reason, pipe.send(:failure_reply, "error" => reason.to_s)
      assert_match explanation, view.brief_status("messenger", reason)
      message = view.connection_error("messenger", reason)
      assert_match explanation, message
      refute_match(/usuń|wygas/i, message)
    end
  end

  def test_restore_errors_do_not_repeat_or_echo_the_pin
    @hub.connected = @hub.needs_pin = true
    @hub.define_singleton_method(:connected_network?) { |_| true }
    view = Object.new.extend(ConnectionStatus)
    view.instance_variable_set(:@hub, @hub)
    @login.instance_variable_set(:@view, view)
    pipe = MessengerPipe.new(nil)
    [
      ["history_pin", 1, /Nieprawidłowy PIN.*jedna próba/],
      ["history_pin", 0, /Nie masz już prób.*na połączonym urządzeniu/],
      ["history_failed", 3, /Nie udało się.*3/],
      ["history_missing", nil, /nie znalazł kopii/],
      ["history_unavailable", nil, /niedostępne/],
      ["history_failed", "unknown", /Nie udało się/]
    ].each do |code, remaining, pattern|
      failure = pipe.send(:failure_reply, "error" => code, "attempts_remaining" => remaining)
      @hub.define_singleton_method(:restore_messenger_history) { |_| raise failure }
      input = +"012345"
      @login.inputs << input
      @login.restore_history
      assert_empty input
      assert_empty @login.inputs
      notice = @login.notices.last
      assert_match pattern, notice
      refute_match(/012345|unknown/, notice)
      refute_match(/prób/i, notice) unless remaining.is_a?(Integer)
      assert @hub.connected
    end
  end

  def test_device_check_and_browser_retry_are_separate
    @hub.steps = [{ "step" => "device", "number" => "07" }, { "step" => "browser" }]
    @hub.steps << { "step" => "credentials" }
    @login.inputs << nil
    @login.confirmations.push(true, true)
    @login.run
    assert_equal [:check, :check], @hub.answers
    assert_equal "07", @steps.first["number"]
    assert_equal "web", @steps.last["kind"]
    assert_equal 2, @hub.attempts
    assert_equal 2, @login.prompts.size
    assert_empty @login.notices
    assert_empty @login.inputs
  end

  def test_decline_stale_credentials_and_unsupported_methods
    @hub.saved = true
    @hub.steps = [{ "step" => "credentials" }]
    @login.confirmations.push(true, true)
    assert_equal :expired, assert_raises(Failure) { @login.run }.reason
    @hub.steps = [{ "step" => "method", "methods" => ["unknown"] }]
    assert_equal :unsupported, assert_raises(Failure) { @login.run }.reason
    assert_empty @login.inputs
    assert_empty @hub.answers
  end
end
