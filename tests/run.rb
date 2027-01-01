require "minitest/autorun"
require "timeout"

module EltenWindow
  class << self
    attr_writer :active, :minimized
    def keyboard_active? = @active != false
    def active_or_child? = keyboard_active?
    def minimized? = @minimized == true
  end
end

module Programs
  def self.platform_target = RUBY_PLATFORM.start_with?("arm64-darwin") ? "osx-arm64" : "windows-x64"
end

module Configuration
  def self.language = "pl-PL"
end
require_relative "../src/lib/communicator/language"
require_relative "../src/lib/communicator/inbox"
require_relative "../src/lib/communicator/message_limits"
require_relative "../src/lib/communicator/storage_checks"
require_relative "../src/lib/communicator/session_files"
require_relative "../src/lib/communicator/hidden_chats"
require_relative "../src/lib/communicator/chat_lists"
require_relative "../src/lib/communicator/media_info"
require_relative "../src/lib/communicator/reactions"
require_relative "../src/lib/communicator/notification_preferences"
require_relative "../src/lib/communicator/message_notices"
require_relative "../src/lib/communicator/message_times"
require_relative "../src/lib/communicator/spoken_duration"
require_relative "../src/lib/communicator/document"
require_relative "../src/lib/communicator/attachment_transfer"
require_relative "../src/lib/communicator/media_cache_file"
require_relative "../src/lib/communicator/media_cache"
require_relative "../src/lib/communicator/media_album"
require_relative "../src/lib/communicator/document_picker"
require_relative "../src/lib/communicator/attachment_list"
require_relative "../src/lib/communicator/technical_log"
require_relative "../src/lib/communicator/diagnostic_trace"
require_relative "../src/lib/communicator/diagnostic_session"
require_relative "../src/lib/communicator/diagnostics"
require_relative "../src/lib/communicator/diagnostic_task"
require_relative "../src/lib/communicator/diagnostic_worker"
require_relative "../src/lib/communicator/source_materials"
require_relative "../src/lib/communicator/telegram_voice_library"
require_relative "../src/lib/communicator/developer_settings"
require_relative "../src/lib/communicator/secret_input"
require_relative "fixture_client"
require_relative "../src/lib/communicator/beeper_actions"
require_relative "../src/lib/communicator/beeper"
require_relative "../src/lib/communicator/oauth_callback"
require_relative "../src/lib/communicator/oauth"
require_relative "../src/lib/communicator/telegram_credentials"
require_relative "../src/lib/communicator/telegram_authorization"
require_relative "../src/lib/communicator/whatsapp_build"
require_relative "../src/lib/communicator/whisper_build"
require_relative "../src/lib/communicator/faster_whisper"
require_relative "../src/lib/communicator/whisper_models"
require_relative "../src/lib/communicator/whisper"
require_relative "../src/lib/communicator/bridge_runtime"
require_relative "../src/lib/communicator/voice_channel"
require_relative "../src/lib/communicator/whatsapp_pipe"
require_relative "../src/lib/communicator/bridge_messages"
require_relative "../src/lib/communicator/telegram_build"
require_relative "../src/lib/communicator/telegram_calls"
require_relative "../src/lib/communicator/telegram_api"
require_relative "../src/lib/communicator/telegram_voice"
require_relative "../src/lib/communicator/telegram_contacts"
require_relative "../src/lib/communicator/telegram_actions"
require_relative "../src/lib/communicator/telegram_uploads"
require_relative "../src/lib/communicator/telegram_albums"
require_relative "../src/lib/communicator/telegram"
require_relative "../src/lib/communicator/telegram_login"
require_relative "../src/lib/communicator/messenger_build"
require_relative "../src/lib/communicator/messenger_probe"
require_relative "../src/lib/communicator/messenger"
require_relative "../src/lib/communicator/messenger_connection"
require_relative "../src/lib/communicator/voice_fetch"
require_relative "../src/lib/communicator/whatsapp_groups"
require_relative "../src/lib/communicator/whatsapp"
require_relative "../src/lib/communicator/connections"
require_relative "../src/lib/communicator/whatsapp_login"
require_relative "../src/lib/communicator/message_reads"
require_relative "../src/lib/communicator/live_history"
require_relative "../src/lib/communicator/new_conversation"
require_relative "../src/lib/communicator/connection_routes"
require_relative "../src/lib/communicator/connection_problems"
require_relative "../src/lib/communicator/resume_signals"
require_relative "../src/lib/communicator/session_resume"
require_relative "../src/lib/communicator/calls"
require_relative "../src/lib/communicator/call_timeline"
require_relative "../src/lib/communicator/call_audio"
require_relative "../src/lib/communicator/call_preferences"
require_relative "../src/lib/communicator/call_input"
require_relative "../src/lib/communicator/voice_stream"
require_relative "../src/lib/communicator/telegram_pcm"
require_relative "../src/lib/communicator/live_calls"
require_relative "../src/lib/communicator/forwarding"
require_relative "../src/lib/communicator/message_deletion"
require_relative "../src/lib/communicator/interrupted_drafts"
require_relative "../src/lib/communicator/schedule_store"
require_relative "../src/lib/communicator/scheduled_messages"
require_relative "../src/lib/communicator/hub"
require_relative "../src/lib/communicator/form_choices"
require_relative "../src/lib/communicator/diagnostic_report"
require_relative "../src/lib/communicator/inbox_view"
require_relative "../src/lib/communicator/inbox_widget"
require_relative "../src/lib/communicator/release_history"
require_relative "../src/lib/communicator/audio_devices"
require_relative "../src/lib/communicator/sound_file"
require_relative "../src/lib/communicator/sounds"
require_relative "../src/lib/communicator/new_conversation_view"
require_relative "../src/lib/communicator/schedule_view"
require_relative "../src/lib/communicator/whatsapp_group_view"
require_relative "../src/lib/communicator/media_storage_settings"
require_relative "../src/lib/communicator/module_settings"
require_relative "../src/lib/communicator/about"
require_relative "../src/lib/communicator/inbox_tools"
require_relative "../src/lib/communicator/hidden_chats_view"
require_relative "../src/lib/communicator/connection_status"
require_relative "../src/lib/communicator/call_view"
require_relative "../src/lib/communicator/connection_recovery"
require_relative "../src/lib/communicator/view"
require_relative "../src/lib/communicator/messenger_verification"
require_relative "../src/lib/communicator/messenger_login"
require_relative "../src/lib/communicator/message_links"
require_relative "../src/lib/communicator/thread_actions"
require_relative "../src/lib/communicator/live_call_view"
require_relative "../src/lib/communicator/message_actions"
require_relative "../src/lib/communicator/voice_player"
require_relative "../src/lib/communicator/voice_recording"
require_relative "../src/lib/communicator/thread_media"
require_relative "../src/lib/communicator/thread_attachments"
require_relative "../src/lib/communicator/thread_video"
require_relative "../src/lib/communicator/telegram_upload_metadata"
require_relative "../src/lib/communicator/thread_transcription"
require_relative "../src/lib/communicator/thread_batch"
require_relative "../src/lib/communicator/thread_extras"
require_relative "../src/lib/communicator/thread_forwarding"
require_relative "../src/lib/communicator/thread_selection"
require_relative "../src/lib/communicator/thread_read_timer"
require_relative "../src/lib/communicator/thread_view"

