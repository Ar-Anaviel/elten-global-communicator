require "tmpdir"
require_relative "../tools/telegram_credentials"

class TelegramCredentialsTest < Minitest::Test
  Registration = EgkTelegramCredentials

  def with_registration
    Dir.mktmpdir("egk-registration-") do |dir|
      target = File.join(dir, Registration::ENTRY)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, Registration::TEMPLATE)
      input = File.join(dir, "synthetic.txt")
      File.binwrite(input, "91\r\n" + "ab" * 16 + "\r\n")
      yield dir, target, { "EGK_TELEGRAM_FILE" => input, "EGK_TELEGRAM_DISTRIBUTION" => Registration::CONSENT }
    end
  end

  def test_manual_registration_is_only_accepted_for_closed_tests
    assert_nil Communicator::TelegramCredentials::API_ID
    with_registration do |dir, target, env|
      Registration.stage!(dir, {})
      assert_raises(RuntimeError) { Registration.stage!(dir, env.except("EGK_TELEGRAM_DISTRIBUTION")) }
      assert_raises(RuntimeError) { Registration.stage!(dir, env.except("EGK_TELEGRAM_FILE")) }
      assert_raises(RuntimeError) { Registration.read_registration(File.realpath(__FILE__)) }
      assert_equal Registration::TEMPLATE, File.binread(target)
      assert Registration.verify_closed_test!(Registration::ENTRY => File.binread(target))
      assert_raises(RuntimeError) { Registration.verify_closed_test!({}) }
      assert_raises(RuntimeError) { Registration.verify_closed_test!(Registration::ENTRY => File.binread(target) + "# altered") }
      assert_raises(RuntimeError) { Registration.verify!({}) }
      assert_raises(RuntimeError) { Registration.verify!(Registration::ENTRY => File.binread(target)) }
    end
  end

  def test_only_the_designated_project_file_can_supply_an_explicitly_authorised_build
    with_registration do |dir, target, env|
      root = File.join(File.realpath(dir), "project")
      source = File.join(root, "src", Registration::ENTRY)
      FileUtils.mkdir_p(File.dirname(source))
      File.binwrite(source, Registration::TEMPLATE)
      FileUtils.mkdir_p(File.join(root, "tools"))
      scope = Module.new
      script = "tools/telegram_credentials.rb"
      scope.module_eval(File.binread(File.join(Registration::ROOT, script)), File.join(root, script))
      registration = scope::EgkTelegramCredentials
      name = "EGK_Telegram_Parameters.txt"
      input = File.join(root, "Private", name)
      FileUtils.mkdir_p(File.dirname(input))
      FileUtils.copy_file(env.fetch("EGK_TELEGRAM_FILE"), input)
      env["EGK_TELEGRAM_FILE"] = input
      registration.stage!(dir, {})
      assert_raises(RuntimeError) { registration.stage!(dir, env.except("EGK_TELEGRAM_DISTRIBUTION")) }
      [name, "Private/other.txt", "Private/subdir/#{name}", "PrivateCopy/#{name}"].each do |relative|
        other = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(other))
        FileUtils.copy_file(input, other)
        error = assert_raises(RuntimeError) { registration.stage!(dir, env.merge("EGK_TELEGRAM_FILE" => other)) }
        assert_equal Registration::PRIVATE, error.message
      end
      assert_equal Registration::TEMPLATE, File.binread(target)
      registration.stage!(dir, env)
      assert_equal Registration.render("91", "ab" * 16), File.binread(target)
      assert_equal Registration::TEMPLATE, File.binread(source)
      assert_raises(RuntimeError) { registration.verify_closed_test!(Registration::ENTRY => File.binread(target)) }
    end
  end

  def test_private_telegram_credentials_still_prompt_and_clear_the_numeric_id
    hub = Object.new
    hub.define_singleton_method(:check_session) { 1 }
    login = Communicator::TelegramLogin.new(hub)
    id = +"20"
    login.define_singleton_method(:input_text) { |*, **| id }
    login.define_singleton_method(:secret_input) { |*, **| "de" * 16 }
    assert_equal({ "api_id" => 20, "api_hash" => "de" * 16 }, login.send(:ask, :td_parameters, 1))
    assert_empty id
  end

  def test_registration_and_staged_template_must_be_independent_regular_files
    with_registration do |dir, target, env|
      input = env.fetch("EGK_TELEGRAM_FILE")
      copy = File.join(dir, "linked")
      [input, target].each do |path|
        File.link(path, copy)
        error = assert_raises(RuntimeError) { Registration.stage!(dir, env) }
        assert_equal Registration::PRIVATE, error.message
        assert_equal Registration::TEMPLATE, File.binread(target)
        File.delete(copy)
      end
      assert Registration.stage!(dir, env)
      assert Registration.verify_public_registration!({ Registration::ENTRY => File.binread(target) }, input)
    end
  end

  def test_signed_build_input_is_scoped_to_the_staged_copy_and_returns_fresh_buffers
    with_registration do |dir, target, env|
      Registration.stage!(dir, env)
      code = File.binread(target)
      assert Registration.verify!(Registration::ENTRY => code)
      assert_raises(RuntimeError) { Registration.verify_closed_test!(Registration::ENTRY => code) }
      assert_raises(RuntimeError) { Registration.verify!(Registration::ENTRY => code + "# modified") }
      scope = Module.new
      scope.module_eval(code, Registration::ENTRY)
      scope::Communicator.const_set(:Language, Communicator::Language)
      scope::Communicator.const_set(:SecretInput, Communicator::SecretInput)
      scope::Communicator.const_set(:Secrets, Communicator::Secrets)
      scope.module_eval(File.read(File.join(Registration::ROOT, "src/lib/communicator/telegram_login.rb"), encoding: "UTF-8"))
      hub = Object.new
      hub.define_singleton_method(:check_session) { 7 }
      login = scope::Communicator::TelegramLogin.new(hub)
      login.define_singleton_method(:input_text) { |*, **| raise "Unexpected registration prompt" }
      assert_nil login.send(:ask, :td_parameters, 6)
      2.times do
        params = login.send(:ask, :td_parameters, 7)
        assert_equal 91, params["api_id"]
        assert_equal "ab" * 16, params["api_hash"]
        Communicator::Secrets.erase(params["api_hash"])
        assert_empty params["api_hash"]
      end
      refute_includes scope::Communicator.telegram_access_notice, "API hash"
      assert_nil Communicator::TelegramCredentials::API_ID
    end
  end

  def test_malformed_registration_never_enters_the_application_or_error_messages
    with_registration do |dir, target, env|
      input = env.fetch("EGK_TELEGRAM_FILE")
      ["0", "17349", "-1", "2147483648", "1\n2", "1;exit"].each do |id|
        File.binwrite(input, id + "\n" + "ab" * 16)
        error = assert_raises(RuntimeError) { Registration.stage!(dir, env) }
        assert_equal Registration::PRIVATE, error.message
      end
      ["ab", "0" * 32, " " * 32, "ab" * 16 + "\nextra", "ab" * 16 + "\""].each do |hash|
        File.binwrite(input, "3\n" + hash)
        error = assert_raises(RuntimeError) { Registration.stage!(dir, env) }
        assert_equal Registration::PRIVATE, error.message
      end
      assert_equal Registration::TEMPLATE, File.binread(target)
    end
  end
end
