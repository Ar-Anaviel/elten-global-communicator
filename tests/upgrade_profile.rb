# frozen_string_literal: true

require_relative "../tools/check_upgrade"
require_relative "../tools/check_windows_update"

class UpgradeProfileTest < Minitest::Test
  TARGET = "windows-x64"
  NAMES = %w[egc-whatsapp.exe egc-messenger.exe telegram/egc-telegram.exe telegram/libtdjson.dll telegram/ntgcalls.dll].freeze

  def test_synthetic_profile_keeps_sessions_hidden_chats_and_private_settings_on_first_load
    Dir.mktmpdir("egk-profile-test-", EgkUpgradeProfile.temporary_parent) do |tmp|
      root = File.realpath(tmp)
      EgkUpgradeProfile.seed(root)
      assert EgkUpgradeProfile.verify!(root)
      assert_raises(RuntimeError) { EgkUpgradeProfile.seed(root) }
      program = File.expand_path("../tools/upgrade_profile.rb", __dir__)
      assert system(RbConfig.ruby, program, root, TARGET)
      assert EgkUpgradeProfile.verify!(root)
      session = EgkUpgradeProfile.files.keys.find { |name| name.end_with?("session.dpapi") }
      File.binwrite(File.join(root, session), "changed")
      assert_raises(RuntimeError) { EgkUpgradeProfile.verify!(root) }
    end
  end

  def test_public_registration_must_match_the_authorised_source_exactly
    Dir.mktmpdir("egk-registration-check-") do |tmp|
      registration = File.join(tmp, "synthetic.txt")
      File.binwrite(registration, "91\n" + "ab" * 16 + "\n")
      verifier = EgkTelegramCredentials
      code = { verifier::ENTRY => verifier.render("91", "ab" * 16) }
      assert verifier.verify_public_registration!(code, registration)
      assert_raises(RuntimeError) { verifier.verify_closed_test!(code) }
      File.binwrite(registration, "92\n" + "cd" * 16 + "\n")
      failure = assert_raises(RuntimeError) { verifier.verify_public_registration!(code, registration) }
      refute_includes failure.message, "ab" * 16
      refute_includes failure.message, "cd" * 16
      code[verifier::ENTRY] = verifier::TEMPLATE
      assert_raises(RuntimeError) { verifier.verify_public_registration!(code, registration) }
      assert verifier.verify_closed_test!(code)
    end
  end

  def samples(label)
    header = "MZ".b.ljust(60, "\0") + [64].pack("V") + "PE\0\0".b + [0x8664].pack("v")
    NAMES.to_h { |name| ["bin/#{TARGET}/#{name}", header + label + name] }
  end

  def archive(root, samples, target: TARGET, type: "application")
    path = File.join(root, "fixture.dat")
    Zip::OutputStream.open(path) do |zip|
      zip.put_next_entry("__manifest.json")
      payload = { "id" => EgkUpgrade::MANIFEST.fetch("id"), "build_id" => 1, "platforms" => [target] }
      zip.write(JSON.generate("type" => type, "payload" => payload))
      samples.each do |name, bytes|
        zip.put_next_entry(name)
        zip.write(bytes)
      end
    end
    { "EGK_PREVIOUS_WINDOWS_SETUP" => path, "EGK_PREVIOUS_WINDOWS_SHA256" => Digest::SHA256.file(path).hexdigest }
  end

  def test_prior_helpers_require_a_pinned_older_package_for_the_same_target_and_a_changed_executable
    [:missing_pin, :wrong_pin, :wrong_target, :wrong_type, :same].each do |issue|
      Dir.mktmpdir("egk-old-test-") do |tmp|
        files = samples("same")
        env = archive(tmp, files, target: issue == :wrong_target ? "windows-arm64" : TARGET,
          type: issue == :wrong_type ? "theme" : "application")
        sha = env["EGK_PREVIOUS_WINDOWS_SHA256"]
        sha = nil if issue == :missing_pin
        sha = "0" * 64 if issue == :wrong_pin
        error = assert_raises(EgkWindowsUpdate::Failure) do
          EgkWindowsUpdate.stage_previous(File.join(tmp, "old"), TARGET,
            files.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) }, env["EGK_PREVIOUS_WINDOWS_SETUP"], sha)
        end
        patterns = { missing_pin: /Set both/, wrong_pin: /SHA-256 mismatch/,
          wrong_target: /Unexpected previous/, wrong_type: /Unexpected previous/, same: /identical/ }
        assert_match patterns.fetch(issue), error.message
      end
    end
  end

  def fake_windows_helpers(events)
    workspace = Module.new
    api = workspace.const_set(:EltenAPI, Module.new)
    api.const_set(:F_HANDLE, 0)
    api.const_set(:F_INT, 0)
    api.const_set(:CLOSE_HANDLE, ->(pipe) { events << [:released, pipe.label] })
    client = workspace.const_set(:Communicator, Module.new)
    client.define_singleton_method(:binary_target) { TARGET }
    telegram = client.const_set(:TelegramBuild, Module.new)
    telegram.define_singleton_method(:calls_available?) { |_| true }
    telegram.define_singleton_method(:version) { "new" }
    %w[WhatsApp Messenger Telegram].each do |service|
      helper = "egc-#{service.downcase}"
      file = "bin/#{TARGET}/#{service == "Telegram" ? "telegram/" : ""}#{helper}.exe"
      klass = client.const_set("#{service}Pipe", Class.new)
      klass.const_set(:HELPER, helper)
      klass.attr_reader :closed, :label
      klass.define_method(:initialize) do |host|
        bytes = File.binread(host.asset_path(file))
        @label = bytes.include?("previous") ? "old" : "new"
        events << [:started, label]
      end
      klass.define_method(:call) do |data, _, timeout:|
        raise unless data == { "op" => "hello" } && timeout.positive?
        events << [:hello, label]
        { "ok" => true, "protocol" => 1, "version" => label, "voice_call" => "pcm48", "live_pcm" => "pcm48" }
      end
      klass.define_method(:shutdown) { @closed = true; events << [:closed, label] }
    end
    source = File.expand_path("../tools/check_windows_update.rb", __dir__)
    workspace.module_eval(File.read(source, encoding: "UTF-8"), source)
    updater = workspace.const_get(:EgkWindowsUpdate, false)
    current = samples("current")
    updater.define_singleton_method(:assets) { |_| current.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) } }
    updater.define_singleton_method(:stage) do |directory, _|
      current.each do |name, bytes|
        path = File.join(directory, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, bytes)
      end
    end
    updater.define_singleton_method(:kernel) { |*| ->(pipe, _) { pipe.closed ? 0 : 258 } }
    updater.define_singleton_method(:observe) { |pipe| pipe }
    updater.define_singleton_method(:check_messenger_history) { |_| nil }
    updater
  end

  def test_windows_replacement_observes_old_processes_then_starts_the_new_set
    Dir.mktmpdir("egk-update-test-") do |tmp|
      events = []
      updater = fake_windows_helpers(events)
      env = archive(tmp, samples("previous"))
      updater.check(TARGET, false, env: env)
      %w[old new].each do |generation|
        assert_equal 3, events.count([:started, generation])
        assert_equal 6, events.count([:hello, generation])
        assert_equal 3, events.count([:closed, generation])
        assert_equal 3, events.count([:released, generation])
      end
      assert_operator events.rindex([:released, "old"]), :<, events.index([:started, "new"])
    end
  end
end
