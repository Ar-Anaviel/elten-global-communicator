# frozen_string_literal: true

require "digest/sha2"
require "fileutils"
require "json"
require "tmpdir"

module EgkUpgradeProfile
  SOURCES = %w[language inbox message_limits storage_checks session_files hidden_chats chat_lists media_info reactions
      notification_preferences message_notices message_times spoken_duration document attachment_transfer media_cache_file
      media_cache technical_log diagnostic_trace diagnostic_session diagnostics diagnostic_task diagnostic_worker
      secret_input whatsapp_build whisper_build faster_whisper whisper_models whisper bridge_runtime voice_channel
      whatsapp_pipe bridge_messages telegram_login messenger_build messenger_probe messenger messenger_connection
      voice_fetch whatsapp_groups whatsapp connections message_reads live_history new_conversation connection_routes connection_problems
      resume_signals session_resume calls call_timeline call_audio call_preferences call_input voice_stream telegram_pcm
      live_calls forwarding message_deletion interrupted_drafts schedule_store scheduled_messages hub form_choices release_history audio_devices sound_file
      sounds media_storage_settings].freeze
  PROFILE = "synthetic-upgrade"
  SECOND = "synthetic-override"
  ACCOUNT = "synthetic-messenger"
  THREAD = "synthetic-conversation"
  Host = Data.define(:root) do
    def data_path(name = "") = File.join(root, name)

    def read_json(name, default:)
      path = data_path(name)
      File.file?(path) ? JSON.parse(File.binread(path)) : default
    end
  end

  module_function

  def temporary_parent
    return Dir.tmpdir unless File::ALT_SEPARATOR && Dir.tmpdir.length > 90
    local = File.expand_path("../tmp", __dir__)
    Dir.mkdir(local, 0o700) unless File.exist?(local)
    raise "Invalid update test directory" unless File.directory?(local) && File.realpath(local) == local
    local
  end

  def digest(*parts) = Digest::SHA256.hexdigest(JSON.generate(parts))

  def files
    settings = "settings-#{Digest::SHA256.hexdigest("egc/settings/profile/#{PROFILE}")}.json"
    other = "settings-#{Digest::SHA256.hexdigest("egc/settings/profile/#{SECOND}")}.json"
    hidden = "hidden-#{settings}"
    scope = digest(hidden, "messenger", "direct", ACCOUNT, nil)
    wa = "WhatsApp/#{Digest::SHA256.hexdigest("egc/whatsapp/profile/#{PROFILE}")}"
    ms = "Messenger/#{Digest::SHA256.hexdigest("egc/messenger/profile/#{PROFILE}")}"
    {
      settings => JSON.generate("enabled" => %w[whatsapp messenger], "show_changes" => true,
        "routes" => { "messenger" => "direct" }, "widget" => true, "previews" => ["telegram"], "notifying" => [],
        "wa_auto" => false, "ms_auto" => false, "full_media_text" => false),
      other => JSON.generate("enabled" => [], "interface_language" => "pl", "previews" => %w[telegram messenger whatsapp]),
      hidden => JSON.generate(scope => { digest(scope, THREAD) => 1_700_000_000 }),
      "#{wa}/session.dpapi" => "synthetic-whatsapp-session",
      "#{wa}/history.dpapi" => "synthetic-whatsapp-history",
      "#{ms}/session.dpapi" => "synthetic-messenger-session"
    }
  end

  def seed(root)
    FileUtils.mkdir_p(root, mode: 0o700)
    raise "Expected an empty synthetic profile" unless Dir.empty?(root) && !File.symlink?(root)
    files.each do |name, bytes|
      path = File.join(root, name)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      File.open(path, "wbx", 0o600) { |out| out.write(bytes) }
    end
  end

  def verify!(root)
    files.each do |name, bytes|
      path = File.join(root, name)
      unless File.file?(path) && File.realpath(path) == File.expand_path(path) &&
          File.stat(path).nlink == 1 && File.binread(path) == bytes
        raise "Synthetic profile changed during replacement"
      end
    end
    true
  end

  def check_sources!(code_files)
    SOURCES.each do |name|
      path = "lib/communicator/#{name}.rb"
      raise "Profile test source mismatch: #{path}" unless code_files.fetch(path).b == File.binread(File.join(__dir__, "../src", path))
    end
  end

  def first_open!(root, target)
    verify!(root)
    raise "Use an isolated Ruby process" if defined?(::Programs) || defined?(::Session) || defined?(::Communicator)
    Object.const_set(:Programs, Data.define(:platform_target).new(target))
    Object.const_set(:Configuration, Data.define(:language).new("fr-FR"))
    session = Object.const_set(:Session, Struct.new(:name, :token, :logged?).new(PROFILE, "test", true))
    SOURCES.each { |name| require_relative "../src/lib/communicator/#{name}" }
    # The target may be Linux while the installer check is running on Windows.
    log = Data.define(:available?).new(false)
    Communicator::TechnicalLog.define_singleton_method(:new) { |_host| log }
    host = Host.new(root)
    hub = Communicator::Hub.new(host)
    raise "Unexpected startup" unless !hub.connected? && hub.configured.sort == %w[messenger whatsapp] &&
      hub.direct?("messenger") && !hub.wa_auto && !hub.ms_auto && hub.previews.empty? && hub.notifying.empty?
    raise "Unexpected default language" unless hub.interface_language == "auto" && Communicator::Language.code == "fr"
    raise "Missing session" unless hub.saved_whatsapp? && hub.saved_messenger?
    account = Communicator::DirectAccount.for_session(nil, "messenger", ACCOUNT)
    sources = Communicator::Connections.new(messenger: Data.define(:account).new(account))
    hidden = proc { Communicator::HiddenChats.new(host, Communicator::SessionFiles.settings_path) { sources } }
    key = ["messenger", ACCOUNT, THREAD]
    raise "Hidden conversations not restored" unless hidden.call.include?(key, account)
    session.name = SECOND
    hub.check_session
    raise "Profile data leaked" if hub.saved_whatsapp? || hub.saved_messenger? || hidden.call.include?(key, account)
    raise "Profile settings leaked" unless hub.configured.empty? && hub.previews.sort == %w[messenger telegram whatsapp] &&
      hub.interface_language == "pl" && Communicator::Language.code == "pl"
    hub.diagnostics.close
    verify!(root)
  end
end

EgkUpgradeProfile.first_open!(*ARGV) if $PROGRAM_NAME == __FILE__