def _(text)
  text
end

module Session
  class << self
    attr_accessor :token
    def logged? = !token.nil?
    def name = "test"
  end
end

module EltenAPI
  module Tasks
    class Cancelled < StandardError
    end

    class TimedOut < StandardError
    end

    class Busy < StandardError
    end

    class CancellationToken
      def cancel = @cancelled = true

      def raise_if_cancelled!
        raise Cancelled if @cancelled
      end
    end

    def self.run(cancellation_token:, **options)
      Thread.current[:egk_test_ui]&.push(options)
      yield nil, cancellation_token
    end

    def self.start(**)
      result = yield CancellationToken.new
      Struct.new(:result) do
        def done? = true
        def take = Struct.new(:error, :value).new(nil, result)
        def cancel = nil
        def close = nil
      end.new(result)
    end
  end
end

module SimulatedNotificationPresentation
  def presentation = self
  def suppress_default! = @suppressed = true
  def default_suppressed? = @suppressed == true
end

class Host
  attr_accessor :hub, :state, :history_marker
  attr_reader :notices

  def initialize(newest_first: nil)
    @notices = []
    @state = { "newest_first" => newest_first }.compact
    @hidden_files = {}
  end

  def write_json(name, data)
    return @hidden_files[name] = data if name.start_with?("connections-")
    return @history_marker = data if name == "release_history.json"
    return @hidden_files[name] = data if name.start_with?("hidden-")
    @state = data
  end

  def read_json(name, default:)
    return @hidden_files.fetch(name, default) if name.start_with?("connections-")
    return @history_marker || default if name == "release_history.json"
    return @hidden_files.fetch(name, default) if name.start_with?("hidden-")
    @state || default
  end

  def update_json(name, default:)
    value = JSON.parse(JSON.generate(read_json(name, default: default)))
    yield value
    write_json(name, value)
    value
  end

  def notify_local(body, **options)
    notice = Struct.new(:body, :options, :revoked) do
      include SimulatedNotificationPresentation
      def revoke = self.revoked = true
    end.new(body, options, false)
    @notices << notice
    notice
  end
