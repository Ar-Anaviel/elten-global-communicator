# frozen_string_literal: true

class LogFramesTest < Minitest::Test
  include Communicator

  class FixturePrivateClass < StandardError
    def backtrace_locations = raise(TypeError, "private reader")
    def cause = raise(TypeError, "private cause")
    def message = raise(TypeError, "private value")
  end

  def setup
    @log = Diagnostics.new
    @log.level = "DEBUG"
  end

  def test_library_accessors_cannot_hide_the_original_exception
    original = FixturePrivateClass.new
    cause = Errno::ENOENT.new("private path")
    cause.define_singleton_method(:errno) { raise ArgumentError, "private error number" }
    [:action, :observe, :track].each do |method|
      name = { action: :connect, observe: :call_history, track: :history }.fetch(method)
      raised = assert_raises(FixturePrivateClass) do
        @log.public_send(method, name) { raise original, cause: cause }
      end
      assert_same original, raised
    end
    @log.record(:history, :error, error: cause)
    report = @log.report
    assert_match(/exception=Exception backtrace=.*log_frames\.rb:\d+.*cause1=Errno::ENOENT/, report)
    assert_match(/exception=Errno::ENOENT errno=\d+/, report)
    refute_match(/private|FixturePrivateClass/i, report)
  end

  def test_raw_backtraces_and_imitation_frames_are_never_formatted
    fake = Struct.new(:path, :base_label, :lineno).new("hub.rb", "read", "private line")
    error = IOError.new("private message")
    error.set_backtrace(["hub.rb:31:private raw trace"])
    error.define_singleton_method(:backtrace_locations) { [fake] }
    assert_nil TechnicalLog.frame(fake)
    assert_nil TechnicalLog.thread_frames([fake, "secret.rb:10", nil])
    @log.record(:history, :error, location: fake, error: error)
    @log.detail(:auth_input, :error, error: error)
    assert_includes @log.report, "exception=IOError"
    refute_match(/private|secret|hub\.rb/, @log.report)
  end

  def test_exception_snapshot_is_immutable_and_does_not_hold_the_original
    error = assert_raises(FixturePrivateClass) { raise FixturePrivateClass, "private-data" }
    snapshot = TechnicalLog.snapshot_exception(error)
    assert_nil TechnicalLog.snapshot_exception("private-data")
    assert snapshot.frozen?
    fields = TechnicalLog.exception_fields(snapshot)
    assert fields.frozen?
    assert fields.all?(&:frozen?)
    assert_equal TechnicalLog.exception_fields(error), fields
    refute_includes Marshal.dump(snapshot), "private-data"
    @log.detail(:task_handoff, :error, error: snapshot)
    assert_match(/exception=Exception backtrace=.*log_frames\.rb:\d+/, @log.report)
    refute_match(/private-data|FixturePrivateClass/, @log.report)
  end

  def test_program_exceptions_keep_stable_names_in_an_anonymous_elten_namespace
    namespace, = SourceLoadingTest.new("load_application").load_application
    [Communicator, namespace::Communicator].each do |app|
      %w[VerifiedDownload::IntegrityError MessageLimits::TooLong Failure].each do |name|
        error = app.const_get(name, false).allocate
        assert_equal ["exception=Communicator::#{name}"], app::TechnicalLog.exception_fields(error)
      end
    end
  end

  def test_sampled_stack_accepts_only_real_locations_and_is_bounded
    location = caller_locations(0, 1).first
    assert_match(/\Alog_frames\.rb:\d+:/, TechnicalLog.frame(location))
    assert_match(/log_frames\.rb:\d+:/, TechnicalLog.thread_frames(Thread.current))
    sample = Array.new(16, location)
    sample.define_singleton_method(:first) { |*| raise "private callback" }
    lines = TechnicalLog.thread_frames(sample).split(" <- ")
    assert_equal 12, lines.size
    assert_equal [TechnicalLog.frame(location)], lines.uniq
    assert_nil TechnicalLog.thread_frames(Array.new(12) + [location])
    assert_nil TechnicalLog.thread_frames(nil)
  end

  def test_standard_library_frames_keep_code_locations_without_arguments
    error = assert_raises(URI::InvalidURIError) { URI.parse("private input") }
    trace = TechnicalLog.exception_fields(error).join(" ")
    assert_includes trace, "exception=URI::InvalidURIError"
    assert_match(/(?:parser|common)\.rb:\d+:(?:split|parse)/, trace)
    refute_match(/private|[\/\\]/, trace)
  end

  def test_eval_does_not_authorise_a_filename_or_a_method_name
    ["private_fixture.rb", __FILE__, "eltenapp://foreign/lib/communicator/hub.rb"].each do |path|
      plugin = Module.new
      plugin.module_eval('def self.private_method; caller_locations(0, 1).first; end', path, 12)
      assert_nil TechnicalLog.frame(plugin.private_method)
    end
    plugin = Module.new
    plugin.module_eval('def self.private_method; raise "private content"; end', "private_fixture.rb", 7)
    assert_raises(RuntimeError) { @log.action(:connect) { plugin.private_method } }
    refute_match(/private_method|private_fixture|private content/, @log.report)
  end

  def test_current_egk_virtual_sources_survive_eltens_evaluation
    namespace = Module.new
    root = "eltenapp://fixture/lib/communicator/"
    %w[storage_checks.rb technical_log.rb].each do |name|
      source = File.read(File.expand_path("../src/lib/communicator/#{name}", __dir__), encoding: "UTF-8")
      namespace.module_eval(source, root + name, 1)
    end
    formatter = namespace::Communicator::TechnicalLog
    frame = namespace.module_eval("caller_locations(0,1).first", root + "hub.rb", 32)
    assert_match(/\Ahub.rb:32:/, formatter.frame(frame))
    %w[src/eapi/tasks.rb src/ui/controls/edit_box.rb src/main.rb].each do |path|
      location = namespace.module_eval("caller_locations(0,1).first", path, 119)
      assert_nil location.absolute_path
      assert_includes formatter.frame(location), "#{File.basename(path)}:119:"
    end
    ["eltenapp://another/lib/communicator/hub.rb", root + "../private.rb", "private.rb",
      "foreign/src/eapi/tasks.rb", "src/eapi/../private.rb", "src/other/private.rb"].each do |path|
      location = namespace.module_eval("caller_locations(0,1).first", path, 5)
      assert_nil formatter.frame(location)
    end
  end
end
