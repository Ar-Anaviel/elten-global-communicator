require "tmpdir"

class FasterWhisperTest < Minitest::Test
  include Communicator
  Engine = Communicator::FasterWhisper

  class Dialog
    attr_accessor :answer, :input, :on_confirm
    attr_reader :alerts, :questions

    def initialize
      @answer = true
      @alerts = []
      @questions = []
    end

    private

    def alert(text) = @alerts << text
    def input_text(*, **) = @input

    def confirm(text)
      @questions << text
      @on_confirm&.call
      @answer
    end
  end

  def setup
    Session.token = "simulated"
    @ui = Dialog.new
    @host = Host.new
  end

  def with_interpreter
    Dir.mktmpdir("egk-whisper-") do |dir|
      file = @ui.input = File.join(dir, File::ALT_SEPARATOR ? "python.exe" : "python3")
      File.binwrite(file, "fake interpreter, never executed")
      File.chmod(0o700, file)
      yield file
    end
  end

  def test_selection_rejects_non_local_or_ambiguous_names_without_running_anything
    [nil, "", "python", "python.exe", "//server/path/python3", "\\\\server\\python.exe",
      "C:/bad/../python.exe", "/bin/sh", "/tmp/../python", "/tmp/\u202Eexample/python", "/tmp/\npython3"].each do |input|
      @ui.input = input
      refute Engine.select(@ui, @host)
    end
    assert_empty @ui.questions
    assert_empty @host.state
    assert_nil Engine.executable(@host)
  end

  def test_confirmation_scope_checksum_and_profile_tampering
    with_interpreter do |file|
      @ui.answer = false
      refute Engine.select(@ui, @host)
      assert_empty @host.state
      @ui.answer = true
      assert Engine.select(@ui, @host)
      assert_equal file, Engine.executable(@host)
      assert_equal file, Engine.authorize(@ui, @host)
      assert_equal 2, @ui.questions.size
      assert_equal %w[path sha256], @host.state.keys.sort
      Session.token = "new"
      assert_nil Engine.executable(@host)
      @ui.answer = false
      assert_nil Engine.authorize(@ui, @host)
      @ui.answer = true
      assert_equal file, Engine.authorize(@ui, @host)
      assert_equal 4, @ui.questions.size
      File.binwrite(file, "changed")
      assert_nil Engine.executable(@host)
      assert_nil Engine.authorize(@ui, @host)
      refute_empty @ui.alerts
      @host.state = { "path" => file, "sha256" => Digest::SHA256.file(file).hexdigest }
      assert_nil Engine.executable(@host)
    end
  end

  def test_switching_accounts_during_approval_must_not_save_a_path
    with_interpreter do
      @ui.on_confirm = proc { Session.token = "different" }
      refute Engine.select(@ui, @host)
      assert_empty @host.state
      assert_nil Engine.executable(@host)
    end
  end

  def test_interpreter_trace_keeps_paths_hashes_and_session_tokens_out
    @host.hub = Hub.new(@host)
    with_interpreter do |file|
      @ui.answer = false
      refute Engine.select(@ui, @host)
      @ui.answer = true
      assert Engine.select(@ui, @host)
      Engine.revoke(@ui, @host)
      report = @host.hub.diagnostics.report
      assert_includes report, "result=declined point=interpreter_approve"
      assert_includes report, "result=ok point=interpreter_revoke applied=true"
      refute_includes report, Digest::SHA256.file(file).hexdigest
      refute_match(/egk-whisper-|python\.exe|simulated/, report)
    end
  end

  def test_approval_is_independent_of_cancel_and_can_be_revoked_without_deleting_the_interpreter
    with_interpreter do |file|
      assert Engine.select(@ui, @host)
      assert_match(/od razu.*Anuluj/, @ui.questions.last)
      @ui.answer = false
      Engine.revoke(@ui, @host)
      assert_equal file, Engine.executable(@host)
      @ui.answer = true
      Engine.revoke(@ui, @host)
      assert_empty @host.state
      assert_nil Engine.executable(@host)
      assert File.file?(file)
      Session.token = "restart"
      assert_nil Engine.executable(@host)
      @ui.input = nil
      assert_nil Engine.authorize(@ui, @host)
    end
  end

  def test_revocation_cancelled_by_a_profile_change_cannot_touch_the_new_profile
    with_interpreter do
      assert Engine.select(@ui, @host)
      @ui.on_confirm = proc { Session.token = "other" }
      original = @host.state.dup
      Engine.revoke(@ui, @host)
      assert_equal original, @host.state
      assert_nil Engine.executable(@host)
    end
  end

  def test_settings_offer_revocation_and_cancel_does_not_restore_the_approved_environment
    with_interpreter do
      # Use separate profile and interpreter records, as in Elten.
      files = {}
      @host.define_singleton_method(:read_json) { |name, default:| files.fetch(name, default) }
      @host.define_singleton_method(:write_json) { |name, value| files[name] = value }
      @host.hub = Hub.new(@host)
      assert Engine.select(@ui, @host)
      screen = ModuleSettings.new(@host, View.new(@host))
      answers = []
      screen.define_singleton_method(:confirm) { |question| answers << question; true }
      Form.steps = [proc do |form|
        category = form.fields.first
        category.index = category.options.index("Transkrypcja")
        category.trigger(:move)
        form.fields.find { |field| field.header.start_with?("Cofnij zgodę") }.press
        form.cancel_button.press
      end]
      screen.run
      assert_equal 1, answers.size
      assert_match(/od razu.*Anuluj/, answers.first)
      assert_nil Engine.executable(@host)
      assert_empty files.values.first
    end
  end

  def test_command_is_isolated_and_arguments_never_become_source_code
    assert_includes Engine::PYTHON, "0 < count <= #{Whisper::SEGMENT_BYTES / 2}"
    with_interpreter do |file|
      model = File.join(File.dirname(file), "model Żółć")
      wave = File.join(File.dirname(file), "voice & more.wav")
      %w[auto pl en de uk es fr it ru cs pt].each do |language|
        argv = Engine.command(file, model, wave, language)
        assert_equal [file, "-I", "-B", "-c"], argv.first(4)
        assert_equal [model, wave, language], argv.drop(5)
        refute_includes argv[4], '"'
        refute_includes argv[4], wave
        refute_includes argv[4], model
      end
      assert_raises(Failure) { Engine.command(file, model, wave, "--help") }
      assert_raises(Failure) { Engine.command(file, "model", wave, "auto") }
      assert_raises(Failure) { Engine.command("python", model, wave, "pl") }
    end
  end

  def test_results_require_one_complete_utf8_record_and_no_other_output
    marker = "EGK-WHISPER-1 "
    text = "Żółć. 你好\nDruga linia."
    assert_equal text, Engine.result("#{marker}#{JSON.generate(text)}\n".b)
    assert_equal text, Engine.result("#{marker}#{JSON.generate(text)}\r\n")
    [nil, "", "noise\n", "#{marker}42\n", "#{marker}{}\n", "#{marker}\"a\"",
      "#{marker}\"x\"\nnoise\n", "#{marker}\"x\"\n#{marker}\"y\"\n", "#{marker}\"\xff\"\n".b,
      "#{marker}\"\\u0000\"\n", "#{marker}\"bad\" \"record\"\n",
      "#{marker}\"#{'x' * Engine::OUTPUT_LIMIT}\"\n"].each do |output|
      assert_equal :whisper_backend, assert_raises(Failure) { Engine.result(output) }.reason
    end
    assert_equal :whisper_empty, assert_raises(Failure) { Engine.result("#{marker}\" \"\n") }.reason
  end
end
