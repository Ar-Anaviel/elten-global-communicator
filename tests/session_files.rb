class SessionFilesTest < Minitest::Test
  include Communicator

  def run
    Dir.mktmpdir("egk-session-") do |tmp|
      @root = File.realpath(tmp).tr("\\", "/")
      @legacy = File.join(@root, "legacy")
      @app = File.join(@root, "EGK żółć")
      Dir.mkdir(@app)
      host = @host = Host.new
      host.define_singleton_method(:data_path) { |path| File.join(@app_path, path) }
      host.instance_variable_set(:@app_path, @app)
      @profile = "a" * 64
      super
    end
  end

  def store(service = "WhatsApp")
    SessionFiles.new(@host, service, @profile, legacy: @legacy)
  end

  if RUBY_PLATFORM.include?("linux")
    def test_linux_restricts_only_its_own_directories
      File.chmod(0o775, @app)
      SessionFiles.secure_linux_directory(@app)
      assert_equal 0o700, File.stat(@app).mode & 0o777
      other = File.join(@root, "other")
      Dir.mkdir(other)
      File.chmod(0o775, other)
      File.symlink(other, @legacy)
      assert_raises(IOError) { SessionFiles.secure_linux_directory(@legacy) }
      assert_equal 0o775, File.stat(other).mode & 0o777
      File.chmod(0o777, @app)
      assert_raises(IOError) { SessionFiles.secure_linux_directory(@app) }
    end
  end

  def legacy(service = "WhatsApp")
    dir = File.join(@legacy, service, @profile)
    FileUtils.mkdir_p(dir, mode: 0o700)
    %w[session.dpapi session.lock history.dpapi].each do |name|
      File.open(File.join(dir, name), "wb", 0o600) { |f| f.write("fixture\x00#{name}") }
    end
    dir
  end

  def test_encrypted_files_migrate_once_without_other_profiles
    File.binwrite(File.join(@app, "settings.json"), "{}")
    %w[WhatsApp Messenger].each do |service|
      old = legacy(service)
      other = File.join(File.dirname(old), "b" * 64)
      Dir.mkdir(other)
      assert store(service).saved?
      assert_equal @app, store(service).prepare
      target = File.join(@app, service, @profile)
      assert_equal "fixture\x00session.dpapi", File.binread(File.join(target, "session.dpapi"))
      refute File.exist?(File.join(old, "session.dpapi"))
      assert File.directory?(other)
      if service == "WhatsApp"
        assert_equal "fixture\x00history.dpapi", File.binread(File.join(target, "history.dpapi"))
        refute File.exist?(File.join(old, "history.dpapi"))
      else
        refute File.exist?(File.join(target, "history.dpapi"))
      end
      assert store(service).saved?
      assert_equal @app, store(service).prepare
    end
  end

  def test_fresh_install_does_not_restore_after_data_removal
    old = legacy
    refute store.saved?
    assert_equal @app, store.prepare
    assert File.file?(File.join(old, "session.dpapi"))
    refute File.exist?(File.join(@app, "WhatsApp"))
  end

  def test_collision_preserves_both_stores
    old = legacy
    File.binwrite(File.join(@app, "settings.json"), "{}")
    target = File.join(@app, "WhatsApp", @profile)
    FileUtils.mkdir_p(target)
    current = File.join(target, "session.dpapi")
    File.binwrite(current, "new")
    store.prepare
    assert_equal "new", File.binread(current)
    assert File.file?(File.join(old, "session.dpapi"))
  end

  def test_interrupted_cleanup_checks_both_files_before_removing_the_old_session
    old = legacy
    File.binwrite(File.join(@app, "settings.json"), "{}")
    target = File.join(@app, "WhatsApp", @profile)
    FileUtils.mkdir_p(target, mode: 0o700)
    %w[session.dpapi history.dpapi].each { |name| FileUtils.copy_file(File.join(old, name), File.join(target, name)) }
    marker = File.join(target, "migration.pending")
    File.open(marker, "wb", 0o600) {}
    File.binwrite(File.join(target, "history.dpapi"), "different")
    assert_equal :storage, assert_raises(Failure) { store.prepare }.reason
    assert File.file?(File.join(old, "session.dpapi"))
    assert File.file?(marker)
    FileUtils.copy_file(File.join(old, "history.dpapi"), File.join(target, "history.dpapi"))
    File.binwrite(File.join(target, "session.dpapi"), "different")
    assert_equal :storage, assert_raises(Failure) { store.prepare }.reason
    assert_equal "fixture\x00history.dpapi", File.binread(File.join(old, "history.dpapi"))
    assert_equal "fixture\x00session.dpapi", File.binread(File.join(old, "session.dpapi"))
    assert File.file?(marker)
    FileUtils.copy_file(File.join(old, "session.dpapi"), File.join(target, "session.dpapi"))
    store.prepare
    refute File.exist?(marker)
    refute File.exist?(File.join(old, "session.dpapi"))
    refute File.exist?(File.join(old, "history.dpapi"))
  end

  def test_migration_cleanup_does_not_remove_a_replacement
    old = legacy
    File.binwrite(File.join(@app, "settings.json"), "{}")
    history = File.join(old, "history.dpapi")
    files = store
    files.define_singleton_method(:unchanged_file) do |path, expected|
      if path == history
        File.rename(path, path + ".original")
        File.open(path, "wbx", 0o600) { |out| out.write("replacement") }
      end
      super(path, expected)
    end
    assert_equal :storage, assert_raises(Failure) { files.prepare }.reason
    assert_equal "replacement", File.binread(history)
    assert_equal "fixture\x00history.dpapi", File.binread(history + ".original")
    assert File.file?(File.join(old, "session.dpapi"))
    assert File.file?(File.join(@app, "WhatsApp", @profile, "migration.pending"))
  end

  def test_missing_legacy_lock_stops_migration_without_copying_session
    old = legacy
    File.binwrite(File.join(@app, "settings.json"), "{}")
    File.delete(File.join(old, "session.lock"))
    assert_equal :storage, assert_raises(Failure) { store.prepare }.reason
    assert File.file?(File.join(old, "session.dpapi"))
    refute File.exist?(File.join(@app, "WhatsApp", @profile))
  end

  def test_missing_log_is_empty_and_permits_the_first_entry
    previous = Session.token
    Session.token = "sample"
    log = TechnicalLog.new(@host)
    assert_empty log.lines(false)
    row = "2026-01-01T10:00:00.001+0100 INFO op=abc-1 module=egk egk=1.0 stage=session result=ready"
    log.append(row)
    assert_equal [row], log.lines(false)
    assert_empty log.lines(true)
  ensure
    Session.token = previous
  end

  def test_failed_migration_leaves_original_untouched
    old = legacy
    File.binwrite(File.join(@app, "settings.json"), "{}")
    File.delete(File.join(old, "session.dpapi"))
    Dir.mkdir(File.join(old, "session.dpapi"))
    refute store.saved?
    File.binwrite(File.join(@app, "WhatsApp"), "occupied")
    Dir.rmdir(File.join(old, "session.dpapi"))
    File.binwrite(File.join(old, "session.dpapi"), "encrypted")
    assert_equal :storage, assert_raises(Failure) { store.prepare }.reason
    assert_equal "encrypted", File.binread(File.join(old, "session.dpapi"))
  end

  def test_account_switch_does_not_inherit_notifications_or_auto_connect
    original = Session.method(:name)
    previous = Session.token
    Session.token = "local"
    settings = {}
    @host.define_singleton_method(:write_json) { |name, data| settings[name] = data }
    @host.define_singleton_method(:read_json) { |name, default:| settings.fetch(name, default) }
    Session.define_singleton_method(:name) { "first" }
    hub = Hub.new(@host)
    hub.configure(["whatsapp"], true, true, previews: [], routes: { "whatsapp" => "beeper", "telegram" => "beeper" })
    Session.define_singleton_method(:name) { "second" }
    hub.check_session
    assert_empty hub.configured
    refute hub.visible?
    assert_equal ConnectionRoutes::DEFAULT_ROUTES, hub.routes
    hub.configure(["messenger"], false, false)
    Session.define_singleton_method(:name) { "third" }
    settings[SessionFiles.settings_path] = { "enabled" => ["telegram"], "routes" => { "messenger" => "beeper" },
      "show_changes" => true }
    Session.define_singleton_method(:name) { "first" }
    hub.check_session
    assert_equal ["whatsapp"], hub.configured
    assert hub.visible?
    assert_empty hub.previews
    assert_equal "beeper", hub.routes["telegram"]
    Session.define_singleton_method(:name) { "third" }
    hub.check_session
    assert_equal "beeper", hub.routes["messenger"]
    assert hub.direct?("telegram")
  ensure
    Session.define_singleton_method(:name, original)
    Session.token = previous
  end
end
