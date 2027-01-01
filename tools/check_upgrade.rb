# Run in a separate Ruby process with a trusted Elten source tree and local EGK builds.
require "digest"
require "json"
require "tmpdir"
require "zip"
require_relative "binary_architecture"
require_relative "source_delivery"
require_relative "upgrade_profile"

module EgkUpgrade
  SOURCE = File.expand_path("../src", __dir__)
  MANIFEST = JSON.parse(File.read(File.join(SOURCE, "__app.rb"), encoding: "UTF-8")[
    /\A=begin Elten3AppInfo\r?\n(.*?)\r?\n=end Elten3AppInfo/m, 1
  ])
  Package = Data.define(:file, :info, :target, :version, :build)

  # Leave Elten's UUID lookup, registry, unpacking, replacement and rollback intact.
  # The activation hook is also used during rollback. Never start a program runtime.
  module MetadataOnly
    def load_sig(entry, installation_source: nil, **)
      source = discover_source(entry, metadata_only: true)
      raise "Expected a signed Elten application" unless source[:signature_info]
      register_app_entry(entry, uuid: source[:manifest].id, loaded: false, installation_source: installation_source)
    end
  end

  module_function

  def isolate(elten, tmp)
    raise "Use a clean standalone Ruby process" if defined?(::Programs) || defined?(::Dirs) || defined?(::Log)
    root = File.realpath(tmp)
    apps = File.join(root, "src")
    Dir.mkdir(apps)
    Object.const_set(:Dirs, Data.define(:apps, :appsdata).new(apps, root))
    Object.const_set(:Log, Module.new do
      def self.info(*) = nil
      def self.warning(message) = warn(message)
    end)
    require File.join(elten, "src/bootstrap")
    require File.join(elten, "src/eapi/program")
    require File.join(elten, "src/eapi/program_installer")
    Programs.singleton_class.prepend(MetadataOnly)
    Programs::Runtime.define_singleton_method(:new) { |*, **| raise "Application startup forbidden" }
  end

  def inspect_package(file)
    raise "Expected an .eltsetup" unless File.extname(file) == ".eltsetup"
    info = Programs.setup_package_info(file)
    manifest = info.fetch(:manifest).raw
    target, = manifest.fetch("platforms")
    raise "Wrong UUID" unless manifest["id"] == MANIFEST.fetch("id")
    raise "Wrong target" unless MANIFEST.fetch("platforms").include?(target) && manifest["platforms"] == [target]
    raise "Inconsistent setup" unless info[:payload] == manifest.merge("entry" => info[:entry])
    raise "Unexpected entry" unless info[:entry].match?(/\A[\w +.-]+\.eltenapp\z/) && !info[:single_file]
    Zip::File.open(file) do |zip|
      names = zip.entries.map(&:name)
      raise "Ambiguous setup paths" unless names.map(&:downcase).uniq.size == names.size
      zip.entries.each do |entry|
        name = entry.name
        raise "Unexpected ZIP entry" unless entry.file?
        next if name == "__manifest.json" || name == info[:entry]
        raise "Unexpected asset: #{name}" unless name.start_with?("bin/#{target}/", "licenses/") &&
          name.split("/", -1).all? { |part| part.match?(/\A[\w][\w+.-]*\z/) }
      end
    end
    Package.new(file, info, target, manifest.fetch("version"), Integer(manifest.fetch("build_id")))
  end

  def file_hashes(root)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort.filter_map do |name|
      path = File.join(root, name)
      raise "Unexpected symlink: #{name}" if File.symlink?(path)
      [name, Digest::SHA256.file(path).hexdigest] unless File.directory?(path)
    end.to_h
  end

  def install(package)
    entry = Programs.install_package(package.file, info: package.info, installation_source: "file")
    raise "Stale installation or backup" unless Dir.children(Dirs.apps) == [entry]
    record = Programs.installed_entry_for_id(MANIFEST.fetch("id"))
    raise "Missing or incorrect registry entry" unless record&.registered && record.realpath == entry &&
      record.version == package.version && record.build_id == package.build.to_s && record.platforms == [package.target]
    directory = File.join(Dirs.apps, entry)
    actual = file_hashes(directory)
    raise "Unexpected installed files" unless actual.keys == package.info.fetch(:entries).sort
    Zip::File.open(package.file) do |zip|
      actual.each do |name, digest|
        raise "Installed SHA-256 mismatch: #{name}" unless Digest::SHA256.hexdigest(zip.read(name)) == digest
      end
    end
    directory
  end

  def check_current(package, directory)
    target = package.target
    build = MANIFEST.fetch("build_id") + MANIFEST.fetch("platforms").index(target)
    raise "Not the current build" unless package.version == MANIFEST.fetch("version") && package.build == build
    app = Programs::EltenAppPackage.new(File.join(directory, package.info.fetch(:entry)))
    EgkUpgradeProfile.check_sources!(app.code_files)
    SourceDelivery.verify_installer_sources!(target, app.code_files, Dir.glob("licenses/*.zip", base: directory)) do |name|
      File.binread(File.join(directory, name))
    end
    metadata = %w[whatsapp messenger telegram whisper].map do |module_name|
      path = "lib/communicator/#{module_name}_build.rb"
      bytes = app.code_files.fetch(path).b
      raise "Outdated module metadata: #{path}" unless bytes == File.binread(File.join(SOURCE, path))
      bytes
    end.join
    expected = file_hashes(File.join(SOURCE, "bin", target))
    installed = File.join(directory, "bin", target)
    raise "Wrong binary set or SHA-256" unless !expected.empty? && file_hashes(installed) == expected
    expected.each do |name, digest|
      next if name.start_with?("telegram/licenses/")
      raise "SHA-256 absent from signed code: #{name}" unless metadata.include?(digest)
      File.open(File.join(installed, name), "rb") do |io|
        EgkBinaryArchitecture.check!(io, target, name)
      end
    end
  end

  def baseline(current, previous, reinstall:)
    if reinstall
      raise "Reinstall expects one Linux package" if previous || !current.target.start_with?("linux-")
      return current
    end
    return unless previous
    raise "Different targets" unless previous.target == current.target
    raise "Build must increase" unless previous.build < current.build
    previous
  end

  def run(elten, *files, reinstall: false)
    raise ArgumentError unless (1..2).cover?(files.size)
    Dir.mktmpdir("egk-upgrade-", EgkUpgradeProfile.temporary_parent) do |tmp|
      isolate(elten, tmp)
      current, previous = files.reverse.map { |file| inspect_package(file) }
      prior = baseline(current, previous, reinstall: reinstall)
      if prior
        old = install(prior)
        EgkBinaryArchitecture.check_previous_telegram!(old, prior.target, prior.info.fetch(:entries))
        File.binwrite(File.join(old, "bin", prior.target, "obsolete.test"), "obsolete")
        data = Programs.app_data_dir(File.basename(old))
        raise "Unexpected data directory" unless File.dirname(data) == File.join(Dirs.appsdata, "data")
        EgkUpgradeProfile.seed(data)
      end
      destination = install(current)
      check_current(current, destination)
      if prior
        updated = Programs.app_data_dir(File.basename(destination))
        raise "Lost profile data" unless updated == data
        EgkUpgradeProfile.verify!(updated)
        puts "#{current.target}  Installer replacement and synthetic profile integrity  OK"
        system(RbConfig.ruby, File.join(__dir__, "upgrade_profile.rb"), updated, current.target, exception: true)
        EgkUpgradeProfile.verify!(updated)
        puts "#{current.target}  First profile load in isolated Ruby with simulated Elten services  OK"
      end
      scenario = reinstall ? "fresh + reinstall" : previous&.version || "fresh"
      puts "#{current.target}  #{scenario} -> #{current.version}  build #{current.build}  OK"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  reinstall = ARGV.delete("--reinstall")
  unless reinstall ? ARGV.size == 2 : (2..3).cover?(ARGV.size)
    abort "Usage: ruby tools/check_upgrade.rb ELTEN_SOURCE [OLD.eltsetup | --reinstall] NEW.eltsetup"
  end
  source, *files = ARGV.map { |path| File.realpath(path) }
  # Elten reads its trusted program-signing root from resources/ relative to the working directory.
  Dir.chdir(source) { EgkUpgrade.run(source, *files, reinstall: !!reinstall) }
end