end

class FixtureAPI
  attr_reader :requests, :data
  attr_accessor :closed

  def initialize
    @requests = []
    @data = {
      "accounts" => [
        { "accountID" => "id", "status" => "connected", "network" => "Messenger",
          "user" => { "fullName" => "Test" }, "bridge" => { "provider" => "local", "type" => "messenger" } }
      ],
      "chats?accountIDs=id&limit=40" => { "items" => [chat], "hasMore" => true },
      "chats/%21r%2F1%3Ahost" => chat,
      "chats/%21r%2F1%3Ahost/messages" => {
        "items" => [message, message.merge("id" => "wrong", "accountID" => "other")],
        "hasMore" => true, "oldestCursor" => "/+?"
      },
      "chats/%21r%2F1%3Ahost/messages?cursor=%2F%2B%3F&direction=before" => {
        "items" => [], "hasMore" => true, "oldestCursor" => "/+?"
      },
      "POST chats/%21r%2F1%3Ahost/messages" => { "pendingMessageID" => "pending", "chatID" => "!r/1:host" },
      "POST chats/%21r%2F1%3Ahost/read" => {}
    }
  end

  def message
    { "id" => "m1", "chatID" => "!r/1:host", "accountID" => "id", "isSender" => false,
      "text" => "Żółć", "senderName" => "Józef", "timestamp" => "2026-01-02T18:20:00.000Z" }
  end

  def chat
    { "accountID" => "id", "id" => "!r/1:host", "title" => "Małgorzata", "unreadCount" => 1,
      "preview" => message, "isReadOnly" => false }
  end

  def request(path, token, body = nil, patch: false)
    token.raise_if_cancelled!
    @requests << [path, body]
    prefix = patch ? "PATCH " : "POST "
    result = @data.fetch(body ? prefix + path : path)
    raise result if result.is_a?(Exception)
    result
  end

  def close = @closed = true
end

class CommunicatorTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "session1"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @api = FixtureAPI.new
    @client = Beeper.new(@api)
    @token = EltenAPI::Tasks::CancellationToken.new
  end

  def connect
    @hub.configure(["messenger"], true, true, routes: { "messenger" => "beeper" })
    @hub.connect(@client)
    @hub.inbox.visible.first
  end

  def test_empty_inbox_and_three_connected_services
    screen = InboxView.new(@view, @host)
    assert_equal [:settings], screen.entries.keys
    assert_empty screen.actions
    refute @hub.ready?
    Communicator::FixtureClient.connect(@hub)
    assert_equal %w[telegram whatsapp messenger telegram], @hub.inbox.visible.map { |c| c.account.network }
    assert_includes screen.entries[@hub.inbox.visible[1].key], "Ostatnia wiadomość. Jan"
    assert_equal 2, @hub.inbox.visible.count { |c| c.title == "Ola" }
    @hub.inbox.filter = "messenger"
    chat = @hub.inbox.visible.fetch(0)
    @hub.send_text(chat, "Próba")
    @hub.refresh
    @hub.inbox.filter = nil
    assert_equal chat.key, @hub.inbox.visible.first.key
    assert_includes screen.entries[chat.key], "Ostatnia wiadomość. Ja"
    refute_includes @hub.history(@hub.inbox.visible[1]).items.map(&:text), "Próba"
    @hub.disconnect
    assert_empty @hub.inbox.chats
    assert_equal NETWORKS.keys, @hub.inbox.enabled
    assert_empty @host.state
  end

  def test_identity_across_accounts_and_filter_change
    Communicator::FixtureClient.connect(@hub)
    a = @hub.inbox.visible.first
    b = a.with(account: a.account.with(id: "different"))
    @hub.inbox.replace(Snapshot.new([a,b,a], [], false))
    assert_equal 2, @hub.inbox.visible.size
    @hub.inbox.filter = "telegram"
    @hub.configure(["messenger", "bad"], false, false)
    @hub.refresh
    assert_nil @hub.inbox.filter
    assert_equal ["messenger"], @hub.inbox.visible.map { |c| c.account.network }
    refute @hub.visible?
    assert_raises(Failure) { @hub.send_text(a, "stale") }
  end

  def test_beeper_last_sender_and_outgoing_receipts_are_scoped_to_the_chat
    chat = connect
    list = InboxView.new(@view, @host)
    assert_match(/Ostatnia wiadomość. Józef.*\d\d:\d\d\z/, list.entries[chat.key])
    row = @api.data["chats?accountIDs=id&limit=40"]["items"].first
    row["preview"]["isSender"] = true
    row["preview"]["seen"] = { "self" => true }
    row["participants"] = { "items" => [{ "id" => "self", "isSelf" => true }] }
    row["preview"]["sendStatus"] = { "status" => "SUCCESS" }
    @hub.refresh
    assert_includes list.entries[chat.key], "Ostatnia wiadomość. Ja. Wysłano"
    row["preview"]["seen"]["someone"] = true
    @hub.refresh
    assert_includes list.entries[chat.key], "Wyświetlono"
    row["preview"]["accountID"] = "alien-account"
    @hub.refresh
    refute_includes list.entries[chat.key], "Ostatnia wiadomość"
  end

  def test_inbox_notifications
    Communicator::FixtureClient.connect(@hub)
    box = @hub.inbox
    a = box.visible.first
    update = ->(*chats) { box.replace(Snapshot.new(chats, [], false)) }
    assert_empty update.call(a)
    newer = a.with(preview: "new", time: a.time + 1)
    assert_equal [newer], update.call(newer)
    assert_empty update.call(newer)
    assert_empty update.call(newer.with(preview: nil))
    assert_empty update.call(newer.with(preview: "muted", muted: true))
    assert_empty update.call(newer.with(preview: "read", unread: 0))
    assert_empty update.call(newer, a.with(id: "past", time: a.time - 120)).select { |c| c.id == "past" }
    other = a.with(id: "future", time: a.time + 180)
    assert_equal [other], update.call(newer, other)
  end

  def test_unread_filter_follows_explicit_receipts
    Communicator::FixtureClient.connect(@hub)
    @hub.inbox.filter = :unread
    assert_equal 2, @hub.inbox.visible.size
    chat = @hub.inbox.visible.first
    @hub.mark_read(chat, @hub.history(chat).items.last.id)
    assert_equal ["whatsapp"], @hub.inbox.visible.map { |c| c.account.network }
    assert_equal 4, @hub.inbox.chats.size
    assert_includes InboxView.new(@view, @host).actions.fetch(:filter), "Tylko nieprzeczytane"
  end

  def test_successful_send_only_clears_the_previous_inbox_row
    Communicator::FixtureClient.connect(@hub)
    box = @hub.inbox
    chat = box.visible.first
    box.sent(chat)
    assert_equal 0, box.chats.fetch(chat.key).unread
    assert box.preview_for(box.chats.fetch(chat.key)).last_mine
    newer = chat.with(preview: "new", time: chat.time + 1)
    box.replace(Snapshot.new([newer], [], false))
    box.sent(chat)
    assert_equal newer, box.preview_for(box.chats.fetch(chat.key))
  end

  def test_loaded_prefix_changes_only_with_a_known_read_boundary
    Communicator::FixtureClient.connect(@hub)
    chat = @hub.inbox.visible.find { |item| item.account.network == "whatsapp" }
    items = @hub.history(chat).items
    watch = LiveHistory.new(chat, items, nil)
    page = Page.new(items.last(1), "before")
    client = Object.new
    client.define_singleton_method(:history) { |*| page }
    sources = Object.new
    sources.define_singleton_method(:for_network) { |_| client }
    fresh = Snapshot.new([chat.with(unread: 0)], [], false)
    assert watch.fetch(sources, fresh, nil).items.first.unread
    page = page.with(read_through: :all)
    result = watch.fetch(sources, fresh, nil)
    refute result.items.first.unread
    assert result.items.last.unread
  end

  def test_providers_and_errors
    account = @api.data["accounts"].first
    ["cloud", "self-hosted", "platform-sdk", nil].each do |provider|
      account["bridge"]["provider"] = provider
      result = @client.snapshot(NETWORKS.keys, 40, @token)
      assert_empty result.chats
      assert_equal 3, result.errors.size
    end
    account["bridge"]["provider"] = "local"
    account["status"] = "disconnected"
    assert_empty @client.snapshot(["messenger"], 40, @token).chats
    assert_equal ["accounts"], @api.requests.map(&:first).uniq
  end

  def test_network_allowlist
    account = @api.data["accounts"].first
    [["whatsapp", "WhatsApp", "whatsapp"], ["telegram", "Telegram", "telegram"], ["meta", "Messenger", "messenger"],
     ["meta", "Instagram", nil], ["unknown", "Telegram", nil]].each do |type, network, expected|
      account["bridge"]["type"] = type
      account["network"] = network
      assert_equal Array(expected), @client.snapshot(NETWORKS.keys, 40, @token).chats.map { |c| c.account.network }
    end
  end

  def test_skip_merged_archived_and_foreign_chats
    page = @api.data["chats?accountIDs=id&limit=40"]
    page["items"] += [{"merge"=>{}}, {"mergedIntoChatID"=>"other"}, {"isArchived"=>true},
                      {"accountID"=>"bad"}, {"id"=>".."}].map { |change| @api.chat.merge(change) }
    result = @client.snapshot(["messenger"], 40, @token)
    assert_equal 1, result.chats.size
    assert result.more
  end

  def test_history_does_not_send_receipt
    chat = connect
    page = @hub.history(chat)
    assert_equal ["Żółć"], page.items.map(&:text)
    assert_nil @hub.history(chat, page.cursor).cursor
    assert_empty @api.requests.filter_map(&:last)
    @hub.mark_read(chat, page.items.last.id)
    assert_equal({ "messageID"=>"m1" }, @api.requests.last.last)
  end

  def test_send_checks_identity_before_post
    chat = connect
    ["isReadOnly", "accountID", "title", "id"].each do |field|
      @api.data["chats/%21r%2F1%3Ahost"] = @api.chat.merge(field => (field == "isReadOnly" ? true : "changed"))
      assert_raises(Failure) { @hub.send_text(chat, "Private") }
    end
    @api.data["chats/%21r%2F1%3Ahost"] = @api.chat
    @api.data["accounts"].first["bridge"]["provider"] = "cloud"
    assert_raises(Failure) { @hub.send_text(chat, "Private") }
    assert_empty @api.requests.filter_map(&:last)
  end

  def test_no_retry_after_error
    chat = connect
    @api.data["POST chats/%21r%2F1%3Ahost/messages"] = Failure.new(:offline)
    error = assert_raises(Failure) { @hub.send_text(chat, "Dzień dobry") }
    assert_equal :uncertain, error.reason
    assert_equal [{ "text" => "Dzień dobry" }], @api.requests.filter_map(&:last)
  end

  def test_do_not_disturb_silently_keeps_local_message_without_replaying
    connect
    preview = @api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"]
    EltenAPI::UI.muted = true
    preview["id"] = "muted"
    @hub.refresh
    quiet = @host.notices.fetch(0)
    assert quiet.default_suppressed?
    assert_nil quiet.options[:sound]
    assert_equal @hub.inbox.visible.first.key, @hub.notification_target(quiet.options[:action], quiet)
    EltenAPI::UI.muted = false
    EltenAPI::UI.calls_muted = true
    @hub.refresh
    assert_equal [quiet], @host.notices
    refute quiet.revoked
    assert quiet.default_suppressed?
    preview["id"] = "new"
    @hub.refresh
    assert_equal 2, @host.notices.size
    assert quiet.revoked
    refute @host.notices.last.default_suppressed?
    assert @host.notices.last.options[:sound]
  ensure
    EltenAPI::UI.muted = EltenAPI::UI.calls_muted = false
  end

  def test_sensitive_beeper_preview_never_uses_history_for_automatic_speech
    chat = connect
    preview = @api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"]
    preview.merge!("id" => "private", "isSensitive" => true, "text" => "Private")
    @hub.refresh
    assert_equal "Nowa wiadomość.", @host.notices.last.body
    current = @hub.inbox.chats.fetch(chat.key)
    assert_nil current.preview_text
    assert_equal "Nowa wiadomość.", @hub.message_announcement(current, Struct.new(:id, :text).new("private", "Private"))
  end

  def test_local_notifications_and_disconnect
    chat = connect
    assert_empty @host.notices
    @api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"]["id"] = "second"
    @hub.refresh
    @hub.refresh
    assert_equal 1, @host.notices.size
    notice = @host.notices.first
    assert_equal "Messenger", notice.options[:title]
    assert_equal "Józef, Małgorzata, Żółć", notice.body
    assert_equal chat.key, @hub.notification_target(notice.options[:action])
    assert_nil @hub.notification_target(chat.key)
    @hub.drafts[chat.key] = "treść"
    @hub.send_text(chat, "tekst")
    @hub.tick
    Session.token = "session2"
    @hub.tick
    refute @hub.ready?
    assert_empty @hub.inbox.chats
    assert_empty @hub.drafts
    assert notice.revoked
    assert_nil @hub.notification_target(notice.options[:action])
    assert @api.closed
    assert_equal %w[call_notifications call_preferences custom_without_theme enabled foreground_calls
      group_calls hide_empty_widget interface_language media_storage ms_auto newest_first notification_modules notification_types notifying previews routes show_changes
      sounds thread_updates transcription unread_only unread_sound voice_autoplay
      wa_auto wa_muted_mentions wa_typing whatsapp_voice_prefetch widget], @host.state.keys.sort
  end

  def test_no_disabled_network_after_refresh
    chat = connect
    @hub.send_text(chat, "tekst")
    @hub.tick
    @hub.configure(["telegram"], true, true)
    2.times { @hub.tick }
    assert_empty @hub.inbox.chats
    assert_empty @hub.inbox.errors
    refute @hub.beeper?, "A newly enabled Telegram must not reuse a Messenger-only connection"
    assert @api.closed
    assert_raises(Failure) { @hub.send_text(chat, "tekst") }
  end

  def test_invalid_token_and_cancel
    ["", nil, "x\nY", "x\rother", "x y", "z" * 4097].each do |secret|
      assert_raises(Failure) { LocalAPI.new(secret) }
    end
    local = LocalAPI.new("fake")
    refute_includes local.inspect, "fake"
    @token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { local.request("accounts", @token) }
    local.close
    assert_raises(Failure) { local.request("accounts", EltenAPI::Tasks::CancellationToken.new) }
  end

  def test_changed_account_drops_draft_and_blocks_reply
    chat = connect
    @hub.drafts[chat.key] = "draft"
    @api.data["accounts"].first["user"]["fullName"] = "Other"
    assert_raises(Failure) { @hub.send_text(chat, "text") }
    @hub.refresh
    assert_empty @hub.drafts
    assert_empty @api.requests.filter_map(&:last)
  end

  def test_missing_service_clears_session
    connect
    @api.data["chats?accountIDs=id&limit=40"] = Failure.new(:offline)
    assert_raises(Failure) { @hub.refresh }
    refute @hub.ready?
    assert @api.closed
    assert_empty @hub.inbox.chats
  end

  def test_unavailable_network_does_not_hide_another
    account = @api.data["accounts"].first
    @api.data["accounts"] << account.merge("accountID" => "id2",
      "bridge" => { "provider" => "local", "type" => "telegram" })
    @api.data["chats?accountIDs=id2&limit=40"] = Failure.new(:busy)
    result = @client.snapshot(NETWORKS.keys, 40, @token)
    assert_equal 1, result.chats.size
    assert_includes result.errors, ["telegram", :busy]
  end

  def test_history_marker_is_not_a_preview_when_sending
    @api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"]["isSender"] = true
    assert_nil connect.preview
  end
