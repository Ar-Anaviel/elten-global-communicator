require "digest"
require_relative "telegram_credentials" unless defined?(EgkTelegramCredentials)

module EgkBeta
  UUID = "288980ab-d713-4e39-b8d4-4e912110b145".freeze
  BRANCHES = {
    "windows-x64" => ["beta_windows", "Beta Windows x64"],
    "osx-arm64" => ["beta_macos", "Beta macOS ARM64"],
    "windows-arm64" => ["beta_win_arm64", "Beta Windows ARM64"],
    "linux-x64" => ["beta_linux_x64", "Beta Linux x64"],
    "linux-arm64" => ["beta_linux_arm64", "Beta Linux ARM64"]
  }.freeze
  NEW_BRANCHES = %w[windows-arm64 linux-x64 linux-arm64].map { |target| BRANCHES.fetch(target).first }.freeze

  module_function

  def draft(owner, testers)
    raise ArgumentError unless testers.is_a?(Array) && !testers.empty? && testers.all? { |name| name.is_a?(String) && !name.strip.empty? }
    branches = [{ "id" => nil, "name" => "Default", "enabled" => false, "users" => nil,
      "description" => "", "priority" => 0, "release_id" => nil }]
    BRANCHES.each_value do |id, name|
      branches << { "id" => id, "name" => name, "enabled" => true, "users" => nil,
        "description" => "Zamknięte testy EGK", "priority" => 10, "release_id" => nil }
    end
    { "uuid" => UUID, "name" => "Elten Global Communicator", "owner" => owner,
      "revision" => 0, "users" => testers.dup, "collaborators" => [], "branches" => branches, "releases" => [] }
  end

  def check_access!(doc, owner, testers, target: nil)
    expected = draft(owner, testers).fetch("branches")
    raise "Unexpected program or owner" unless doc.fetch("uuid") == UUID && doc.fetch("owner") == owner
    users = doc.fetch("users")
    unless users.is_a?(Array) && users.map(&:downcase).sort == testers.map(&:downcase).sort && doc.fetch("collaborators") == []
      raise "Unexpected program access"
    end
    rows = doc.fetch("branches")
    if target
      # On upgrade, add only the branch receiving its first package. Do not
      # change other rows or expose branches without a release.
      destination = BRANCHES.fetch(target).first
      existing = rows.map { |row| row.fetch("id") }
      expected.reject! do |branch|
        id = branch.fetch("id")
        next false unless NEW_BRANCHES.include?(id) && !existing.include?(id)
        rows = rows + [branch] if destination == id
        destination != id
      end
    end
    raise "Unexpected branches" unless rows.size == expected.size
    expected.each do |branch|
      row = rows.find { |item| item.fetch("id") == branch["id"] }
      raise "Unexpected branch access" unless row && row.fetch("users").nil? && row.fetch("enabled") == branch["enabled"]
      raise "Default branch has a release" if branch["id"].nil? && row.fetch("release_id")
    end
    doc.merge("branches" => rows)
  end

  def package_info(file, sha256)
    info = Programs.setup_package_info(file)
    manifest = info.fetch(:manifest)
    raise "Wrong package" unless manifest.id == UUID && manifest.platforms.size == 1 &&
      BRANCHES.key?(manifest.platforms.first) && !manifest.version.to_s.empty? && manifest.build_id.to_s.match?(/\A[1-9]\d*\z/)
    raise "Package changed" unless Digest::SHA256.file(file).hexdigest == sha256.downcase
    info
  end

  def verify_public!(file, sha256:, target:, registration: ENV["EGK_TELEGRAM_FILE"])
    verified_public_manifest!(file, sha256: sha256, target: target, registration: registration)
    true
  end

  def verified_public_manifest!(file, sha256:, target:, registration:)
    info = package_info(file, sha256)
    raise "Wrong target" unless info.fetch(:manifest).platforms == [target]
    raise "Registration file required" unless registration.is_a?(String) && !registration.empty?
    EgkTelegramCredentials.verify_package!(file, info, closed_test: false, registration: registration) do |app|
      require_relative "source_delivery" unless defined?(SourceDelivery)
      Zip::File.open(file) do |zip|
        paths = zip.entries.map(&:name)
        raise "Ambiguous setup paths" unless paths.uniq(&:downcase).size == paths.size
        SourceDelivery.verify_installer_sources!(target, app.code_files, paths.grep(%r{\Alicenses/[^/]+\.zip\z}i)) do |name|
          zip.read(name)
        end
      end
    end
    info.fetch(:manifest)
  end

  def publication(owner, testers, target, initial: false)
    raise "Wrong account" unless Session.logged? && Session.name == owner
    docs = Programs.publications(uuid: UUID)
    return draft(owner, testers) if initial && docs.empty?
    raise "Missing or ambiguous publication" unless docs.one?
    doc = docs.first
    raise "Invalid publication revision" unless doc.fetch("revision").is_a?(Integer) && doc["revision"] >= 0
    checked = check_access!(doc, owner, testers, target: target)
    raise "Missing published branch" if !initial && checked["branches"] != doc["branches"]
    checked
  end

  def verify_upload!(previous, current, manifest, branch, sha256)
    raise "Publication revision did not advance" unless current.fetch("revision") > previous.fetch("revision")
    assignments = current.fetch("branches").to_h { |row| [row.fetch("id"), row.fetch("release_id")] }
    previous.fetch("branches").each do |row|
      next if row["id"] == branch
      raise "An unrelated branch changed" unless assignments.fetch(row["id"]) == row.fetch("release_id")
    end
    release_id = assignments.fetch(branch)
    raise "Branch has no release" unless release_id.to_s.match?(/\A[1-9]\d*\z/)
    releases = current.fetch("releases").select do |item|
      item.fetch("id") == release_id || item.fetch("build_id").to_s == manifest.build_id.to_s
    end
    release = releases.first
    unless releases.one? && release.fetch("id") == release_id && release.fetch("build_id").to_s == manifest.build_id.to_s &&
        release.fetch("version") == manifest.version && release.fetch("platforms") == manifest.platforms &&
        release.fetch("sha256").to_s.downcase == sha256.downcase
      raise "Published package does not match the selected branch and local file"
    end
    release
  end

  def publish(file, sha256:, owner:, testers:, token: nil)
    raise "Wrong account" unless Session.logged? && Session.name == owner
    info = package_info(file, sha256)
    manifest = info.fetch(:manifest)
    target = manifest.platforms.first
    branch = BRANCHES.fetch(target).first
    doc = publication(owner, testers, target, initial: true)
    raise "Build ID already in use" if doc.fetch("releases").any? { |item| item.fetch("build_id").to_s == manifest.build_id.to_s }
    EgkTelegramCredentials.verify_package!(file, info, closed_test: true)
    raise "Wrong account" unless Session.logged? && Session.name == owner
    begin
      receipt = Programs.upload_package(file, uuid: UUID, branches: [branch], publication: doc.except("releases"),
        timeout: 180, cancellation_token: token)
    rescue StandardError => error
      upload_error = error
    end
    begin
      current = publication(owner, testers, target)
      release = verify_upload!(doc, current, manifest, branch, sha256)
    rescue StandardError => error
      raise "Upload unconfirmed. Check the publication before retrying.", cause: upload_error || error
    end
    receipt || release
  end
end
