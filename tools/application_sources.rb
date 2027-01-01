# frozen_string_literal: true

require "digest"
require "stringio"
require "zip"

module ApplicationSources
  ROOT = File.realpath("..", __dir__)
  ARCHIVE = "licenses/egk-source.zip"
  GPL = "licenses/gpl3.txt"
  GPL_SHA256 = "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903"
  HASHES = "RUBY-SHA256"
  ENTRY = "__app.rb"
  CREDENTIALS = "lib/communicator/telegram_credentials.rb"
  CATALOGUE = "lib/communicator/source_materials.rb"
  TEMPLATES = [ENTRY, CREDENTIALS, CATALOGUE].freeze
  INPUTS = (%w[
    LICENSE.md docs/BUILDING.md
    tools/application_sources.rb tools/binary_architecture.rb tools/bridge_build.rb
    tools/bridge_builds.json tools/bridge_sources.rb tools/build.rb tools/build_telegram_macos.py
    tools/check_source_delivery.rb tools/check_upgrade.rb tools/check_windows_update.rb
    tools/source_delivery.rb tools/telegram_credentials.rb tools/telegram_sources.rb tools/upgrade_profile.rb
    tools/telegram-sources/README.md tools/telegram-sources/inputs.rb tools/telegram-sources/history_inputs.rb
    tools/telegram-sources/posix_inputs.rb tools/telegram-sources/prepare.ps1 tools/telegram-sources/recipes.rb
    tools/telegram-sources/test.rb tools/telegram-sources/windows.md
  ] + TEMPLATES.map { |name| "src/#{name}" }).sort.freeze

  module_function

  def verify_licence!(bytes)
    raise "Unexpected GNU GPL version 3 text" unless Digest::SHA256.hexdigest(bytes) == GPL_SHA256
    true
  end

  def ruby_paths(entry)
    paths = entry.scan(/^require_relative "(lib\/communicator\/\w+)"\r?$/).flatten.map { |name| "#{name}.rb" }
    paths << ENTRY
    unless (TEMPLATES - paths).empty? && paths.uniq(&:downcase).size == paths.size
      raise "Missing or duplicate EGK Ruby source"
    end
    paths
  end

  def read_input(root, name)
    path = File.join(root, name)
    unless File.realpath(path) == path && File.lstat(path).file? && File.stat(path).nlink == 1
      raise "Not a regular EGK source: #{name}"
    end
    bytes = File.binread(path)
    text = bytes.dup.force_encoding("UTF-8")
    unless text.valid_encoding? && !text.empty? && !text.start_with?("\uFEFF") && !text.include?("\0")
      raise "Invalid EGK source: #{name}"
    end
    if text.match?(%r{(?:\b[a-z]:[\\/]Users[\\/]|/(?:home|Users)/[^\s/]+/|^-----BEGIN (?:[\w ]+ )?PRIVATE KEY-----)}i)
      raise "Review private data in #{name}"
    end
    bytes
  end

  def hashes(files, paths)
    raise "Unexpected EGK code files" unless files.keys.sort == paths.sort
    (paths - TEMPLATES).sort.map { |name| "#{Digest::SHA256.hexdigest(files.fetch(name))}  #{name}\n" }.join
  end

  def contents(root)
    files = INPUTS.to_h { |name| [name, read_input(root, name)] }
    raise "Missing EGK licence notice" unless files.fetch("LICENSE.md").include?("GPL-3.0-only")
    credentials = files.fetch("src/#{CREDENTIALS}").gsub("\r\n", "\n")
    unless credentials == "module Communicator\n  module TelegramCredentials\n    API_ID = nil\n    def self.api_hash = nil\n  end\nend\n"
      raise "Expected the blank Telegram registration template"
    end
    raise "Expected the unstaged source catalogue" unless files.fetch("src/#{CATALOGUE}").match?(/^    CATALOGUE = nil\r?$/)
    paths = ruby_paths(files.fetch("src/#{ENTRY}"))
    code = paths.to_h { |name| [name, files["src/#{name}"] || read_input(root, "src/#{name}")] }
    files.merge(HASHES => hashes(code, paths))
  end

  def verify!(bytes, code_files: nil, root: ROOT)
    expected = contents(root)
    Zip::File.open_buffer(StringIO.new(bytes)) do |archive|
      raise "Unexpected EGK source archive entries" unless archive.entries.map(&:name).sort == expected.keys.sort
      expected.each do |name, data|
        entry = archive.get_entry(name)
        unless entry.file? && entry.size == data.bytesize && archive.read(name).b == data
          raise "EGK source mismatch: #{name}"
        end
      end
    end
    if code_files
      paths = ruby_paths(expected.fetch("src/#{ENTRY}"))
      raise "EGK Ruby source mismatch" unless hashes(code_files, paths) == expected.fetch(HASHES)
    end
    true
  end

  def create(destination, root: ROOT)
    files = contents(root)
    buffer = Zip::OutputStream.write_buffer do |archive|
      files.each do |name, data|
        archive.put_next_entry(name)
        archive.write(data)
      end
    end
    verify!(buffer.string, root: root)
    File.open(destination, "wbx", 0o600) { |io| io.write(buffer.string) }
  end

  def restore!(code_files, root: ROOT)
    paths = ruby_paths(read_input(root, "src/#{ENTRY}"))
    unless hashes(code_files, paths) == read_input(root, HASHES)
      raise "Use the .eltenapp from the same EGK release as the source archive"
    end
    destinations = (paths - TEMPLATES).to_h { |name| [name, File.join(root, "src", name)] }
    destinations.each_value do |path|
      directory = File.dirname(path)
      unless File.realpath(directory) == directory && !File.exist?(path) && !File.symlink?(path)
        raise "Extract the source archive into a new directory"
      end
    end
    destinations.each do |name, path|
      File.open(path, "wbx", 0o600) { |file| file.write(code_files.fetch(name).b) }
    end
    destinations.size
  end
end

if $PROGRAM_NAME == __FILE__
  abort "Usage: ruby tools/application_sources.rb ELTEN_SOURCE PACKAGE.eltenapp" unless ARGV.length == 2
  require "zstd-ruby"
  source, package = ARGV.map { |path| File.realpath(path) }
  Dir.chdir(source) do
    require File.join(source, "src/eapi/program")
    app = Programs::EltenAppPackage.new(package)
    abort "Expected a signed Elten application" unless app.signature_info
    puts "Restored #{ApplicationSources.restore!(app.code_files)} Ruby sources"
  end
end
