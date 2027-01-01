require_relative "../tools/build"
require_relative "../tools/beta"
require_relative "upgrade_profile"
require_relative "public_beta"

class ReleaseTest < Minitest::Test
  def test_language_override_does_not_change_french_elten
    language = Communicator::Language
    original = Configuration.method(:language)
    Configuration.define_singleton_method(:language) { "fr-FR" }
    language.select("auto")
    assert_equal "Voice message", language.text("Voice message")
    clock = Object.new.extend(Communicator::SpokenDuration)
    assert_equal "1 minute and 2 seconds", clock.send(:spoken_time, 62, total: true)
    language.select("pl")
    assert_equal "Wiadomość głosowa", language.text("Voice message")
    assert_equal "1 minuty i 2 sekund", clock.send(:spoken_time, 62, total: true)
    assert_equal "fr-FR", Configuration.language
  ensure
    Configuration.define_singleton_method(:language, original)
    language.select("auto")
  end

  def test_release_notes_start_with_the_version_we_package
    notes = Communicator::ReleaseHistory.new(nil).releases
    assert_equal Communicator::VERSION, notes.keys.first
    assert_equal notes.keys.sort_by { |v| v.split(".").map(&:to_i) }.reverse, notes.keys
    assert notes.values.all? { |entries| entries.any? && entries.none? { |text| text.strip.empty? } }
  end

  def test_complete_localisation_and_history_in_both_languages
    language = Communicator::Language
    calls = EgkBuild.sources.flat_map do |path|
      File.read(File.join("src", path), encoding: "UTF-8").scan(/Language\.text\(("(?:[^"\\]|\\.)*")(?:, :(\w+))?\)/)
    end
    keys = calls.map { |literal, context| [context, JSON.parse(literal)].compact.join("\004") }
    refute_empty keys
    assert_empty keys.uniq - language::POLISH.keys
    assert_empty language::POLISH.keys - keys
    language::POLISH.each do |source, target|
      assert_equal source.scan(/%\{\w+\}/).sort, target.scan(/%\{\w+\}/).sort, source
    end
    language.select("en")
    history = Communicator::ReleaseHistory.new(nil)
    english = history.releases
    assert_equal "New features", english.fetch("0.6.52").first
    refute_match(/[ąćęłńóśźż]/i, english.values.flatten.join)
    language.select("pl")
    polish = history.releases
    assert_equal english.transform_values(&:size), polish.transform_values(&:size)
    assert_equal "Nowe funkcje", polish.fetch("0.6.52").first
    refute_match(/głosów(?:k|ek|ce)/i, language::POLISH.values.join(" "))
    assert_equal "Odpowiedz", language.text("Reply")
    assert_equal "Odpowiedź", language.text("Reply", :noun)
  ensure
    language.select("auto")
  end

  def check_pe(path, machine)
    File.open(path, "rb") do |file|
      assert_equal "MZ", file.read(2), path
      file.seek(0x3c)
      file.seek(file.read(4).unpack1("V"))
      assert_equal "PE\0\0", file.read(4), path
      assert_equal machine, file.read(2).unpack1("v"), path
    end
  end

  def test_platform_packages_keep_one_identity_and_only_the_required_assets
    builds = EgkBuild::TARGETS.map do |target|
      Dir.mktmpdir("egk-release-") do |dir|
        manifest = EgkBuild.stage(target, dir)
        assert_equal EgkBeta::UUID, manifest.fetch("id")
        assert_equal Communicator::VERSION, manifest.fetch("version")
        assert_equal "en", manifest.fetch("main_language")
        assert_equal %w[en pl], manifest.fetch("supported_languages")
        assert_includes manifest.fetch("localized_descriptions").fetch("pl"), "nieoficjalny"
        assert_equal [target], manifest.fetch("platforms")
        assert_equal [target], Dir.children(File.join(dir, "bin"))
        assert_equal EgkBuild.sources.sort, Dir.glob("**/*.rb", base: dir).sort
        catalogue = File.binread(File.join(dir, SourceDelivery::ENTRY))
        assert_equal target.start_with?("windows-"), File.file?(File.join(dir, SourceDelivery::RECIPE))
        assert_empty EgkBuild.assets(target).grep(/SDL|EGKVideo|openh264.*\.(?:dll|so|dylib)/i)
        EgkBuild.assets(target).grep(/\.zip$/).each do |asset|
          assert_includes catalogue, Digest::SHA256.file(File.join(dir, asset)).hexdigest
        end
        assert_includes EgkBuild.assets(target), ApplicationSources::ARCHIVE
        code = EgkBuild.sources.to_h { |name| [name, File.binread(File.join(dir, name))] }
        assert ApplicationSources.verify!(File.binread(File.join(dir, ApplicationSources::ARCHIVE)), code_files: code)
        refute_includes catalogue, "CATALOGUE = nil"
        Zip::File.open(File.join(dir, BridgeSources::ARCHIVE)) do |archive|
          paths = archive.entries.map(&:name)
          %w[telegram messenger whatsapp sessionvault].each do |service|
            assert_includes paths, "bridge/#{service}/go.mod"
            assert_includes paths, "bridge/#{service}/go.sum"
          end
          assert_empty paths.grep(/(?:^|\/)\.|\\|:|\.(?:exe|key|pem|log|db|dll|so|json)$/i)
          assert_equal ["tools/voice_overlay.rb"], paths.grep(/\.rb$/)
          assert_empty paths.grep(%r{\A(?:bridge/video/|tools/(?:macos-video/|voice/egk_video))})
          assert_equal ["bridge/telegram/build_ntgcalls_arm64.ps1"], paths.grep(/\.ps1$/)
          assert_equal ["bridge/telegram/patches/ntgcalls-3.0.7-cisco.patch"], paths.grep(/\.patch$/)
        end
        extra = %w[ntgcalls ntgcalls-notices]
        extra += %w[libcxx libunwind] if target == "windows-arm64"
        extra << "whisper" if target == "windows-x64"
        assert_equal (EgkBuild::LICENSES + extra).sort,
          Dir.glob("**/licenses/*.txt", base: dir).map { |file| File.basename(file, ".txt") }.sort
        if target.start_with?("windows-")
          EgkBuild.binaries(target).each_key do |name|
            check_pe(File.join(dir, name), target == "windows-arm64" ? 0xaa64 : 0x8664)
          end
        elsif target.start_with?("linux-")
          names = %w[egc-whatsapp egc-messenger]
          names += %w[telegram/egc-telegram telegram/libtdjson.so] unless Communicator::TelegramBuild::BY_TARGET.fetch(target).empty?
          files = names.map { |name| "bin/#{target}/#{name}" }
          assert_equal files.sort, EgkBuild.binaries(target).keys.sort
          files.each do |name|
            header = File.binread(File.join(dir, name), 20)
            assert_equal "\x7fELF\x02\x01\x01".b, header[0, 7], name
            assert_equal target == "linux-arm64" ? 183 : 62, header.unpack1("@18v"), name
          end
        end
        expected = Communicator::TelegramBuild::BY_TARGET.fetch(target).empty? ? 2 : 3
        assert_equal expected, Dir.glob("bin/**/egc-*", base: dir).length
        manifest.fetch("build_id")
      end
    end
    assert_equal (builds.first...builds.first + 5).to_a, builds
    assert_equal EgkBuild::TARGETS, EgkBeta::BRANCHES.keys
    assert_raises(ArgumentError) { EgkBuild.assets("all") }
  end

  def test_only_previous_packages_accept_the_old_x64_telegram_folder_on_arm64
    target = "windows-arm64"
    relative = "bin/windows-arm64/telegram/x64/ntgcalls.dll"
    header = "MZ".b.ljust(60, "\0") + [64].pack("V") + "PE\0\0".b
    x64 = header + [0x8664].pack("v")
    assert_raises(RuntimeError) { EgkBinaryArchitecture.check!(StringIO.new(x64), target, relative) }
    Dir.mktmpdir("egk-old-arm64-") do |dir|
      path = File.join(dir, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, x64)
      EgkBinaryArchitecture.check_previous_telegram!(dir, target, [relative])
      File.binwrite(path, header + [0xaa64].pack("v"))
      assert_raises(RuntimeError) { EgkBinaryArchitecture.check_previous_telegram!(dir, target, [relative]) }
    end
  end

  def test_incomplete_or_cross_target_linux_headers_are_rejected
    header = "\x7fELF\x02\x01\x01".b.ljust(16, "\0")
    header << [2, 62, 1, 0x401000, 64].pack("vvVQ<Q<")
    header = header.ljust(52, "\0") + [64, 56, 1].pack("vvv")
    executable = header.ljust(120, "\0")
    check = lambda do |bytes, file = "egc-whatsapp", target = "linux-x64"|
      EgkBinaryArchitecture.check!(StringIO.new(bytes), target, file)
    end
    check.call(executable)
    pie = executable.dup.tap { |data| data.setbyte(16, 3) }
    check.call(pie)
    library = pie.dup.tap { |data| data[24, 8] = "\0" * 8 }
    check.call(library, "libtdjson.so")
    assert_raises(RuntimeError) { check.call(library) }
    assert_raises(RuntimeError) { check.call(executable, "libtdjson.so") }
    assert_raises(RuntimeError) { check.call(executable, "egc-whatsapp", "linux-arm64") }
    assert_raises(RuntimeError) { check.call(executable[0, 63]) }
    assert_raises(RuntimeError) { check.call(executable[0, 119]) }
    { 0 => 0, 4 => 1, 5 => 2, 6 => 0, 16 => 1, 20 => 0, 52 => 0, 54 => 0, 56 => 0 }.each do |offset, value|
      bad = executable.dup
      bad.setbyte(offset, value)
      assert_raises(RuntimeError) { check.call(bad) }
    end
  end

  def test_invalid_or_duplicate_target_selection_fails_before_build
    [[], %w[linux-x86], %w[linux-arm64 linux-arm64]].each do |targets|
      assert_raises(ArgumentError) { EgkBuild.build(nil, nil, nil, targets: targets) }
    end
  end

  def test_linux_reinstall_is_explicit_and_never_weakens_upgrade_checks
    require_relative "../tools/check_upgrade"
    x64 = EgkUpgrade::Package.new(nil, nil, "linux-x64", "0.1", 10)
    arm = x64.with(target: "linux-arm64")
    [x64, arm].each do |current|
      older = current.with(build: 9)
      assert_nil EgkUpgrade.baseline(current, nil, reinstall: false)
      assert_same current, EgkUpgrade.baseline(current, nil, reinstall: true)
      assert_same older, EgkUpgrade.baseline(current, older, reinstall: false)
      assert_raises(RuntimeError) { EgkUpgrade.baseline(current, current, reinstall: false) }
      assert_raises(RuntimeError) { EgkUpgrade.baseline(older, current, reinstall: false) }
      assert_raises(RuntimeError) { EgkUpgrade.baseline(current, older, reinstall: true) }
    end
    assert_raises(RuntimeError) { EgkUpgrade.baseline(x64, arm.with(build: 9), reinstall: false) }
    assert_raises(RuntimeError) { EgkUpgrade.baseline(x64.with(target: "windows-x64"), nil, reinstall: true) }
  end

  def test_ntgcalls_matches_architecture_and_ships_target_notices
    EgkBuild::TARGETS.each do |target|
      assets = EgkBuild.assets(target)
      library = case target
      when "windows-x64", "windows-arm64" then "ntgcalls.dll"
      when "osx-arm64" then "libntgcalls.dylib"
      else "libntgcalls.so"
      end
      expected = [library, "licenses/ntgcalls.txt", "licenses/ntgcalls-notices.txt"].map { |file| "bin/#{target}/telegram/#{file}" }
      assert_includes File.binread(EgkBuild.source_asset(expected[1])), "GNU LESSER GENERAL PUBLIC LICENSE"
      if Communicator::TelegramVoiceLibrary.optional?(target)
        refute_includes assets, expected.first
        assert_equal expected.drop(1).sort, assets.grep(/ntgcalls/i).sort
      else
        assert_equal expected.sort, assets.grep(/ntgcalls/i).sort
      end
      assert_includes assets, "licenses/gpl3.txt"
      assert_equal assets.uniq, assets
      texts = File.binread(EgkBuild.source_asset(expected[2]))
      assert_includes texts, "## Patent notice"
      unless target.start_with?("windows-")
        assert_includes texts, "WebRTC | 157.8103.4.1"
        next
      end
      check_pe(EgkBuild.source_asset(expected[0]), target == "windows-x64" ? 0x8664 : 0xaa64)
      assert Communicator::TelegramBuild.modified_library?(target)
      assert_includes texts, "m157.8103.4.1"
      assert_includes texts, "FFmpeg 9.0.3"
      assert_includes texts, "bridge does not download, register or use the Cisco OpenH264 binary."
      assert_includes texts, "OpenH264 2.7.0 - Cisco Systems, Inc. and contributors"
      refute_includes texts, "The OpenH264 library in these binaries is built from source"
    end
  end

  def check_native_helpers(target)
    Programs.define_singleton_method(:platform_target) { target }
    windows = target.start_with?("windows-")
    extension = windows ? ".exe" : ""
    has_telegram = !Communicator::TelegramBuild::BY_TARGET.fetch(target).empty?
    checked = {}
    Dir.mktmpdir("egk-native-") do |dir|
      folder = File.join(dir, "bin", target, "telegram")
      FileUtils.mkdir_p(folder)
      helpers = { Communicator::WhatsAppPipe => "egc-whatsapp", Communicator::MessengerPipe => "egc-messenger" }
      helpers[Communicator::TelegramPipe] = "telegram/egc-telegram" if has_telegram
      host = Object.new
      cache = File.realpath(dir)
      host.define_singleton_method(:cache_path) { |relative| File.join(cache, relative) }
      pipes = helpers.map do |klass, name|
        pipe = klass.new(host)
        pipe.define_singleton_method(:verify_asset) do |relative, digest, executable: true|
          checked[relative] = [digest, executable]
          File.join(dir, relative)
        end
        path = File.join(dir, "bin", target, name + extension)
        assert_equal path, pipe.send(:verified_path)
        unless windows
          assert_equal [path, "--stdio"], pipe.send(:process_command, path)
          assert_equal [path, "--data-dir", "/data with spaces"], pipe.send(:process_command, path, "/data with spaces")
        end
        pipe
      end
      packaged = EgkBuild.binaries(target)
      assert_empty packaged.keys.grep(%r{/telegram/x64/})
      local_engine = packaged.select { |path, _| path.include?("/whisper/") }
      expected = target == "windows-x64" ? Communicator::WhisperBuild::WINDOWS_X64 : {}
      assert_equal expected, local_engine.transform_keys { |path| File.basename(path) }
      assert_equal packaged.except(*local_engine.keys), checked.transform_values(&:first)
      checked.each { |name, (_, executable)| assert_equal File.basename(name).start_with?("egc-"), executable }
      if has_telegram
        extra = case target
        when /\Awindows-/ then "extra.DLL"
        when /\Aosx-/ then "extra.dylib"
        else "extra.so"
        end
        File.binwrite(File.join(folder, extra), "test")
        assert_equal :binary, assert_raises(Communicator::Failure) { pipes.last.send(:verified_path) }.reason
      end
      Programs.define_singleton_method(:platform_target) { windows ? "windows-unknown" : "linux-armhf" }
      pipes.each { |pipe| assert_equal :binary, assert_raises(Communicator::Failure) { pipe.send(:verified_path) }.reason }
    end
  end

  def test_extracted_assets_are_verified_before_granting_execution
    original = Programs.method(:platform_target)
    target = File::ALT_SEPARATOR ? "windows-x64" : RUBY_PLATFORM.include?("darwin") ? "osx-arm64" : "linux-x64"
    Programs.define_singleton_method(:platform_target) { target }
    Dir.mktmpdir("egk-permissions-") do |tmp|
      root = File.realpath(tmp)
      host = Object.new
      host.define_singleton_method(:asset_path) { |relative| File.join(root, relative) }
      pipe = Communicator::WhatsAppPipe.new(host)
      folder = File.join(root, "bin", target)
      FileUtils.mkdir_p(folder, mode: 0o700)
      File.chmod(0o775, folder) if Communicator.linux?
      { "helper" => true, "library" => false }.each do |name, executable|
        relative = "bin/#{target}/#{name}"
        path = host.asset_path(relative)
        File.binwrite(path, "fixture")
        File.chmod(0o644, path) if Communicator.posix?
        error = assert_raises(Communicator::Failure) do
          pipe.send(:verify_asset, relative, Digest::SHA256.hexdigest("other"), executable: executable)
        end
        assert_equal :binary, error.reason
        assert_equal 0o644, File.stat(path).mode & 0o777 if Communicator.posix?
        verified = pipe.send(:verify_asset, relative, Digest::SHA256.hexdigest("fixture"), executable: executable)
        assert File.identical?(path, verified)
        assert_equal(executable ? 0o700 : 0o600, File.stat(path).mode & 0o777) if Communicator.posix?
      end
      assert_equal 0o700, File.stat(folder).mode & 0o777 if Communicator.linux?
    end
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_native_helpers_and_unrecognised_platform
    original = Programs.method(:platform_target)
    EgkBuild::TARGETS.each { |target| check_native_helpers(target) }
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_program_access_is_closed_from_the_first_upload
    testers = %w[First Second]
    doc = EgkBeta.draft("Developer", testers)
    EgkBeta.check_access!(doc, "Developer", testers.reverse)
    assert_equal testers, doc["users"]
    assert_empty doc["collaborators"]
    enabled = doc["branches"].select { |row| row["enabled"] }
    assert_equal %w[beta_windows beta_macos beta_win_arm64 beta_linux_x64 beta_linux_arm64], enabled.map { |row| row["id"] }
    enabled.each do |branch|
      assert_match(/\A[A-Za-z0-9_]{1,16}\z/, branch.fetch("id"))
      refute_equal "local", branch.fetch("id")
    end
    assert_equal ["Beta Windows ARM64", "Beta Linux x64", "Beta Linux ARM64"], enabled.last(3).map { |row| row.fetch("name") }
    assert enabled.all? { |row| row["users"].nil? }
    assert_raises(ArgumentError) { EgkBeta.draft("Developer", nil) }
    assert_raises(ArgumentError) { EgkBeta.draft("Developer", []) }
    assert_raises(ArgumentError) { EgkBeta.check_access!(doc.merge("users" => []), "Developer", []) }
    assert_raises(RuntimeError) { EgkBeta.check_access!(doc, "Wrong", testers) }
    assert_raises(RuntimeError) { EgkBeta.check_access!(doc.merge("users" => nil), "Developer", testers) }
    assert_raises(RuntimeError) { EgkBeta.check_access!(doc.merge("users" => testers + ["Other"]), "Developer", testers) }
    doc["branches"].first["enabled"] = true
    assert_raises(RuntimeError) { EgkBeta.check_access!(doc, "Developer", testers) }
  end

  class PublisherServer
    attr_accessor :manifest, :after_write, :before_write
    attr_reader :docs, :requests, :reads

    def initialize
      @docs, @requests, @reads = [], [], 0
    end

    def setup_package_info(_) = { manifest: manifest }

    def publications(uuid:)
      @reads += 1
      JSON.parse(JSON.generate(@docs.select { |doc| doc["uuid"] == uuid }))
    end

    def upload_package(file, uuid:, branches:, publication:, timeout:, cancellation_token:)
      @requests << { branches:, publication:, timeout:, cancellation_token: }
      @before_write&.call
      doc = JSON.parse(JSON.generate(publication))
      raise "Revision mismatch" unless doc["revision"] == (@docs.first&.fetch("revision") || 0)
      doc["revision"] += 1
      release = { "id" => doc["revision"] + 100, "version" => manifest.version, "build_id" => manifest.build_id.to_s,
        "platforms" => manifest.platforms, "sha256" => Digest::SHA256.file(file).hexdigest }
      doc["releases"] = Array(@docs.first&.fetch("releases")) + [release]
      doc["branches"].find { |row| row["id"] == branches.fetch(0) }["release_id"] = release["id"]
      @docs.replace([doc])
      @after_write&.call(doc, release)
      Struct.new(:id, :branch, :release_id, :sha256).new(uuid, branches.first, release["id"], release["sha256"])
    end
  end

  def synthetic_publisher
    workspace = Module.new
    server = workspace.const_set(:Programs, PublisherServer.new)
    session = workspace.const_set(:Session, Module.new)
    credentials = workspace.const_set(:EgkTelegramCredentials, Module.new)
    checks = []
    credentials.define_singleton_method(:verify_package!) do |file, info, closed_test:, registration: nil|
      checks << [file, info.fetch(:manifest), closed_test, registration]
      true
    end
    def session.name = "Developer"
    def session.logged? = true
    workspace.module_eval(File.read(File.expand_path("../tools/beta.rb", __dir__), encoding: "UTF-8"))
    publisher = workspace.const_get(:EgkBeta, false)
    server.manifest = Struct.new(:id, :platforms, :build_id, :version).new(publisher::UUID, ["windows-x64"], 38, "0.1.0")
    args = { owner: session.name, testers: %w[First Second], sha256: Digest::SHA256.file(__FILE__).hexdigest }
    [publisher, server, args, checks]
  end

  def test_upload_uses_the_manifest_platform_and_fresh_private_settings
    publisher, server, args, checks = synthetic_publisher
    manifest, requests = server.manifest, server.requests
    receipt = publisher.publish(__FILE__, **args)
    assert_equal "beta_windows", receipt.branch
    assert_equal [[__FILE__, manifest, true, nil]], checks
    assert_equal 2, server.reads
    assert_equal ["beta_windows"], requests.first[:branches]
    assert_equal %w[First Second], requests.first[:publication].fetch("users")
    server.docs.first["branches"].pop(3)
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
    manifest.platforms, manifest.build_id = ["osx-arm64"], 39
    publisher.publish(__FILE__, **args)
    assert_equal ["beta_macos"], requests.last[:branches]
    assert_equal 3, requests.last[:publication].fetch("branches").size
    assert_equal 1, requests.last[:publication].fetch("revision")
    refute requests.last[:publication].key?("releases")
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args, sha256: "wrong") }
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args, owner: "Other") }
    manifest.platforms, manifest.build_id = ["windows-arm64"], 46
    server.docs.first["branches"].first["enabled"] = true
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
    server.docs.first["branches"].first["enabled"] = false
    [["windows-arm64", "beta_win_arm64"], ["linux-arm64", "beta_linux_arm64"], ["linux-x64", "beta_linux_x64"]].each_with_index do |(target, id), index|
      manifest.platforms, manifest.build_id = [target], 70 + index
      before = server.docs.first["branches"]
      publisher.publish(__FILE__, **args)
      assert_equal [id], requests.last[:branches]
      next_doc = requests.last[:publication]
      assert_equal args[:testers], next_doc.fetch("users")
      assert_equal before, next_doc.fetch("branches")[0...-1]
      branch = next_doc.fetch("branches").last
      assert_equal id, branch.fetch("id")
      assert_nil branch.fetch("users")
      assert branch.fetch("enabled")
    end
    server.docs.first["branches"].last["users"] = ["Other"]
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
    server.docs.first["branches"].last["users"] = nil
    server.docs.first["users"] = nil
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
    assert_equal 5, requests.length
  end

  def test_upload_requires_authoritative_readback_of_assignment_metadata_and_access
    [
      ->(doc, _) { doc["owner"] = "Other" }, ->(doc, _) { doc["users"] = nil },
      ->(doc, _) { doc["collaborators"] << "Other" }, ->(doc, _) { doc["revision"] = 0 },
      ->(doc, _) { doc["branches"][1]["enabled"] = false }, ->(doc, _) { doc["branches"][1]["release_id"] = 456 },
      ->(doc, _) { doc["branches"][2]["release_id"] = 456 }, ->(doc, _) { doc["branches"][1]["users"] = ["Other"] },
      ->(_, row) { row["platforms"] = ["osx-arm64"] }, ->(_, row) { row["version"] = "wrong" },
      ->(_, row) { row["build_id"] = "39" }, ->(_, row) { row["sha256"] = "a" * 64 }
    ].each do |change|
      publisher, server, args = synthetic_publisher
      server.after_write = change
      error = assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
      assert_match(/unconfirmed/, error.message)
      assert_equal 2, server.reads
      assert_equal 1, server.requests.size
    end
  end

  def test_upload_timeout_reconciles_the_written_release_before_any_new_attempt
    publisher, server, args = synthetic_publisher
    server.after_write = ->(*) { raise Timeout::Error }
    release = publisher.publish(__FILE__, **args)
    assert_equal args[:sha256], release["sha256"]
    assert_equal 2, server.reads
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
    assert_equal 1, server.requests.size
    publisher, server, args = synthetic_publisher
    server.before_write = -> { raise Timeout::Error }
    assert_raises(RuntimeError) { publisher.publish(__FILE__, **args) }
    assert_equal 2, server.reads
    assert_equal 1, server.requests.size
  end

  def test_public_package_verification_is_explicit_per_platform_and_never_accesses_the_server
    publisher, server, args, checks = synthetic_publisher
    publisher::BRANCHES.each_key do |target|
      server.manifest.platforms = [target]
      assert publisher.verify_public!(__FILE__, sha256: args[:sha256], target: target, registration: "synthetic")
      assert_equal [__FILE__, server.manifest, false, "synthetic"], checks.last
      assert_raises(RuntimeError) { publisher.verify_public!(__FILE__, sha256: args[:sha256], target: target, registration: nil) }
      assert_raises(RuntimeError) { publisher.verify_public!(__FILE__, sha256: args[:sha256], target: "wrong", registration: "synthetic") }
    end
    assert_empty server.requests
    assert_equal 0, server.reads
  end
end
