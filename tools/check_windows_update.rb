# Standalone Windows test. Only use a trusted Elten source tree and EGK's local, pinned helpers.
require "tmpdir"
require "fileutils"
require "digest/sha2"
require_relative "upgrade_profile"
require_relative "binary_architecture"

module EgkWindowsUpdate
  SOURCE = File.expand_path("../src", __dir__)
  Failure = Class.new(StandardError)
  Host = Data.define(:assets, :cache) do
    def asset_path(name) = File.join(assets, name)
    def cache_path(name = "") = File.join(cache, name)
    def data_path(name = "") = File.join(File.dirname(assets), "synthetic", name)
  end

  module_function

  def load_sources(elten, target)
    raise Failure, "Use a clean Windows Ruby process" unless File::ALT_SEPARATOR && !defined?(::EltenAPI) &&
      !defined?(::Session) && !defined?(::Programs) && !defined?(::Communicator)
    Object.const_set(:Programs, Data.define(:platform_target).new(target))
    Object.const_set(:Session, Module.new { def self.logged? = false })
    require File.join(elten, "src/platforms/windows/ri/win32structs")
    require File.join(elten, "src/platforms/windows/eapi/childprocess")
    %w[inbox message_limits storage_checks secret_input whatsapp_build messenger_build source_materials telegram_voice_library telegram_build whisper_build bridge_runtime voice_channel diagnostic_trace whatsapp_pipe
       messenger_probe telegram_calls telegram_api technical_log diagnostic_session diagnostics bridge_messages spoken_duration messenger].each do |name|
      require File.join(SOURCE, "lib/communicator", name)
    end
  end

  def assets(target)
    telegram = Communicator::TelegramBuild::BY_TARGET.fetch(target)
    files = {
      "egc-whatsapp.exe" => Communicator::WhatsAppBuild::DIGESTS.fetch(target),
      "egc-messenger.exe" => Communicator::MessengerBuild::DIGESTS.fetch(target)
    }.merge(telegram.transform_keys { |name| "telegram/#{name}" })
    files.transform_keys { |name| "bin/#{target}/#{name}" }
  end

  def stage(directory, files)
    files.each do |relative, digest|
      source = File.join(SOURCE, relative)
      raise Failure, "Source SHA-256 mismatch for #{relative}" unless File.lstat(source).file? &&
        Digest::SHA256.file(source).hexdigest == digest
      path = File.join(directory, relative)
      FileUtils.mkdir_p(File.dirname(path))
      FileUtils.copy_file(source, path)
      raise Failure, "Copy SHA-256 mismatch for #{relative}" unless Digest::SHA256.file(path).hexdigest == digest
    end
  end

  def stage_previous(directory, target, files, setup, sha256)
    require_relative "check_upgrade"
    raise Failure, "Set both EGK_PREVIOUS_WINDOWS_SETUP and EGK_PREVIOUS_WINDOWS_SHA256" unless
      setup.is_a?(String) && !setup.empty? && sha256.to_s.match?(/\A[0-9a-f]{64}\z/i)
    current = EgkUpgrade::MANIFEST
    build = current.fetch("build_id") + current.fetch("platforms").index(target)
    archive = File.join(File.dirname(directory), "trusted-previous.eltsetup")
    File.open(archive, "wbx", 0o600) { |out| IO.copy_stream(setup, out) }
    raise Failure, "Previous installer SHA-256 mismatch" unless Digest::SHA256.file(archive).hexdigest == sha256.downcase
    previous = Zip::File.open(archive) do |zip|
      setup = JSON.parse(zip.read("__manifest.json"))
      manifest = setup["payload"] if setup.is_a?(Hash) && %w[application app].include?(setup["type"].to_s.downcase)
      unless manifest.is_a?(Hash) && manifest["id"] == current.fetch("id") && manifest["platforms"] == [target] &&
          Integer(manifest["build_id"], exception: false)&.between?(1, build - 1)
        raise Failure, "Unexpected previous installer"
      end
      files.keys.to_h do |name|
        entry = zip.find_entry(name)
        raise Failure, "Missing previous helper: #{name}" unless entry&.file? && entry.size.positive?
        path = File.join(directory, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, "wbx", 0o600) do |out|
          entry.get_input_stream { |io| IO.copy_stream(io, out) }
        end
        File.open(path, "rb") { |io| EgkBinaryArchitecture.check!(io, target, name) }
        [name, Digest::SHA256.file(path).hexdigest]
      end
    end
    unless previous.any? { |name, digest| name.end_with?(".exe") && files.fetch(name) != digest }
      raise Failure, "Earlier installer has identical helper executables"
    end
    previous.freeze
  end

  def previous_classes(target, previous)
    prefix = "bin/#{target}/"
    classes = [Communicator::MessengerPipe, Communicator::WhatsAppPipe].map do |base|
      digest = previous.fetch("#{prefix}#{base::HELPER}.exe")
      Class.new(base) do
        define_method(:expected_sha256) { |_| digest }
        private :expected_sha256
      end
    end
    prefix += "telegram/"
    telegram = previous.filter_map { |path, sha| [File.basename(path), sha] if path.start_with?(prefix) }.to_h.freeze
    classes << Class.new(Communicator::TelegramPipe) do
      define_method(:windows_files) { |_| telegram }
      define_method(:verified_path) do
        files = telegram.to_h { |name, sha| [name, verify_asset(prefix + name, sha, executable: name.end_with?(".exe"))] }
        files.fetch("egc-telegram.exe")
      end
      private :windows_files, :verified_path
    end
  end

  # ChildProc.close clears its handle even when a process has not exited.
  # Keep a non-inheritable duplicate to wait on the exact child, independent of PID reuse.
  def kernel(name, *args)
    Fiddle::Function.new(EltenAPI::PROCESS_KERNEL32[name], args, EltenAPI::F_INT, EltenAPI::WINAPI_ABI)
  end

  def observe(pipe)
    child = pipe.instance_variable_get(:@process)
    raise Failure, "ChildProc was not started" unless child.is_a?(EltenAPI::ChildProc) && child.running?
    ptr, int = EltenAPI::F_PTR, EltenAPI::F_INT
    duplicate = kernel("DuplicateHandle", ptr, ptr, ptr, ptr, int, int, int)
    out = EltenWin32.pointer_buffer
    raise Failure, "Cannot observe child" if duplicate.call(-1, child.pid, -1, out, 0, 0, 2).zero?
    EltenWin32.pointer_value(out)
  end

  def hello(pipe, previous: false)
    result = pipe.call({ "op" => "hello" }, nil, timeout: 25)
    raise Failure, "Unexpected helper response" unless result["ok"] && result["protocol"] == 1
    if pipe.is_a?(Communicator::TelegramPipe) && !previous
      raise Failure, "Unexpected TDLib version" unless result["version"] == Communicator::TelegramBuild.version
      media = Communicator::TelegramBuild.calls_available?(Communicator.binary_target)
      unless result["live_pcm"] == (media ? "pcm48" : nil)
        raise Failure, "Telegram helper is out of date or advertises the wrong media capability"
      end
    end
    if (pipe.is_a?(Communicator::MessengerPipe) || pipe.is_a?(Communicator::WhatsAppPipe)) && result["voice_call"] != "pcm48"
      raise Failure, "#{pipe.class} does not advertise voice calls"
    end
    if %w[live_av video_call native_mac_video video_display video_capture].any? { |key| result[key] }
      raise Failure, "An audio-only helper advertised video"
    end
    result
  end

  def check_messenger_history(pipe)
    # A fresh helper has no session. Valid requests must reach the offline
    # check, whereas a mismatch between Ruby and the Go parser returns format.
    account = Communicator::Account.new("messenger", "123", "")
    chat = Data.define(:account, :id).new(account, "456")
    client = Communicator::Messenger.new(pipe, Communicator::Diagnostics.new)
    client.instance_variable_set(:@account, account)
    requests = {
      opening: -> { client.recent_history(chat, nil, opening: true) },
      refresh: -> { client.recent_history(chat, nil, opening: false) },
      current: -> { client.history(chat, nil, nil) },
      older: -> { client.history(chat, "1200", nil) }
    }
    requests.each do |name, run|
      run.call
      raise Failure, "Messenger accepted #{name} without a session"
    rescue Communicator::Failure => e
      raise Failure, "Messenger history #{name} returned #{e.reason}" unless e.reason == :offline
    end
  end

  def run_helpers(host, classes, previous: false)
    wait = kernel("WaitForSingleObject", EltenAPI::F_HANDLE, EltenAPI::F_INT)
    pipes = classes.map { |klass| klass.new(host) }
    handles = []
    replies = pipes.map do |pipe|
      reply = hello(pipe, previous: previous)
      handles << observe(pipe)
      check_messenger_history(pipe) if !previous && pipe.is_a?(Communicator::MessengerPipe)
      reply
    end
    raise Failure, "Helper exited before replacement" unless handles.all? { |h| wait.call(h, 0) == 258 }
    yield
    pipes.each_with_index do |pipe, i|
      raise Failure, "Helper changed during replacement" unless hello(pipe, previous: previous) == replies[i] && wait.call(handles[i], 0) == 258
    end
  ensure
    pipes&.each(&:shutdown)
    begin
      while handles && !handles.empty?
        handle = handles.first
        raise Failure, "Helper still running after shutdown" unless wait.call(handle, 20_000).zero?
        EltenAPI::CLOSE_HANDLE.call(handles.shift)
      end
      pipes&.each do |pipe|
        worker = pipe.instance_variable_get(:@worker)
        raise Failure, "Pipe worker did not exit" if worker && !worker.join(5)
      end
      raise Failure, "Runtime cache was not cleaned" unless Dir.empty?(host.cache)
    ensure
      handles&.each do |handle|
        if wait.call(handle, 0) == 258
          EltenAPI::TERMINATE_PROCESS.call(handle, 1)
          wait.call(handle, 5_000)
        end
        EltenAPI::CLOSE_HANDLE.call(handle)
      end
    end
  end

  def check(target, legacy, env: ENV)
    Dir.mktmpdir("egk-windows-update-", EgkUpgradeProfile.temporary_parent) do |tmp|
      root = File.realpath(tmp)
      host = Host.new(File.join(root, "installed"), File.join(root, "cache"))
      Dir.mkdir(host.cache)
      old = File.join(root, "previous")
      files = assets(target)
      if legacy
        exe = "bin/#{target}/egc-messenger.exe"
        stage(host.assets, files.slice(exe))
        original = Class.new(Communicator::MessengerPipe) do
          private
          def launch = start_process(verified_path)
        end
        run_helpers(host, [original]) do
          begin
            FileUtils.mv(host.assets, old)
            File.delete(File.join(old, exe))
            raise Failure, "Legacy launch allowed both moving the folder and deleting the live executable"
          rescue Errno::EACCES, Errno::EBUSY, Errno::EPERM => error
            raise unless error.message.include?("egc-messenger.exe")
            puts "#{target}  Legacy Messenger lock reproduced (#{error.class} on egc-messenger.exe)"
          end
        end
      else
        staged = File.join(root, "staged")
        current = [Communicator::MessengerPipe, Communicator::WhatsAppPipe, Communicator::TelegramPipe]
        setup, sha256 = env.values_at("EGK_PREVIOUS_WINDOWS_SETUP", "EGK_PREVIOUS_WINDOWS_SHA256")
        previous = stage_previous(host.assets, target, files, setup, sha256) if setup || sha256
        stage(host.assets, files) unless previous
        stage(staged, files)
        EgkUpgradeProfile.seed(host.data_path)
        classes = previous ? previous_classes(target, previous) : current
        run_helpers(host, classes, previous: !!previous) do
          FileUtils.mv(host.assets, old)
          FileUtils.mv(staged, host.assets)
          FileUtils.remove_entry(old)
          raise Failure, "Replacement was incomplete" if File.exist?(old) || !File.directory?(host.assets)
          EgkUpgradeProfile.verify!(host.data_path)
        end
        run_helpers(host, current) { EgkUpgradeProfile.verify!(host.data_path) }
        EgkUpgradeProfile.verify!(host.data_path)
        puts "#{target}  #{previous ? 'Earlier installer with different executable hashes' : 'Same helper files'} -> current helpers"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  legacy = ARGV.delete("--reproduce-legacy")
  source, target = ARGV
  target ||= "windows-x64"
  unless ARGV.size.between?(1, 2) && %w[windows-x64 windows-arm64].include?(target)
    abort "Usage: ruby tools/check_windows_update.rb ELTEN_SOURCE [windows-x64|windows-arm64] [--reproduce-legacy]"
  end
  begin
    EgkWindowsUpdate.load_sources(File.realpath(source), target)
    EgkWindowsUpdate.check(target, true) if legacy
    EgkWindowsUpdate.check(target, false)
    puts "#{target}  Replaced installation with three live helpers, verified replies, process exit and empty cache  OK"
  rescue EgkWindowsUpdate::Failure => e
    abort "Windows update test failed: #{e.message}"
  rescue StandardError, LoadError => e
    abort "Windows update test failed: #{e.class}#{": #{e.reason}" if e.respond_to?(:reason)}"
  end
end
