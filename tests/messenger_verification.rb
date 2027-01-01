require_relative "../src/lib/communicator/messenger_verification"

module Communicator::EditBox::Flags
  Password = 4 unless const_defined?(:Password, false)
end

class MessengerVerificationTest < Minitest::Test
  include Communicator

  class Screen < Communicator::View
    attr_reader :urls, :prompts, :alerts, :confirmations, :inputs
    attr_accessor :allow, :opening

    def initialize(host)
      super
      @urls, @prompts, @alerts, @confirmations, @inputs = [], [], [], [], []
      @opening = true
    end

    def input_text(prompt, **options)
      @prompts << [prompt, options]
      raise "Unexpected input" if @inputs.empty?
      input = @inputs.shift
      input.respond_to?(:call) ? input.call : input
    end

    def secret_input(label, max_length:)
      input_text(label, secret: true, max_length: max_length)
    end

    def alert(message) = @alerts << message

    def confirm(text)
      @confirmations << text
      @allow
    end

    def platform_open_url(url)
      @urls << url
      @opening
    end
  end

  def setup
    Session.token = "sample-session"
    host = Host.new
    host.hub = Hub.new(host)
    @view = Screen.new(host)
    Form.steps = []
  end

  def verify(kind, **fields)
    @view.messenger_verification({ "kind" => kind }.merge(fields.transform_keys(&:to_s)))
  end

  def select_option(pattern)
    Form.steps << proc do |form|
      list = form.fields.first
      list.index = list.options.index { |text| text.match?(pattern) } || raise("Missing item")
      list.trigger(:select)
    end
  end

  def test_device_number_display_and_cleanup
    info = nil
    Form.steps << proc do |form|
      info = form.fields.first
      assert_equal EditBox::Flags::ReadOnly, info.type
      assert_equal "042", info.text
      assert_equal "Sprawdź potwierdzenie", form.accept_button.label
      assert_equal 3, form.fields.size
      form.accept_button.press
    end
    assert_equal :check, verify("device", number: "042")
    assert_empty info.text
    assert_empty @view.urls
  end

  def test_device_cancel
    Form.steps << proc do |form|
      assert_equal "42", form.fields.first.text
      form.cancel_button.press
    end
    assert_nil verify("device", number: 42)
  end

  def test_number_choice_requires_distinct_values_and_explicit_selection
    select_option(/^42$/)
    assert_equal "42", verify("choice", choices: [19, "42", 73])
    Form.steps << proc { |form| form.cancel_button.press }
    assert_nil verify("choice", choices: %w[41 42])
    [nil, [], [9], [42, "42"], ["42", "unsafe"]].each do |choices|
      assert_equal :format, assert_raises(Failure) { verify("choice", choices: choices) }.reason
    end
    assert_raises(Failure) { verify("device", number: "42\n") }
  end

  def test_password_code_channels_and_cancel
    { "totp" => /aplikacji/, "sms" => /SMS/, "whatsapp" => /WhatsApp/, "unknown" => /weryfikacyjny/ }.each do |channel, label|
      raw = +"014293"
      @view.inputs << raw
      assert_equal "014293", verify("otp", channel: channel)
      prompt, options = @view.prompts.last
      assert_match label, prompt
      assert options[:secret]
      assert_equal 10, options[:max_length]
      assert_empty raw
    end
    @view.inputs << nil
    assert_nil verify("otp")
    assert_empty @view.urls
  end

  def test_short_code_is_discarded_before_retry
    raw = +"123"
    @view.inputs.push(raw, +"123456")
    assert_equal "123456", verify("otp")
    assert_empty raw
    refute_includes @view.alerts.join, "123"
  end

  def test_email_opens_only_requested_client_and_keeps_code_out_of_url
    select_option(/domyślny/)
    select_option(/Wpisz/)
    @view.inputs << +"572342"
    assert_equal "572342", verify("email")
    assert_equal ["mailto:"], @view.urls
    assert_empty @view.confirmations
  end

  def test_webmail_picker_escape_and_explicit_choice
    select_option(/przeglądarce/)
    Form.steps << proc { |form| form.cancel_button.press }
    select_option(/przeglądarce/)
    select_option(/^Proton Mail/)
    select_option(/Wpisz/)
    @view.inputs << +"123456"
    assert_equal "123456", verify("email")
    assert_equal ["https://mail.proton.me/"], @view.urls
    assert_empty @view.confirmations
  end

  def test_mail_declined_or_unavailable
    Form.steps << proc { |form| form.cancel_button.press }
    assert_nil verify("email")
    assert_empty @view.urls
    @view.opening = false
    select_option(/domyślny/)
    Form.steps << proc { |form| form.cancel_button.press }
    assert_nil verify("otp", channel: "email")
    assert_match(/poczty/, @view.alerts.first)
  end

  def test_web_confirmation_requires_a_separate_check
    Form.steps << proc do |form|
      assert_equal "Ponów logowanie", form.accept_button.label
      form.fields[2].press
      form.cancel_button.press
    end
    assert_nil verify("web", url: "https://www.facebook.com/checkpoint/123/")
    assert_equal ["https://www.facebook.com/checkpoint/123/"], @view.urls
    Form.steps << proc do |form|
      form.fields[2].press
      form.accept_button.press
    end
    assert_equal :check, verify("web")
    assert_empty @view.confirmations
    assert_equal "https://www.facebook.com/", @view.urls.last
  end

  def test_unsafe_locations_never_open
    ["file:///tmp/x", "http://www.facebook.com/checkpoint", "https://www.facebook.com@evil.example/checkpoint/",
      "https://www.facebook.com.evil.example/checkpoint/", "https://www.facebook.com/checkpoint/?next=https://evil.example",
      "https://www.facebook.com/messages/", "https://www.facebook.com/checkpoint/\n", 42].each do |url|
      assert_equal :format, assert_raises(Failure) { verify("web", url: url) }.reason
    end
    assert_empty @view.urls
    report = @view.instance_variable_get(:@hub).diagnostics.report
    assert_includes report, "result=unsafe point=auth_browser auth_field=browser auth_issue=unsafe_url"
    refute_match(/facebook\.com|evil\.example|file:\/\//, report)
  end

  def test_account_change_cancels_verification
    @view.inputs << proc { Session.token = "other"; +"012345" }
    assert_nil verify("otp")
    Form.steps << proc do |form|
      Session.token = "another"
      form.fields[2].press
    end
    assert_nil verify("web")
    assert_empty @view.urls
  end
end
