require "zip"
require_relative "../tools/source_delivery"

class SourceMaterialsTest < Minitest::Test
  include Communicator

  def setup
    @token = EltenAPI::Tasks::CancellationToken.new
    @host = Struct.new(:build_id, :root) do
      def asset_path(name) = File.join(root, name)
    end.new("97")
    @service = SourceMaterials.new(@host)
    @content = "source bytes".b
    @pin = Digest::SHA256.hexdigest(@content)
    @url = "https://github.com/example/releases/download/1/archive.zip"
    @service.instance_variable_set(:@assets, {})
    @service.instance_variable_set(:@downloads, {"upstream/test.zip" => [@url, @content.size, @pin]})
    @requests = []
  end

  def simulate(*responses)
    requests = @requests
    @service.define_singleton_method(:request) do |uri, &block|
      requests << uri.host
      block.call(responses.shift || raise("Unexpected request"))
    end
  end

  def response(bytes)
    result = Net::HTTPOK.new("1.1", "200", "OK")
    result.define_singleton_method(:read_body) { |&block| block.call(bytes) }
    result
  end

  def redirect(url)
    result = Net::HTTPFound.new("1.1", "302", "Found")
    result["location"] = url
    result
  end

  def test_direct_and_redirected_download_without_overwriting
    Dir.mktmpdir do |dir|
      simulate(response(@content), redirect("https://release-assets.githubusercontent.com/asset"), response(@content))
      path = @service.download(dir, @token)
      duplicate = @service.download(dir, @token)
      refute_equal path, duplicate
      assert_equal %w[github.com github.com release-assets.githubusercontent.com], @requests
      [path, duplicate].each do |file|
        Zip::File.open(file) do |zip|
          assert_equal @content, zip.read("upstream/test.zip")
          assert_includes zip.read("SHA256SUMS"), @pin
        end
      end
    end
  end

  def test_download_rejects_bad_redirects_and_invalid_incomplete_or_excess_data
    Dir.mktmpdir do |dir|
      ["http://release-assets.githubusercontent.com/f", "https://release-assets.githubusercontent.com:8443/f",
        "https://x@release-assets.githubusercontent.com/f", "https://example.org/f", "/relative"].each do |url|
        simulate(redirect(url))
        assert_raises(SourceMaterials::IntegrityError) { @service.download(dir, @token) }
      end
      [@content.reverse, @content + "x", @content.chop].each do |bad|
        simulate(response(bad))
        assert_raises(SourceMaterials::IntegrityError) { @service.download(dir, @token) }
      end
      assert_equal ["github.com"] * 8, @requests
      assert_empty Dir.children(dir)
    end
  end

  def test_cancel_before_or_during_download_leaves_no_files
    Dir.mktmpdir do |dir|
      reply = response(@content)
      token = @token
      reply.define_singleton_method(:read_body) { |&block| token.cancel; block.call("x") }
      simulate(reply)
      2.times { assert_raises(EltenAPI::Tasks::Cancelled) { @service.download(dir, token) } }
      assert_equal ["github.com"], @requests
      assert_empty Dir.children(dir)
    end
  end

  def test_export_is_offline_and_checks_the_signed_pin
    Dir.mktmpdir do |dir|
      @host.root = dir
      Dir.mkdir(File.join(dir, "licenses"))
      name = SourceMaterials::BRIDGES
      File.binwrite(@host.asset_path(name), @content)
      @service.instance_variable_set(:@assets, {name => @pin})
      path = @service.save_bridges(dir)
      assert_equal @content, File.binread(path)
      File.binwrite(@host.asset_path(name), "changed")
      assert_raises(SourceMaterials::IntegrityError) { @service.save_bridges(dir) }
      assert_equal 1, Dir.glob("*.zip", base: dir).size
    end
  end

  def test_catalogue_follows_the_bundled_library_for_each_platform
    TelegramBuild::BY_TARGET.each_key do |target|
      catalogue = SourceDelivery.downloads(target)
      modified = TelegramBuild.modified_library?(target)
      assert_includes catalogue.keys, "media-work/ffmpeg-#{modified ? "9.0.3" : "9.0.2"}.tar.xz"
      assert_equal !modified, catalogue.keys.any? { |s| s.include?("openh264") }
      assert_includes catalogue.keys, "media-work/opus-1.6.1.tar.gz"
      assert_includes catalogue.keys, "boost-work/boost-1.92.0-b2-nodocs.tar.gz"
      assert_equal catalogue.size, catalogue.values.map(&:first).uniq.size
      catalogue.each_value do |url, size, hash|
        assert_equal "https", URI(url).scheme
        assert_includes SourceMaterials::ORIGINS, URI(url).host
        assert_operator size, :>, 0
        assert_match(/\A[0-9a-f]{64}\z/, hash)
      end
    end
    assert_raises(ArgumentError) { SourceDelivery.downloads("unknown") }
  end

  def test_vendor_linux_inputs_match_actual_versions_and_are_absent_on_macos
    mac = SourceDelivery.catalogue("osx-arm64", nil)
    linux = SourceDelivery.catalogue("linux-x64", nil)
    assert_equal linux, SourceDelivery.catalogue("linux-arm64", nil)
    assert_empty mac.keys - linux.keys
    linux_only = linux.keys - mac.keys
    assert_equal 15, linux_only.grep(%r{\Aupstream/xorg/}).size
    %w[references/glib-build.zip references/libx11-build.zip references/mesa-build.zip
       references/nv-codec-headers-13.1.15.0.zip upstream/glib-2.90.1.zip upstream/expat-2.9.0.zip
       upstream/xorg/libXtst-1.2.6.tar.xz upstream/xorg/libXrender-0.9.13.tar.xz
       upstream/glib-subprojects/libffi-3.5.2.tar.gz upstream/glib-subprojects/libffi_3.5.2-1_patch.zip
       upstream/glib-subprojects/pcre2-10.46.tar.bz2 upstream/glib-subprojects/pcre2_10.46-1_patch.zip].each do |name|
      assert_includes linux_only, name
    end
    @service.instance_variable_set(:@downloads, mac)
    refute @service.uses_xorg?
    @service.instance_variable_set(:@downloads, linux)
    assert @service.uses_xorg?
    @service.instance_variable_set(:@downloads, {"xorg" => [linux.fetch("upstream/xorg/libX11-1.8.14.tar.xz").first, 1, @pin]})
    Dir.mktmpdir do |dir|
      ["https://github.com/xorg", "https:///no-host", "https://[broken"].each do |url|
        simulate(redirect(url))
        assert_raises(SourceMaterials::IntegrityError) { @service.download(dir, @token) }
      end
      assert_equal ["xorg.freedesktop.org"] * 3, @requests
      assert_empty Dir.children(dir)
    end
  end

  def test_posix_profiles_reject_a_mismatched_vendor_library
    SourceDelivery::POSIX::VENDOR.each do |target, pin|
      assert_nil SourceDelivery.posix_recipe(target, pin)
      assert_raises(RuntimeError) { SourceDelivery.posix_recipe(target, @pin) }
    end
  end
