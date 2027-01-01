require "digest"
require "json"
require "tmpdir"
require "timeout"

class PublicBetaTest < Minitest::Test
  STAGING = {
    "windows-x64" => "stage_win_x64", "osx-arm64" => "stage_mac_arm64",
    "windows-arm64" => "stage_win_arm64", "linux-x64" => "stage_lin_x64", "linux-arm64" => "stage_lin_arm64"
  }.freeze
  TESTERS = %w[First Second].freeze
  Manifest = Struct.new(:id, :version, :platforms, :build_id)
  Receipt = Struct.new(:id, :branch, :release_id, :sha256)

  class Server
    attr_reader :doc, :uploads, :configurations, :manifests, :checks
    attr_accessor :before_upload, :after_upload, :after_configuration

    def initialize
      @uploads, @configurations, @manifests, @checks = [], [], {}, []
    end

    def seed(beta)
      @doc = beta.draft("Developer", TESTERS)
      @doc["revision"] = 7
      beta::BRANCHES.each_with_index do |(target, (id, _)), i|
        branch(id)["release_id"] = i + 1
        @doc["releases"] << { "id" => i + 1, "version" => "0.6.47", "build_id" => (140 + i).to_s,
          "platforms" => [target], "sha256" => Digest::SHA256.hexdigest(target) }
      end
    end

    def branch(id) = @doc.fetch("branches").find { |row| row.fetch("id") == id }
    def setup_package_info(file) = { manifest: @manifests.fetch(file) }

    def verify_package!(file, info, closed_test:, registration:)
      raise "Unexpected registration" unless closed_test == false && registration == "synthetic"
      @checks << [file, info.fetch(:manifest).platforms.first]
      true
    end

    def copy(value) = JSON.parse(JSON.generate(value))

    def publications(uuid:)
      uuid == @doc.fetch("uuid") ? [copy(@doc)] : []
    end

    def save(publication, release = nil)
      raise "Stale publication" unless publication.fetch("revision") == @doc.fetch("revision")
      raise "Read-only release metadata" if publication.key?("releases")
      previous = @doc.fetch("releases")
      @doc = copy(publication)
      @doc["revision"] += 1
      assigned = @doc.fetch("branches").map { |row| row.fetch("release_id") }
      @doc["releases"] = previous.select { |item| assigned.include?(item.fetch("id")) }
      @doc["releases"] << release if release
    end

    def upload_package(file, uuid:, branches:, publication:, timeout: nil, cancellation_token: nil)
      @uploads << [file, branches]
      @before_upload&.call
      raise "Wrong upload" unless uuid == @doc.fetch("uuid") && branches.one?
      manifest = @manifests.fetch(file)
      release = { "id" => @doc["revision"] + 100, "version" => manifest.version, "build_id" => manifest.build_id.to_s,
        "platforms" => manifest.platforms.dup, "sha256" => Digest::SHA256.file(file).hexdigest }
      next_doc = copy(publication)
      row = next_doc.fetch("branches").find { |item| item["id"] == branches.first }
      raise "Upload was not private" unless row.fetch("enabled") && row.fetch("users") == []
      row["release_id"] = release["id"]
      save(next_doc, release)
      receipt = Receipt.new(uuid, branches.first, release["id"], release["sha256"])
      @after_upload&.call(@doc, release)
      receipt
    end

    def configure_publication(publication)
      @configurations << copy(publication)
      save(publication)
      receipt = copy(@doc)
      @after_configuration&.call(@doc)
      receipt
    end
  end

  def with_release
    scope = Module.new
    @server = scope.const_set(:Programs, Server.new)
    scope.const_set(:EgkTelegramCredentials, @server)
    session = scope.const_set(:Session, Module.new)
    def session.name = "Developer"
    def session.logged? = true
    %w[beta public_beta].each do |script|
      path = File.expand_path("../tools/#{script}.rb", __dir__)
      scope.module_eval(File.read(path, encoding: "UTF-8"), path)
    end
    @beta = scope.const_get(:EgkBeta, false)
    @server.seed(@beta)
    Dir.mktmpdir("egk-public-test-") do |dir|
      @directory = dir
      @packages = installers("0.6.57", 192)
      yield
    end
  end

  def installers(version, first_build)
    STAGING.keys.each_with_index.to_h do |target, i|
      file = File.join(@directory, "#{version}-#{target}.eltsetup")
      File.binwrite(file, "Synthetic EGK #{version} package for #{target}")
      @server.manifests[file] = Manifest.new(@beta::UUID, version, [target], first_build + i)
      [target, [file, Digest::SHA256.file(file).hexdigest]]
    end
  end

  def publisher
    @beta::PublicRelease.new(owner: "Developer", testers: TESTERS.dup, packages: @packages, registration: "synthetic")
  end

  def revision = @server.doc.fetch("revision")

  def activate_release
    ready = publisher.stage!(revision: revision)
    publisher.activate!(revision: ready.fetch(:revision), confirm_public: true)
  end

  def test_plan_is_read_only_and_staging_preserves_all_existing_branches
    with_release do
      original = @server.copy(@server.doc)
      plan = publisher.plan
      assert_equal :closed, plan.fetch(:status)
      assert_equal revision, plan.fetch(:revision)
      assert_equal STAGING.keys.sort, plan.fetch(:pending).sort
      assert_empty @server.uploads
      assert_empty @server.configurations
      staged = publisher.stage!(revision: plan.fetch(:revision))
      assert_equal :closed, staged.fetch(:status)
      assert_empty staged.fetch(:pending)
      assert_equal revision, staged.fetch(:revision)
      assert_equal TESTERS, @server.doc.fetch("users")
      original.fetch("branches").each { |row| assert_equal row, @server.branch(row.fetch("id")) }
      assert_equal @packages.map { |target, (file, _)| [file, [STAGING.fetch(target)]] }.sort, @server.uploads.sort
      assert_equal @packages.map { |target, (file, _)| [file, target] }.sort, @server.checks.uniq.sort
      assert_empty @server.configurations
    end
  end

  def test_activation_preserves_installed_branch_ids_and_private_releases_in_one_write
    with_release do
      original = @server.copy(@server.doc.fetch("releases"))
      publisher.stage!(revision: revision)
      staged = STAGING.transform_values { |id| @server.branch(id).fetch("release_id") }
      result = publisher.activate!(revision: revision, confirm_public: true)
      assert_equal :current, result.fetch(:status)
      assert_equal revision, result.fetch(:revision)
      assert_empty result.fetch(:pending)
      assert_nil @server.doc.fetch("users")
      refute @server.branch(nil).fetch("enabled")
      assert_nil @server.branch(nil).fetch("release_id")
      @beta::BRANCHES.each do |target, (id, _)|
        row = @server.branch(id)
        assert row.fetch("enabled")
        assert_nil row.fetch("users")
        assert_equal staged.fetch(target), row.fetch("release_id")
      end
      original.each do |release|
        assert_includes @server.doc.fetch("releases"), release
        archive = @server.doc.fetch("branches").find { |row| row["release_id"] == release["id"] }
        refute archive.fetch("enabled")
        assert_equal TESTERS, archive.fetch("users")
      end
      assert_equal result, publisher.plan
      assert_equal 1, @server.configurations.size
      assert_equal 5, @server.uploads.size
    end
  end

  def test_bad_package_or_access_blocks_every_write
    [
      -> { @server.manifests.values.last.platforms = ["windows-x64"] },
      -> { @server.manifests.values.last.version = "0.6.56" },
      -> { @server.manifests.values.last.build_id = 192 },
      -> { @packages.values.last[1] = "0" * 64 },
      -> { @server.doc["owner"] = "Other" },
      -> { @server.doc["permissions"] = { "publish" => "all" } },
      -> { @server.doc["users"] << "Other" },
      -> { @server.doc["collaborators"] << "Other" },
      -> { @server.branch("beta_windows")["users"] = ["Other"] },
      -> { @server.branch(nil)["enabled"] = true }
    ].each do |change|
      with_release do
        change.call
        assert_raises(RuntimeError, ArgumentError) { publisher.stage!(revision: revision) }
        assert_empty @server.uploads
        assert_empty @server.configurations
      end
    end
  end

  def test_timeout_after_writing_does_not_repeat_an_upload_or_a_public_change
    with_release do
      @server.after_upload = ->(*) { raise Timeout::Error }
      @server.after_configuration = ->(*) { raise Timeout::Error }
      assert_equal :current, activate_release.fetch(:status)
      assert_equal :current, activate_release.fetch(:status)
      assert_equal STAGING.values.sort, @server.uploads.flat_map(&:last).sort
      assert_equal 1, @server.configurations.size
    end
  end

  def test_the_next_release_stays_private_until_switching_all_five_public_branches
    with_release do
      activate_release
      existing = @server.copy(@server.doc.fetch("branches"))
      @packages = installers("0.6.58", 197)
      plan = publisher.plan
      assert_equal :public, plan.fetch(:status)
      assert_equal STAGING.keys.sort, plan.fetch(:pending).sort
      ready = publisher.stage!(revision: plan.fetch(:revision))
      assert_equal :public, ready.fetch(:status)
      assert_empty ready.fetch(:pending)
      assert_nil @server.doc.fetch("users")
      existing.each { |row| assert_equal row, @server.branch(row.fetch("id")) }
      assert_equal 1, @server.configurations.size
      assert_equal :current, publisher.activate!(revision: ready.fetch(:revision), confirm_public: true).fetch(:status)
      assert_equal 2, @server.configurations.size
      assert_equal 10, @server.uploads.size
      assert_equal 16, @server.doc.fetch("branches").size
      (140..144).each { |build| assert_equal TESTERS, @server.branch("old_#{build}").fetch("users") }
      (192..196).each do |build|
        row = @server.branch("old_#{build}")
        refute row.fetch("enabled")
        assert_equal [], row.fetch("users")
      end
      @beta::BRANCHES.each do |target, (id, _)|
        assigned = @server.branch(id).fetch("release_id")
        release = @server.doc.fetch("releases").find { |item| item["id"] == assigned }
        assert_equal "0.6.58", release.fetch("version")
        assert_equal @packages.fetch(target).last, release.fetch("sha256")
      end
    end
  end

  def test_higher_build_numbers_do_not_authorise_a_version_downgrade
    with_release do
      activate_release
      @packages = installers("0.6.9", 197)
      assert_raises(RuntimeError, ArgumentError) { publisher.stage!(revision: revision) }
      assert_equal 5, @server.uploads.size
      assert_equal 1, @server.configurations.size
    end
  end

  def test_different_versions_on_the_existing_beta_branches_require_review_before_staging
    with_release do
      @server.doc.fetch("releases").last["version"] = "0.6.46"
      assert_raises(RuntimeError, ArgumentError) { publisher.stage!(revision: revision) }
      assert_empty @server.uploads
      assert_empty @server.configurations
    end
  end

  def test_invalid_revision_cannot_disable_the_precondition_on_either_write
    with_release do
      [nil, "", revision.to_f, 0, :latest].each do |invalid|
        assert_raises(RuntimeError, ArgumentError) { publisher.stage!(revision: invalid) }
        assert_empty @server.uploads
      end
      publisher.stage!(revision: revision)
      [nil, "", revision.to_f, 0, :latest].each do |invalid|
        assert_raises(RuntimeError, ArgumentError) { publisher.activate!(revision: invalid, confirm_public: true) }
        assert_empty @server.configurations
        assert_equal TESTERS, @server.doc.fetch("users")
      end
    end
  end

  def test_changed_staging_access_cannot_be_promoted
    with_release do
      publisher.stage!(revision: revision)
      @server.branch(STAGING.fetch("linux-arm64"))["users"] = TESTERS.dup
      assert_raises(RuntimeError) { publisher.activate!(revision: revision, confirm_public: true) }
      assert_empty @server.configurations
      assert_equal TESTERS, @server.doc.fetch("users")
    end
  end

  def test_unexpected_changes_to_archived_tester_access_block_the_next_release
    with_release do
      activate_release
      @packages = installers("0.6.58", 197)
      @server.branch("old_140")["users"] = []
      assert_raises(RuntimeError) { publisher.stage!(revision: revision) }
      assert_equal 5, @server.uploads.size
      assert_equal 1, @server.configurations.size
    end
  end

  def test_a_manually_opened_program_without_the_original_tester_archive_cannot_be_updated
    with_release do
      @server.doc["users"] = nil
      assert_raises(RuntimeError) { publisher.stage!(revision: revision) }
      assert_empty @server.uploads
      assert_empty @server.configurations
    end
  end

  def test_resetting_program_access_after_staging_blocks_the_public_switch
    with_release do
      activate_release
      @packages = installers("0.6.58", 197)
      publisher.stage!(revision: revision)
      @server.doc["users"] = TESTERS.dup
      @server.doc["revision"] += 1
      assert_raises(RuntimeError) { publisher.activate!(revision: revision, confirm_public: true) }
      assert_equal 1, @server.configurations.size
      assert_equal TESTERS, @server.doc.fetch("users")
    end
  end

  def test_restarting_after_an_interruption_skips_already_confirmed_files
    with_release do
      @server.before_upload = -> { raise Timeout::Error if @server.uploads.size == 3 }
      assert_raises(RuntimeError, Timeout::Error) { publisher.stage!(revision: revision) }
      assert_equal 3, @server.uploads.size
      @server.before_upload = nil
      plan = publisher.plan
      assert_equal 3, plan.fetch(:pending).size
      completed = @server.uploads.first(2)
      assert_empty publisher.stage!(revision: plan.fetch(:revision)).fetch(:pending)
      assert_equal 6, @server.uploads.size
      assert_empty completed & @server.uploads.drop(2)
      assert_empty @server.configurations
    end
  end

  def test_activation_requires_complete_staging_current_revision_and_explicit_consent
    with_release do
      assert_raises(RuntimeError, ArgumentError) { publisher.activate!(revision: revision, confirm_public: true) }
      assert_raises(RuntimeError, ArgumentError) { publisher.stage!(revision: revision - 1) }
      assert_empty @server.uploads
      publisher.stage!(revision: revision)
      assert_raises(RuntimeError, ArgumentError) { publisher.activate!(revision: revision, confirm_public: false) }
      assert_raises(RuntimeError, ArgumentError) { publisher.activate!(revision: revision - 1, confirm_public: true) }
      assert_empty @server.configurations
      assert_equal TESTERS, @server.doc.fetch("users")
    end
  end

  def test_an_upload_receipt_cannot_override_the_independent_readback
    with_release do
      @server.after_upload = ->(_, release) { release["sha256"] = "f" * 64 }
      assert_raises(RuntimeError) { publisher.stage!(revision: revision) }
      assert_equal 1, @server.uploads.size
      assert_empty @server.configurations
    end
  end

  def test_activation_must_read_back_access_after_the_save
    with_release do
      publisher.stage!(revision: revision)
      @server.after_configuration = ->(doc) { doc["users"] = ["Other"] }
      assert_raises(RuntimeError) { publisher.activate!(revision: revision, confirm_public: true) }
      assert_equal 1, @server.configurations.size
    end
  end
end
