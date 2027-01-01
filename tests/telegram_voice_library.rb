# frozen_string_literal: true

require "zip"

class TelegramVoiceLibraryTest < Minitest::Test
  include Communicator

  def setup
    @token = EltenAPI::Tasks::CancellationToken.new
    @cache = File.realpath(Dir.mktmpdir("egk-tg-library-"))
    @host = Struct.new(:root) do
      def cache_path(name) = File.join(root, name)
    end.new(@cache)
    @requests = []
    @bytes = ("test library" * 50_000).b
    @library = TelegramVoiceLibrary.new(@host, "linux-x64")
    @package = TelegramVoiceLibrary::PACKAGES.fetch("linux-x64")
  end

  def teardown
    FileUtils.remove_entry(@cache)
  end

  def archive(name = "lib/libntgcalls.so")
    Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry("headers/ignored.h")
      zip.write("ignored")
      zip.put_next_entry(name)
      zip.write(@bytes)
    end.string
  end

  def simulate(zip = archive, contents: zip, **changes)
    package = @package.with(archive_size: zip.bytesize, archive_pin: Digest::SHA256.hexdigest(zip),
      size: @bytes.bytesize, pin: Digest::SHA256.hexdigest(@bytes)).with(**changes)
    @library.instance_variable_set(:@package, package)
    requests = @requests
    @library.define_singleton_method(:request) do |uri, &block|
      requests << uri.to_s
      reply = Net::HTTPOK.new("1.1", "200", "OK")
      reply.define_singleton_method(:read_body) { |&receive| receive.call(contents) }
      block.call(reply)
    end
  end

  def test_setup_requests_consent_only_for_a_missing_library_and_rechecks_the_session
    original = Programs.method(:platform_target)
    Programs.define_singleton_method(:platform_target) { "linux-x64" }
    version = 1
    consent = false
    hub = Object.new
    hub.define_singleton_method(:check_session) { version }
    hub.define_singleton_method(:direct?) { |network| network == "telegram" }
    hub.define_singleton_method(:telegram?) { false }
    @host.define_singleton_method(:hub) { hub }
    simulate
    ui = TelegramVoiceSetup.new(@host)
    ui.instance_variable_set(:@library, @library)
    prompts, results = [], []
    ui.define_singleton_method(:alert) { |message| results << message }
    ui.define_singleton_method(:confirm) do |message|
      prompts << message
      version += 1 if consent == :session_change
      consent
    end
    ui.run
    assert_includes prompts.last, "GitHub"
    assert_empty @requests
    consent = :session_change
    ui.run
    assert_empty @requests
    consent = true
    ui.run
    assert_equal 1, @requests.size
    assert @library.available?
    ui.run
    assert_equal 3, prompts.size
    assert_equal 1, @requests.size
    assert_equal 2, results.size
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_supported_platforms_and_bundled_windows_runtime
    { "osx-arm64" => 14, "linux-x64" => 42, "linux-arm64" => 38 }.each do |target, size|
      assert TelegramVoiceLibrary.optional?(target)
      assert_match(/\A[0-9a-f]{64}\z/, TelegramVoiceLibrary.pin(target))
      assert_equal size, TelegramVoiceLibrary.new(@host, target).megabytes
    end
    %w[windows-x64 windows-arm64 unknown].each do |target|
      refute TelegramVoiceLibrary.optional?(target)
      assert_nil TelegramVoiceLibrary.pin(target)
      client = TelegramVoiceLibrary.new(@host, target)
      refute client.available?
      assert_nil client.verified_directory
      assert_equal :unsupported, assert_raises(Failure) { client.install(@token) }.reason
    end
    assert_empty Dir.children(@cache)
  end

  def test_install_checks_both_pins_and_reuses_only_verified_bytes
    simulate
    refute @library.available?
    assert_nil @library.verified_directory
    path = @library.install(@token)
    assert_equal [@package.name], Dir.children(path)
    assert @library.available?
    assert_equal path, @library.verified_directory
    assert_equal path, @library.install(@token)
    assert_equal ["https://github.com/pytgcalls/ntgcalls/releases/download/v3.0.7/ntgcalls.linux-x86_64-shared_libs.zip"], @requests
    file = File.join(path, @package.name)
    assert_equal @bytes, File.binread(file)
    File.binwrite(file, @bytes.reverse)
    assert @library.available?
    assert_nil @library.verified_directory
    assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
    assert_equal @bytes.reverse, File.binread(file)
    assert_equal 1, @requests.size
  end

  def test_corrupt_archives_wrong_entries_and_bad_pins_leave_no_files
    zip = archive
    [zip.reverse, zip.chop, zip + "x"].each do |data|
      simulate(zip, contents: data)
      assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
    end
    simulate(archive("libntgcalls.so"))
    assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
    [{pin: "a" * 64}, {size: @bytes.size - 1}].each do |changes|
      simulate(zip, **changes)
      assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
    end
    assert_empty Dir.children(@cache)
  end

  def test_cancel_during_extraction_and_before_network
    simulate
    steps = 0
    token = @token
    token.define_singleton_method(:raise_if_cancelled!) do
      steps += 1
      cancel if steps == 6
      super()
    end
    2.times { assert_raises(EltenAPI::Tasks::Cancelled) { @library.install(token) } }
    assert_equal 1, @requests.size
    assert_empty Dir.children(@cache)
  end

  def test_cache_cannot_point_to_the_application
    @host.define_singleton_method(:asset_path) { |_| root }
    simulate
    log = Diagnostics.new
    log.action(:telegram_voice, network: :telegram) do
      refute @library.available?
      assert_nil @library.verified_directory
    end
    report = log.report
    %w[before check].each do |phase|
      assert_includes report, "point=td_library td_step=voice_check phase=#{phase} handled=true"
    end
    refute_includes report, @cache
    assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
    assert_empty @requests
    assert_empty Dir.children(@cache)
  end

  def test_setup_distinguishes_handled_library_errors_from_task_crashes
    original = Programs.method(:platform_target)
    Programs.define_singleton_method(:platform_target) { "linux-x64" }
    hub = Struct.new(:check_session).new(1)
    @host.define_singleton_method(:hub) { hub }
    library = @library
    def library.available? = true
    ui = TelegramVoiceSetup.new(@host)
    ui.instance_variable_set(:@library, library)
    notices = []
    ui.define_singleton_method(:alert) { |message| notices << message }
    {
      Net::ReadTimeout => :timeout, SourceMaterials::IntegrityError => :unsafe, LoadError => :unavailable,
      IOError => :unavailable, EltenAPI::Tasks::Cancelled => :interrupted
    }.each do |type, result|
      library.define_singleton_method(:verified_directory) { |_| raise type, "private-library-path" }
      log = Diagnostics.new
      log.action(:telegram_voice, network: :telegram) { ui.run }
      report = log.report
      assert_match(/result=#{result} point=td_library td_step=voice_check .*handled=true/, report)
      assert_match(/result=#{result} point=task_result .*job=telegram_library/, report)
      refute_match(/private-library-path|CRITICAL/, report)
      assert_equal 1, report.scan(/ trace=\S+/).uniq.size
    end
    assert_equal 4, notices.size
    assert_empty @requests
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_extra_files_and_multiple_links_block_reuse
    simulate
    path = @library.install(@token)
    file = File.join(path, @package.name)
    extra = File.join(path, "unexpected")
    File.binwrite(extra, "keep")
    refute @library.available?
    assert_nil @library.verified_directory
    assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
    assert_equal "keep", File.binread(extra)
    File.delete(extra)
    File.link(file, File.join(@cache, "second"))
    refute @library.available?
    assert_nil @library.verified_directory
    assert_equal 1, @requests.size
  end

  unless File::ALT_SEPARATOR
    def test_insecure_permissions_and_links_are_not_loaded
      simulate
      path = @library.install(@token)
      file = File.join(path, @package.name)
      File.chmod(0o644, file)
      assert_nil @library.verified_directory
      File.chmod(0o600, file)
      File.chmod(0o755, path)
      assert_nil @library.verified_directory
      File.chmod(0o700, path)
      assert_equal path, @library.verified_directory
      foreign = File.join(@cache, "foreign")
      File.rename(file, foreign)
      File.symlink(foreign, file)
      assert_nil @library.verified_directory
      assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
      File.delete(file)
      Dir.rmdir(path)
      File.symlink(@cache, path)
      assert_raises(SourceMaterials::IntegrityError) { @library.install(@token) }
      assert_equal @bytes, File.binread(foreign)
    end
  end
end