end

class TransportTest < Minitest::Test
  include Communicator

  class Response
    attr_accessor :open_timeout, :read_timeout, :write_timeout, :max_retries, :code, :payload
    attr_reader :requests, :received_authorization, :received_body

    def initialize
      @code = "200"
      @payload = '["Łódź"]'
      @requests = []
    end

    def request(request)
      @received_authorization = request["Authorization"]&.dup
      @received_body = request.body&.dup
      @requests << request
      yield self
    end

    def read_body
      yield @payload.b
    end
  end

  def setup
    @transport = Response.new
    @local = LocalAPI.new("test123")
    @token = EltenAPI::Tasks::CancellationToken.new
  end

  def run_local(&block)
    calls = []
    transport = @transport
    client = @local.dup
    client.define_singleton_method(:local_http) do
      http = super()
      calls << [http.address, http.port, http.proxy?]
      transport
    end
    block.call(client)
    assert_equal [["127.0.0.1", 23373, false]], calls
    assert_equal 0, @transport.max_retries
    assert_equal 1, @transport.requests.size
  end

  def test_loopback_without_proxy
    run_local { |client| assert_equal ["Łódź"], client.request("accounts", @token) }
    request = @transport.requests.first
    assert_equal "GET", request.method
    assert_equal "/v1/accounts", request.path
    assert_equal "Bearer test123", @transport.received_authorization
    assert_nil request["Authorization"]
    assert_equal "identity", request["Accept-Encoding"]
  end

  def test_beeper_stream_wipes_chunks_even_on_malformed_response
    first = +'["prywatny'
    last = +' tekst"]'
    @transport.define_singleton_method(:read_body) { |&receive| receive.call(first); receive.call(last) }
    run_local { |client| assert_equal ["prywatny tekst"], client.request("accounts", @token) }
    assert_empty first
    assert_empty last
    @transport = Response.new
    partial = +"private"
    @transport.define_singleton_method(:read_body) do |&receive|
      receive.call(partial)
      raise Net::HTTPBadResponse, "private response"
    end
    run_local do |client|
      error = assert_raises(Failure) { client.request("accounts", @token) }
      assert_equal :format, error.reason
      assert_nil error.cause
    end
    assert_empty partial
  end

  def test_utf8_post
    run_local { |client| client.request("chats/test/messages", @token, { "text" => "Próba" }) }
    request = @transport.requests.first
    assert_equal "POST", request.method
    assert_equal({ "text" => "Próba" }, JSON.parse(@transport.received_body))
    refute_includes @transport.received_body, "test123"
    assert_empty request.body
  end

  def test_patch_for_mute
    run_local { |client| client.request("chats/test", @token, { "isMuted" => false }, patch: true) }
    request = @transport.requests.first
    assert_equal "PATCH", request.method
    assert_equal({ "isMuted" => false }, JSON.parse(@transport.received_body))
    refute_includes @transport.received_body, "test123"
    assert_empty request.body
  end

  def test_invalid_reply_clears_encoded_request_and_keeps_draft
    draft = +"Prywatny szkic"
    @transport.payload = '{"invalid":private-response}'
    run_local do |client|
      error = assert_raises(Failure) { client.request("chats/test/messages", @token, { "text" => draft }) }
      assert_equal :format, error.reason
      assert_nil error.cause
    end
    assert_empty @transport.requests.first.body
    assert_nil @transport.requests.first["Authorization"]
    assert_equal "Prywatny szkic", draft
  end

  def test_statuses_and_no_redirects
    { "302" => :service, "307" => :service, "401" => :credentials, "404" => :unavailable, "429" => :busy, "500" => :service }.each do |code, reason|
      @transport = Response.new
      @transport.code = code
      run_local do |client|
        assert_equal reason, assert_raises(Failure) { client.request("accounts", @token) }.reason
        assert_nil @transport.requests.last["Authorization"]
      end
    end
  end

  def test_invalid_responses
    ["\x80".b, "?", "a" * (12 * 1024 * 1024 + 1)].each do |value|
      @transport = Response.new
      @transport.payload = value
      run_local do |client|
        assert_equal :format, assert_raises(Failure) { client.request("accounts", @token) }.reason
      end
    end
  end
