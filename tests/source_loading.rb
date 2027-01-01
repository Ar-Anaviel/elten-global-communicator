require "json"

class SourceLoadingTest < Minitest::Test
  def load_application
    root = File.expand_path("../src", __dir__)
    entry = File.binread(File.join(root, "__app.rb"))
    manifest = JSON.parse(entry.match(/=begin Elten3AppInfo\s+(.+?)\s+=end Elten3AppInfo/m)[1])
    encoding = manifest["sources_default_encoding"]
    namespace = Module.new
    namespace.const_set(:Program, Class.new)
    namespace.const_set(:EditBox, Class.new)
    loaded = []

    # Elten evaluates raw bytes in one namespace, unlike Ruby's normal require.
    namespace.define_singleton_method(:require_relative) do |name|
      path = name.end_with?(".rb") ? name : "#{name}.rb"
      next false if loaded.include?(path)
      loaded << path
      code = File.binread(File.join(root, path))
      code.force_encoding(encoding) if encoding
      module_eval(code, "eltenapp://#{manifest.fetch('id')}/#{path}", 1)
      true
    end
    namespace.require_relative(manifest.fetch("main"))
    [namespace, manifest, loaded, root]
  end

  def test_entry_point_loads_from_binary_sources_with_manifest_encoding
    namespace, manifest, loaded, root = load_application
    assert_equal Dir.glob("**/*.rb", base: root).sort, loaded.sort
    assert_equal Encoding::UTF_8, Encoding.find(manifest["sources_default_encoding"])
    assert_operator namespace.const_get(manifest.fetch("main_class"), false), :<, namespace::Program
    assert_equal manifest.fetch("version"), namespace::Communicator::VERSION
    assert namespace::Communicator::Document.valid_name?("Łódź 2026.pdf")
    refute namespace::Communicator::Document.valid_name?("Ukryty\u202e.pdf")
  end

  def test_one_off_widget_commands_finish_silently_without_changing_normal_menu_exit
    namespace, manifest = load_application
    application = namespace.const_get(manifest.fetch("main_class"), false)
    application.instance_variable_set(:@hub, Struct.new(:diagnostics).new(Communicator::Diagnostics.new))
    namespace::Communicator::View.define_method(:initialize) { |_host| }
    namespace::Communicator::View.define_method(:run) { |intent, inbox_trigger: nil| [:handled, intent, inbox_trigger] }
    [nil, :home, :inbox, :refresh, :filter, ["incoming", "fixture"], ["telegram", "sample", "one"]].each do |intent|
      scene = application.new
      scene.intent = intent
      reasons = []
      scene.define_singleton_method(:finalize) { |result, reason:| reasons << reason; result }
      assert_equal [:handled, intent, nil], scene.program_main
      assert_equal([nil, :home, :inbox].include?(intent) ? [] : [:notification], reasons)
    end
    application.define_singleton_method(:insert_scene) { |scene, _| scene }
    widget = application.open_inbox(:refresh, :menu_or_shortcut)
    widget.define_singleton_method(:finalize) { |result, reason:| result }
    assert_equal [:handled, :refresh, :menu_or_shortcut], widget.program_main
  end

  def test_host_callbacks_preserve_exceptions_without_logging_arguments
    namespace, manifest = load_application
    application = namespace.const_get(manifest.fetch("main_class"), false)
    log = Communicator::Diagnostics.new
    hub = Struct.new(:diagnostics).new(log)
    application.instance_variable_set(:@hub, hub)
    def hub.notification_target(*) = raise(IOError, "private-notification")
    namespace::Communicator::View.define_method(:initialize) { |_host| raise ArgumentError, "private-view" }
    scene = application.new
    assert_raises(ArgumentError) { scene.program_main }
    assert_raises(IOError) { scene.notification_action(:open, "private-content") }
    assert_match(/callback=program .*exception=ArgumentError/, log.report)
    assert_match(/callback=notification .*exception=IOError/, log.report)
    refute_includes log.report, "private-"
  end
end