end

class DeveloperSettingsTest < Minitest::Test
  include Communicator

  # Never open a native picker, write an archive or construct an HTTP client.
  class Materials
    attr_accessor :available, :finish
    attr_reader :jobs

    def initialize
      @available = true
      @jobs = []
      @finish = proc { "D:/synthetic-folder/synthetic-name.zip" }
    end

    def available? = @available
    def windows_recipe? = true
    def megabytes = 42

    def save_bridges(directory)
      @jobs << [:local, directory]
      @finish.call
    end

    def download(directory, token)
      token.raise_if_cancelled!
      @jobs << [:download, directory]
      @finish.call
    end
  end

  def setup
    @log = Diagnostics.new
    @log.detail(:settings_form, :start) { |context| @form = context }
    host = Struct.new(:hub).new(Struct.new(:diagnostics).new(@log))
    @current = true
    @screen = DeveloperSettings.new(host, context: @form) { @current }
    @screen.instance_variable_set(:@materials, @materials = Materials.new)
    @folder = folder = "D:/synthetic-folder"
    @alerts = alerts = []
    @screen.define_singleton_method(:choose_directory) { folder }
    @screen.define_singleton_method(:confirm) { |_| true }
    @screen.define_singleton_method(:alert) { |message| alerts << message }
    @local, @download = @screen.fields
  end

  def teardown
    refute_match(/synthetic-folder|synthetic-name|synthetic-error|secret-query|https?:\/\//, @log.report)
    assert_nil Diagnostics.current
  end

  def test_both_buttons_share_the_form_trace_but_each_result_belongs_to_its_own_export
    @local.press
    @download.press
    assert_equal [[:local, @folder], [:download, @folder]], @materials.jobs
    assert_equal 2, @alerts.grep(/Zapisano plik synthetic-name.zip/).size
    lines = @log.report.lines
    assert_equal [@form.trace], lines.filter_map { |line| line[/ trace=(\S+)/, 1] }.uniq
    %w[save_file source_download].each do |job|
      start = lines.find { |line| line.include?("result=start point=settings_export") && line.include?("job=#{job} ") }
      assert_includes start, "parent=#{@form.operation}"
      children = lines.select { |line| line.include?("parent=#{start[/ op=(\S+)/, 1]}") }
      assert_equal 1, children.grep(/result=ok point=settings_export phase=finish applied=true/).size
      tasks = children.grep(/point=task_result .*job=source_download/)
      assert_equal job == "source_download" ? 1 : 0, tasks.size
    end
  end

  def test_unavailable_cancelled_and_declined_do_not_start_a_task
    @materials.available = false
    @local.press
    @materials.available = true
    @screen.define_singleton_method(:choose_directory) { nil }
    @download.press
    @screen.define_singleton_method(:choose_directory) { "D:/synthetic-folder" }
    @screen.define_singleton_method(:confirm) { |_| false }
    @download.press
    report = @log.report
    assert_includes report, "result=unavailable point=settings_export phase=before"
    assert_includes report, "result=cancelled point=settings_export phase=before"
    assert_includes report, "result=declined point=settings_export phase=check"
    refute_includes report, "point=task_queue"
    assert_empty @materials.jobs
    assert_equal 1, @alerts.size
  end

  def test_worker_failures_preserve_category_and_never_report_success
    { EltenAPI::Tasks::Cancelled => :cancelled, SourceMaterials::IntegrityError => :unsafe,
      EltenAPI::Tasks::TimedOut => :timeout, Net::ReadTimeout => :timeout, Net::OpenTimeout => :timeout,
      EltenAPI::Tasks::Busy => :busy, IOError => :save_failed, LoadError => :save_failed }.each do |type, result|
      @materials.finish = proc { raise type, "synthetic-error https://example.invalid/?secret-query" }
      @alerts.clear
      @download.press
      line = @log.report.lines.find { |row| row.include?("point=settings_export") }
      assert_includes line, "result=#{result} point=settings_export phase=execute"
      assert_includes line, "exception=#{type.name}"
      assert_includes line, "reason=integrity" if result == :unsafe
      assert_equal result == :cancelled ? 0 : 1, @alerts.length
      refute_match(/synthetic-error|secret-query/, @alerts.join)
    end
    refute_includes @log.report, "result=ok point=settings_export"
  end

  def test_local_export_distinguishes_picker_failure_write_failure_and_missing_result
    @materials.finish = proc { nil }
    @local.press
    @materials.finish = proc { raise Errno::EACCES, @folder }
    @local.press
    @screen.define_singleton_method(:choose_directory) { raise IOError, "synthetic-error" }
    @local.press
    report = @log.report
    assert_includes report, "result=save_failed point=settings_export phase=finish applied=false reason=missing_result"
    assert_match(/result=save_failed point=settings_export phase=execute .*exception=Errno::EACCES/, report)
    assert_match(/result=save_failed point=settings_export phase=before .*exception=IOError/, report)
    refute_includes report, "point=task_queue"
    assert_equal 2, @materials.jobs.size
    assert_empty @alerts.grep(/Zapisano plik/)
  end

  def test_session_change_before_consent_or_during_the_picker_stops_export
    @current = false
    @local.press
    @current = true
    change = proc { @current = false }
    @screen.define_singleton_method(:confirm) { |_| change.call; true }
    @download.press
    @current = true
    @screen.define_singleton_method(:choose_directory) { change.call; "D:/synthetic-folder" }
    @local.press
    report = @log.report
    assert_equal 2, report.scan("result=session_changed point=settings_export phase=before").size
    assert_equal 1, report.scan("result=session_changed point=settings_export phase=check").size
    assert_empty @materials.jobs
    assert_empty @alerts
  end

  def test_failed_announcement_preserves_the_file_result_without_retrying
    @screen.define_singleton_method(:alert) { |message| raise IOError, message }
    @local.press
    @materials.finish = proc { raise SourceMaterials::IntegrityError }
    @download.press
    report = @log.report
    assert_includes report, "result=ok point=settings_export phase=finish applied=true"
    assert_includes report, "result=unsafe point=settings_export phase=execute"
    assert_equal 2, report.scan("result=open_failed point=settings_export").size
    assert_includes report, "phase=finish notification=true applied=true handled=true"
    refute_includes report, "result=save_failed"
  end

  def test_finished_export_or_late_error_does_not_notify_the_next_session
    @materials.finish = proc { @current = false; "D:/synthetic-folder/synthetic-name.zip" }
    @download.press
    @current = true
    @materials.finish = proc { @current = false; raise IOError, "synthetic-error" }
    @local.press
    report = @log.report
    assert_includes report, "result=session_changed point=settings_export phase=finish applied=true"
    assert_includes report, "result=session_changed point=settings_export phase=execute"
    refute_includes report, "result=ok point=settings_export"
    assert_empty @alerts
  end
end