end

require_relative "login"
require_relative "inbox_ui"
require_relative "inbox_widget"
require_relative "../src/lib/communicator/composer_edits"
require_relative "../src/lib/communicator/composer"
require_relative "navigation"
require_relative "messenger_verification"
require_relative "secret_input"
require_relative "messenger_login"
require_relative "messenger_probe"
require_relative "messenger_albums"
require_relative "messenger_resume"
require_relative "connection_problems"
require_relative "replies"
require_relative "message_times"
require_relative "sound_file"
require_relative "sounds"
require_relative "whatsapp_pipe"
require_relative "voice_channel"
require_relative "messenger_send_wait"
require_relative "whatsapp"
require_relative "message_reads"
require_relative "telegram"
require_relative "telegram_uploads"
require_relative "telegram_albums"
require_relative "telegram_api"
require_relative "telegram_credentials"
require_relative "thread_actions"
require_relative "conversations"
require_relative "telegram_contacts"
require_relative "new_conversation"
require_relative "whatsapp_groups"
require_relative "message_limits"
require_relative "first_message_retry"
require_relative "beeper_contacts"
require_relative "telegram_voice"
require_relative "thread_extras"
require_relative "forwarding"
require_relative "message_deletion"
require_relative "beeper_actions"
require_relative "group_sounds"
require_relative "thread_filters"
require_relative "inbox_tools"
require_relative "composer_emoji"
require_relative "composer_edits"
require_relative "network_pin"
require_relative "media_info"
require_relative "documents"
require_relative "media_albums"
require_relative "thread_batch"
require_relative "chat_lists"
require_relative "source_loading"
require_relative "release"
require_relative "application_sources"
require_relative "bridge_build"
require_relative "session_files"
require_relative "beeper_whatsapp"
require_relative "whatsapp_resume"
require_relative "connection_routes"
require_relative "whatsapp_pairing"
require_relative "beeper_scenarios"
require_relative "thread_scenarios"
require_relative "session_scenarios"
require_relative "usage_simulation"
require_relative "multi_network"
require_relative "hidden_chats"
require_relative "playback"
require_relative "voice_controls"
require_relative "faster_whisper"
require_relative "whisper"
require_relative "audio_devices"
require_relative "thread_media"
require_relative "thread_video"
require_relative "large_transfers"
require_relative "wa_history"
require_relative "calls"
require_relative "live_calls"
require_relative "test_thread_call_rows"
require_relative "call_audio"
require_relative "voice_stream"
require_relative "telegram_pcm"
require_relative "reactions"
require_relative "notification_preferences"
require_relative "diagnostic_report"
require_relative "diagnostic_session"
require_relative "diagnostic_concurrency"
require_relative "diagnostic_task"
require_relative "diagnostic_worker"
require_relative "diagnostic_vocabulary"
require_relative "log_recovery"
require_relative "log_frames"
require_relative "source_materials"
require_relative "telegram_voice_library"
require_relative "media_storage_settings"
require_relative "media_replay"
require_relative "media_cache"
require_relative "scheduling"
