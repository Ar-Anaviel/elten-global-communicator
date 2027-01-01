# frozen_string_literal: true

require_relative "beta" unless defined?(EgkBeta)

module EgkBeta
  class PublicRelease
    STAGING = {
      "windows-x64" => "stage_win_x64", "osx-arm64" => "stage_mac_arm64",
      "windows-arm64" => "stage_win_arm64", "linux-x64" => "stage_lin_x64", "linux-arm64" => "stage_lin_arm64"
    }.freeze
    BETA = BRANCHES.transform_values(&:first).freeze

    def initialize(owner:, testers:, packages:, registration: ENV["EGK_TELEGRAM_FILE"])
      EgkBeta.draft(owner, testers)
      raise ArgumentError, "Expected one installer per platform" unless packages.keys.sort == BETA.keys.sort
      @owner = owner
      @testers = testers.dup
      @packages = packages.transform_values { |path, sha| [File.expand_path(path), sha.downcase] }
      @registration = registration
    end

    def plan
      verify_set!
      summary(read_publication)
    end

    def stage!(revision:, token: nil)
      raise ArgumentError, "An observed revision is required" unless revision.is_a?(Integer)
      verify_set!
      doc = read_publication(revision)
      summary(doc).fetch(:pending).each do |target|
        file, sha = @packages.fetch(target)
        raise "Installer changed" unless Digest::SHA256.file(file).hexdigest == sha
        doc = read_publication(doc.fetch("revision"))
        id = STAGING.fetch(target)
        row = { "id" => id, "name" => "EGK #{target}", "description" => "Private verification",
          "users" => [], "enabled" => true, "priority" => 255, "release_id" => nil }
        proposal = doc.except("releases").merge("branches" => doc.fetch("branches") + [row])
        current = write_and_check(doc, proposal, upload: id) do
          Programs.upload_package(file, uuid: UUID, branches: [id], publication: proposal,
            timeout: 180, cancellation_token: token)
        end
        EgkBeta.verify_upload!(doc, current, @manifests.fetch(target), id, sha)
        doc = current
      end
      summary(doc)
    end

    def activate!(revision:, confirm_public:)
      raise ArgumentError, "Public access requires explicit confirmation" unless confirm_public == true
      raise ArgumentError, "An observed revision is required" unless revision.is_a?(Integer)
      verify_set!
      doc = read_publication(revision)
      state = summary(doc)
      return state if state.fetch(:status) == :current
      raise "Not all installers have been staged" unless state.fetch(:pending).empty?
      proposal = public_configuration(doc)
      current = write_and_check(doc, proposal) { Programs.configure_publication(proposal) }
      result = summary(current)
      raise "Activation not confirmed" unless result.fetch(:status) == :current
      result
    end

    private

    def verify_set!
      @manifests = BETA.keys.to_h do |target|
        file, sha = @packages.fetch(target)
        [target, EgkBeta.verified_public_manifest!(file, sha256: sha, target: target, registration: @registration)]
      end
      builds = @manifests.values.map { |m| m.build_id.to_i }
      unless @manifests.values.map(&:version).uniq.one? && builds.each_cons(2).all? { |a, b| b == a + 1 }
        raise "Installers do not belong to one EGK release"
      end
    end

    def check_owner!
      raise "Wrong account" unless Session.logged? && Session.name == @owner
    end

    def read_publication(revision = :latest)
      check_owner!
      docs = Programs.publications(uuid: UUID)
      raise "Missing or ambiguous publication" unless docs.one?
      doc = docs.first
      raise "Unexpected program or owner" unless doc.fetch("uuid") == UUID && doc.fetch("owner") == @owner
      actual = doc.fetch("revision")
      raise "Unexpected revision" unless actual.is_a?(Integer) && actual.positive? && (revision == :latest || actual.eql?(revision))
      unless !doc.key?("permissions") && doc.fetch("collaborators") == [] && (doc.fetch("users").nil? || testers?(doc["users"]))
        raise "Unexpected access"
      end
      check_assignments!(doc)
      doc
    end

    def testers?(users)
      users.is_a?(Array) && users.map(&:downcase).sort == @testers.map(&:downcase).sort
    end

    def branches(doc) = doc.fetch("branches").to_h { |row| [row.fetch("id"), row] }
    def releases(doc) = doc.fetch("releases").to_h { |item| [item.fetch("id"), item] }

    def version(value)
      raise "Invalid EGK release version" unless value.to_s.match?(/\A\d+\.\d+\.\d+\z/)
      value.to_s.split(".").map(&:to_i)
    end

    def check_cohort!(group)
      versions = group.map { |item| version(item.fetch("version")) }.uniq
      raise "Inconsistent platform versions" unless versions.one? && group.flat_map { |item| item.fetch("platforms") }.sort == BETA.keys.sort
      versions.first
    end

    def check_assignments!(doc)
      rows = branches(doc)
      items = releases(doc)
      ids = rows.values.map { |row| row.fetch("release_id") }.compact
      unless rows.size == doc["branches"].size && ([nil] + BETA.values - rows.keys).empty? &&
          ids.size == rows.size - 1 && ids.uniq.size == ids.size && ids.sort == items.keys.sort &&
          items.values.map { |item| item.fetch("build_id").to_s }.uniq.size == doc["releases"].size
        raise "Unexpected branch or release assignments"
      end
      rows.each do |id, row|
        enabled, users, assigned = row.fetch("enabled"), row.fetch("users"), row.fetch("release_id")
        if id.nil?
          raise "Default branch must remain unpublished" unless enabled == false && users.nil? && assigned.nil?
          next
        end
        release = items.fetch(assigned)
        target = release.fetch("platforms").first
        unless BETA.key?(target) && release["platforms"] == [target] && release.fetch("sha256").match?(/\A[\da-f]{64}\z/i) &&
            assigned.to_s.match?(/\A[1-9]\d*\z/) && release.fetch("build_id").to_s.match?(/\A[1-9]\d*\z/) && !release.fetch("version").to_s.empty?
          raise "Unexpected release metadata"
        end
        case id
        when BETA[target]
          raise "Unexpected beta access" unless enabled == true && users.nil?
        when STAGING[target]
          raise "Unexpected staged release" unless enabled == true && users == [] && matches?(release, target)
        when "old_#{release['build_id']}"
          raise "Unexpected archive access" unless enabled == false && (users == [] || testers?(users))
        else
          raise "Unexpected branch or platform"
        end
      end
      active = BETA.values.map { |id| items.fetch(rows.fetch(id).fetch("release_id")) }
      raise "Cannot downgrade EGK" if (version(@manifests.values.first.version) <=> check_cohort!(active)).negative?
      archived = rows.select { |id, _| id&.start_with?("old_") }.values
      raise "Unexpected release history" unless archived.empty? == !doc.fetch("users").nil?
      groups = archived.sort_by { |row| items.fetch(row.fetch("release_id")).fetch("build_id").to_i }.each_slice(BETA.size)
      groups.with_index do |group, index|
        check_cohort!(group.map { |row| items.fetch(row.fetch("release_id")) })
        unless group.all? { |row| index.zero? ? testers?(row.fetch("users")) : row.fetch("users") == [] }
          raise "Archive audience changed"
        end
      end
    end

    def matches?(release, target)
      manifest = @manifests.fetch(target)
      release.fetch("build_id").to_s == manifest.build_id.to_s && release.fetch("version") == manifest.version &&
        release.fetch("platforms") == manifest.platforms && release.fetch("sha256").downcase == @packages.fetch(target).last
    end

    def summary(doc)
      rows = branches(doc)
      items = releases(doc)
      active = BETA.select { |target, id| matches?(items.fetch(rows.fetch(id).fetch("release_id")), target) }
      staged = STAGING.select { |_, id| rows.key?(id) }
      if active.any?
        raise "Mixed release or restricted access" unless active == BETA && staged.empty? && doc.fetch("users").nil?
        return { status: :current, revision: doc.fetch("revision"), pending: [] }
      end
      prior = items.except(*staged.values.map { |id| rows.fetch(id).fetch("release_id") })
      if prior.values.any? { |item| item.fetch("build_id").to_i >= @manifests.values.first.build_id.to_i }
        raise "Obsolete release or build ID collision"
      end
      { status: doc.fetch("users") ? :closed : :public, revision: doc.fetch("revision"), pending: BETA.keys - staged.keys }
    end

    def public_configuration(doc)
      rows = branches(doc)
      items = releases(doc)
      BETA.each do |target, id|
        row = rows.fetch(id)
        build = items.fetch(row.fetch("release_id")).fetch("build_id")
        archive = "old_#{build}"
        raise "Invalid archive ID" if archive.size > 16 || rows.key?(archive)
        rows[archive] = row.merge("id" => archive, "name" => "EGK #{build}", "description" => "Archived beta",
          "priority" => 255, "users" => doc.fetch("users") || [], "enabled" => false)
        rows[id] = row.merge("release_id" => rows.delete(STAGING.fetch(target)).fetch("release_id"),
          "description" => "Public beta")
      end
      doc.except("releases").merge("users" => nil, "branches" => rows.values)
    end

    def write_and_check(previous, proposal, upload: nil)
      check_owner!
      begin
        yield
      rescue StandardError => error
        failure = error
      end
      current = read_publication
      expected = branches(proposal)
      actual = branches(current)
      expected[upload] = expected.fetch(upload).merge("release_id" => actual.dig(upload, "release_id")) if upload
      confirmed = releases(current)
      unless current.fetch("revision") > previous.fetch("revision") && current.fetch("users") == proposal.fetch("users") &&
          expected == actual && releases(previous).all? { |id, item| confirmed[id] == item }
        raise "Write unconfirmed. Read the publication again before retrying.", cause: failure
      end
      current
    end
  end
end
