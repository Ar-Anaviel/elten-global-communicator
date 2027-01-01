class TelegramAPITest < Minitest::Test
  include Communicator

  class Pipe
    attr_reader :closed, :events, :requests, :operations
    attr_accessor :reject, :version, :reject_method, :storage_failure, :premium, :caption_limit
    attr_reader :key_size

    def initialize
      @events, @requests, @operations = [], [], []
      @version = Communicator::TelegramBuild.version
    end

    def event(type, fields = {})
      @events << fields.merge("@type" => type, "@client_id" => 12)
    end

    def state(suffix)
      event("updateAuthorizationState", "authorization_state" => { "@type" => "authorizationState#{suffix}" })
    end

    def call(data, token)
      token.raise_if_cancelled!
      @operations << data.fetch("op")
      if storage_failure && %w[check_workspace start].include?(data["op"])
        raise Communicator::Failure.new(:td_storage)
      end
      case data.fetch("op")
      when "hello" then { "protocol" => 1, "version" => version }
      when "check_workspace" then { "ok" => true }
      when "start" then { "client_id" => 12, "directory" => "temporary-test" }
      when "receive" then { "event" => @events.shift }
      when "logout"
        raise Communicator::Failure.new(reject) if reject
        { "ok" => true }
      when "send"
        query = data.fetch("query")
        @key_size = query["database_encryption_key"].unpack1("m0").bytesize if query.key?("database_encryption_key")
        @requests << query
        extra = query.fetch("@extra")
        if reject && (!reject_method || reject_method == query["@type"])
          event("error", "@extra" => extra, "code" => reject, "message" => "sensitive fault")
          return {}
        end
        event("ok", "@extra" => "previous-attempt")
        case query.fetch("@type")
        when "getAuthorizationState"
          state("WaitTdlibParameters")
          event("authorizationStateWaitTdlibParameters", "@extra" => extra)
        when "getMe" then event("user", "@extra" => extra, "id" => 501, "first_name" => "Test", "is_premium" => !!premium)
        when "getPremiumLimit"
          event("premiumLimit", "@extra" => extra, "type" => query["limit_type"],
            "default_value" => 1024, "premium_value" => caption_limit)
        when "getChats" then event("chats", "@extra" => extra, "chat_ids" => [])
        when "discardCall", "setOption", "deleteMessages" then event("ok", "@extra" => extra)
        else
          event("ok", "@extra" => extra)
          state({ "setTdlibParameters" => "WaitPhoneNumber", "setAuthenticationPhoneNumber" => "WaitCode",
            "checkAuthenticationCode" => "WaitPassword", "checkAuthenticationPassword" => "Ready" }.fetch(query["@type"]))
        end
        {}
      else raise "Unexpected operation"
      end
    end

    def shutdown = @closed = true
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["telegram"], false, false)
    @pipe = Pipe.new
    @token = EltenAPI::Tasks::CancellationToken.new
    @api = TelegramAPI.new(@pipe, @hub.diagnostics)
  end

  def login_input(step)
    { td_parameters: { "api_id" => 5, "api_hash" => +"private_hash" }, td_phone: +"+12025550143",
      td_code: +"123456", td_password: +"private_password" }.fetch(step)
  end

  def connection_update(state)
    @pipe.event("updateConnectionState", "state" => { "@type" => "connectionState#{state}" })
  end

  def test_tdlib_language_follows_elten_until_explicitly_overridden_in_egk
    original = Configuration.method(:language)
    locale = "fr-FR"
    Configuration.define_singleton_method(:language) { locale }
    connect
    params = @pipe.requests.find { |request| request["@type"] == "setTdlibParameters" }
    assert_equal "fr", params.fetch("system_language_code")
    auth = TelegramAuthorization.new(12, @hub.diagnostics)
    parameters = login_input(:td_parameters).merge("database_directory" => "test",
      "files_directory" => "test", "database_encryption_key" => "test")
    [["fr-FR", "pl", "pl"], ["pl_PL", "en", "en"], ["PL-pl", "auto", "pl"],
      ["en-GB", "auto", "en"], ["fr", "auto", "fr"], [nil, "auto", "en"], ["invalid", "auto", "en"]].each do |elt, choice, expected|
      locale = elt
      @hub.configure(["telegram"], false, false, interface_language: choice)
      assert_equal expected, auth.send(:parameters, parameters).fetch("system_language_code")
      assert_equal expected == "pl", Language.polish?
    end
  ensure
    Language.select("auto")
    Configuration.define_singleton_method(:language, original)
  end

  def test_connection_outage_keeps_the_session_and_recovers_through_the_same_queue
    clock = 50
    @hub.define_singleton_method(:monotonic) { clock }
    connect
    polls = -> { @pipe.requests.count { |q| q["@type"] == "getChats" } }
    assert_equal 1, polls.call
    connection_update("WaitingForNetwork")
    @hub.refresh
    assert_equal :busy, @hub.connection_failure("telegram")
    clock += 59
    connection_update("ConnectingToProxy")
    @hub.refresh
    @hub.send(:check_connection_delays)
    assert_empty @host.notices
    clock += 1
    connection_update("Connecting")
    @hub.refresh
    @hub.send(:check_connection_delays)
    assert_equal 1, @host.notices.size
    assert_equal "Telegram", @host.notices.first.options[:title]
    @pipe.event("updateConnectionState", "state" => "not a connection")
    connection_update("UnknownPrivateValue")
    @hub.refresh
    @hub.send(:check_connection_delays)
    assert_equal 1, @host.notices.size
    assert_equal :busy, @hub.connection_failure("telegram")
    assert_equal 1, polls.call
    assert @hub.telegram?
    refute @pipe.closed
    connection_update("Updating")
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert @host.notices.first.revoked
    assert_equal 2, polls.call
    connection_update("Ready")
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert_equal 2, polls.call
    assert_equal 1, @pipe.operations.count("start")
    refute_includes @pipe.operations, "logout"
    report = @hub.diagnostics.report
    %w[connection_waiting connection_proxy connection_connecting connection_updating connection_ready].each do |step|
      assert_includes report, "td_step=#{step}"
    end
    refute_includes report, "UnknownPrivateValue"
  end

  def test_network_loss_at_authorisation_keeps_the_client_until_tdlib_is_ready
    connection_update("Connecting")
    assert @hub.connect_telegram(@api) { |step| login_input(step) }
    assert @hub.telegram?
    assert_equal :busy, @hub.connection_failure("telegram")
    refute @pipe.closed
    connection_update("Ready")
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert_equal "501", @api.account_id
    %w[getMe getChats checkAuthenticationPassword].each do |method|
      assert_equal 1, @pipe.requests.count { |request| request["@type"] == method }
    end
  end

  def test_connection_update_in_flight_cannot_mask_an_authorisation_error
    connect
    @pipe.define_singleton_method(:call) do |data, token|
      if data.dig("query", "@type") == "getChats"
        event("updateConnectionState", "state" => { "@type" => "connectionStateConnecting" })
      end
      super(data, token)
    end
    @pipe.reject_method, @pipe.reject = "getChats", 401
    @pipe.event("updateChatTitle", "chat_id" => 444)
    assert_equal :expired, assert_raises(Failure) { @hub.refresh }.reason
    refute @hub.telegram?
    assert @pipe.closed
  end

  def test_network_loss_while_refreshing_is_visible_without_repeating_the_request
    connect
    @pipe.define_singleton_method(:call) do |data, token|
      if data.dig("query", "@type") == "getChats" && !@interrupted
        @interrupted = true
        event("updateConnectionState", "state" => { "@type" => "connectionStateWaitingForNetwork" })
      end
      super(data, token)
    end
    @pipe.event("updateChatTitle", "chat_id" => 444)
    @hub.refresh
    assert_equal :busy, @hub.connection_failure("telegram")
    @hub.refresh
    assert_equal 2, @pipe.requests.count { |q| q["@type"] == "getChats" }
    connection_update("Ready")
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert_equal 3, @pipe.requests.count { |q| q["@type"] == "getChats" }
    refute @pipe.closed
  end

  def test_temporary_network_loss_does_not_hide_a_session_closure_or_sim_restriction
    connect
    connection_update("WaitingForNetwork")
    @hub.refresh
    sim_update
    @hub.refresh
    assert_equal :td_sim, @hub.connection_failure("telegram")
    sim_update(restricted: false)
    @hub.refresh
    assert_equal :busy, @hub.connection_failure("telegram")
    @pipe.state("Closed")
    assert_equal :expired, assert_raises(Failure) { @hub.refresh }.reason
    refute @hub.telegram?
  end

  def test_recovery_after_a_full_queue_does_not_require_a_new_authorisation
    connect
    connection_update("Connecting")
    127.times { @pipe.event("updateOption", "name" => "irrelevant") }
    connection_update("Ready")
    @hub.refresh
    assert_equal :busy, @hub.connection_failure("telegram")
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert_empty @host.notices
    assert_equal 1, @pipe.operations.count("start")
  end

  def connect
    steps = []
    assert @hub.connect_telegram(@api) { |step|
      steps << step
      login_input(step)
    }
    assert_equal [:td_parameters, :td_phone, :td_code, :td_password], steps
    assert @hub.telegram?
    assert_equal "501", @api.account_id
    assert_equal "Test", @api.display_name
    params = @pipe.requests[1]
    refute params["use_message_database"]
    refute params["use_file_database"]
    refute params["use_secret_chats"]
    assert_equal 32, @pipe.key_size
    assert_empty params["database_encryption_key"]
    assert_empty params["api_hash"]
    assert_equal "temporary-test", params["database_directory"]
    refute_match(/private_hash|12025550143|123456|private_password/, @hub.diagnostics.report + @host.state.inspect)
  end

  def test_caption_limit_is_separate_from_message_text_and_scoped_to_the_current_account
    connect
    assert_equal 1024, @api.message_caption_limit
    @pipe.event("updateOption", "name" => "message_caption_length_max",
      "value" => { "@type" => "optionValueInteger", "value" => "1300" })
    [0, -1, "99999999", "1234.5", nil].each do |bad|
      @pipe.event("updateOption", "name" => "message_caption_length_max",
        "value" => { "@type" => "optionValueInteger", "value" => bad })
    end
    @pipe.event("updateUser", "user" => { "id" => 502, "is_premium" => true })
    @api.drain(@token)
    assert_equal 1300, @api.message_caption_limit
    assert_equal 4096, @api.message_text_limit
    refute @pipe.requests.any? { |request| request["@type"] == "getPremiumLimit" }
    @pipe.caption_limit = 3800
    @pipe.event("updateUser", "user" => { "id" => 501, "is_premium" => true })
    @api.drain(@token)
    assert_equal 3800, @api.message_caption_limit
    assert_equal "premiumLimitTypeCaptionLength", @pipe.requests.last.dig("limit_type", "@type")
    @pipe.event("updateUser", "user" => { "id" => 501, "is_premium" => false })
    @api.drain(@token)
    assert_equal 1300, @api.message_caption_limit
    assert_equal 1, @pipe.requests.count { |request| request["@type"] == "getPremiumLimit" }
  end

  def test_caption_limit_at_login_does_not_depend_on_an_optional_malformed_answer
    @pipe.premium = true
    @pipe.caption_limit = -1
    connect
    assert_equal 1024, @api.message_caption_limit
    assert @pipe.requests.any? { |req| req["@type"] == "getPremiumLimit" }
    assert_includes @hub.diagnostics.report, "point=td_fallback td_step=profile reason=format"
  end

  def test_caption_limit_uses_the_basic_option_if_optional_limit_is_temporarily_unavailable
    @pipe.premium = true
    @pipe.caption_limit = 3800
    connect
    assert_equal 3800, @api.message_caption_limit
    @pipe.reject_method = "getPremiumLimit"
    @pipe.reject = 500
    @pipe.event("updateOption", "name" => "message_caption_length_max",
      "value" => { "@type" => "optionValueInteger", "value" => "1200" })
    @api.drain(@token)
    assert_equal 1200, @api.message_caption_limit
    assert_equal 2, @pipe.requests.count { |request| request["@type"] == "getPremiumLimit" }
    assert_includes @hub.diagnostics.report, "point=td_fallback td_step=profile reason=service"
    refute_includes @hub.diagnostics.report, "sensitive fault"
  end

  def sim_update(required: true, restricted: true)
    @pipe.event("updateSimBindingState", "state" => {
      "@type" => "simBindingState", "is_required" => required, "is_restricted" => restricted,
      "is_bound" => true, "expiration_date" => 1_900_000_123, "extra" => "private_sim_data"
    })
  end

  def test_sim_restriction_at_login_defers_profile_and_resumes_without_credentials
    sim_update
    assert @hub.connect_telegram(@api) { |step| login_input(step) }
    assert @hub.telegram?
    assert_nil @api.account_id
    assert_equal :td_sim, @hub.connection_failure("telegram")
    assert_includes @hub.diagnostics.report, "point=td_fallback td_step=profile reason=td_sim handled=true"
    assert_match(/kartę SIM.*głównym urządzeniu/, View.new(@host).connection_status)
    row = InboxView.new(View.new(@host), @host).entries.fetch([:error, "telegram", :td_sim])
    assert_match(/kartę SIM/, row)
    refute_match(/Odśwież listę/, row)
    refute @pipe.requests.any? { |request| %w[getMe getChats].include?(request["@type"]) }
    assert_equal 1, @host.notices.size
    notice = @host.notices.first
    assert_equal "Telegram", notice.options[:title]
    assert_match(/Sesja wstrzymana/, notice.body)
    refute_match(/private_sim_data|1900000123|private_password|12025550143/,
      @hub.diagnostics.report + @host.state.inspect + notice.inspect + @api.inspect)
    sim_update(restricted: false)
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert notice.revoked
    assert_equal "501", @api.account_id
    assert_equal 1, @pipe.operations.count("start")
    %w[getMe getChats checkAuthenticationPassword].each do |method|
      assert_equal 1, @pipe.requests.count { |request| request["@type"] == method }
    end
  end

  def test_sim_restriction_is_local_once_per_episode_and_can_be_cleared
    connect
    sim_update(required: false)
    sim_update(restricted: false)
    @hub.refresh
    assert_empty @host.notices
    EltenAPI::UI.muted = true
    2.times do
      sim_update
      @hub.refresh
    end
    assert_equal 1, @hub.diagnostics.report.scan("point=td_fallback td_step=sim reason=td_sim").size
    assert_equal 1, @host.notices.size
    assert @host.notices.first.default_suppressed?
    assert_nil @host.notices.first.options[:sound]
    EltenAPI::UI.muted = false
    previous_logs = @hub.diagnostics.entries.size
    3.times { assert_empty @api.drain_calls }
    assert_equal previous_logs, @hub.diagnostics.entries.size
    sim_update(restricted: "false")
    @hub.refresh
    assert_equal 1, @host.notices.size
    previous = @pipe.requests.size
    assert_equal :td_sim, assert_raises(Failure) { @api.request({ "@type" => "getChats" }, @token) }.reason
    assert_equal previous, @pipe.requests.size
    sim_update(required: false)
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert @host.notices.first.revoked
    sim_update
    @hub.refresh
    assert_equal 2, @host.notices.size
    assert_equal 2, @hub.diagnostics.report.scan("point=td_fallback td_step=sim reason=td_sim").size
    @hub.leave_telegram
    assert @host.notices.last.revoked
    assert_includes @pipe.operations, "logout"
  ensure
    EltenAPI::UI.muted = false
  end

  def test_deletion_is_a_mutation_and_never_resubmitted_after_sim_restriction
    connect
    sim_update
    query = { "@type" => "deleteMessages", "chat_id" => 444, "message_ids" => [91], "revoke" => false }
    assert_equal :uncertain, assert_raises(Failure) { @api.request(query, @token) }.reason
    assert_equal 1, @pipe.requests.count { |q| q["@type"] == "deleteMessages" }
  end

  def test_recent_deletions_protect_the_open_history_and_expire_inactive_entries
    connect
    item = Struct.new(:id).new("91")
    @api.watch_history(444, [item])
    fields = { "message_ids" => [91], "is_permanent" => true, "from_cache" => false }
    @pipe.event("updateDeleteMessages", fields.merge("chat_id" => 444))
    @pipe.event("updateDeleteMessages", fields.merge("chat_id" => 445))
    ids = (100..(100 + TelegramAPI::RECENT_DELETIONS * 2)).to_a
    @pipe.event("updateDeleteMessages", fields.merge("chat_id" => 446, "message_ids" => ids))
    @api.drain(@token)
    assert_equal({ "91" => true }, @api.deleted_message_ids(444))
    assert_empty @api.deleted_message_ids(445)
    assert_equal TelegramAPI::RECENT_DELETIONS, @api.deleted_message_ids(446).size
    @api.watch_history(445, [item])
    @pipe.event("updateDeleteMessages", fields.merge("chat_id" => 447, "message_ids" => ids))
    @api.drain(@token)
    assert_empty @api.deleted_message_ids(444)
  end

  def test_permanent_deletion_discards_only_its_own_pending_reactions
    connect
    sender = { "@type" => "messageSenderUser", "user_id" => 222 }
    reaction = { "sender_id" => sender, "type" => { "@type" => "reactionTypeEmoji", "emoji" => "👍" } }
    [[444, 91], [444, 92], [445, 91]].each do |chat, id|
      @pipe.event("updateMessageUnreadReactions", "chat_id" => chat, "message_id" => id, "unread_reactions" => [reaction])
    end
    @api.drain(@token)
    previous = @api.chat_revision(444)
    fields = { "chat_id" => 444, "message_ids" => [91], "is_permanent" => true, "from_cache" => false }
    @pipe.event("updateDeleteMessages", fields.merge("message_ids" => [92], "from_cache" => true, "is_permanent" => false))
    @pipe.event("updateDeleteMessages", fields)
    @api.drain(@token)
    assert_operator @api.chat_revision(444), :>, previous
    assert_equal [[444, 92], [445, 91]], @api.take_reaction_updates.keys.sort
    assert_equal({ "91" => true }, @api.deleted_message_ids(444))
    assert_empty @api.deleted_message_ids(445)
    assert_empty TelegramAPI.new(@pipe, @log).deleted_message_ids(444)
  end

  def test_sim_restriction_during_send_does_not_repeat_the_request
    connect
    @pipe.reject_method, @pipe.reject = "sendMessage", 403
    sim_update
    assert_equal :uncertain, assert_raises(Failure) { @api.request({ "@type" => "sendMessage" }, @token) }.reason
    @hub.refresh
    assert_equal :td_sim, @hub.connection_failure("telegram")
    sim_update(restricted: false)
    @hub.refresh
    assert_nil @hub.connection_failure("telegram")
    assert_equal 1, @pipe.requests.count { |request| request["@type"] == "sendMessage" }
  end

  def test_sim_restriction_during_profile_request_ignores_the_delayed_reply
    @pipe.define_singleton_method(:call) do |data, token|
      if data.dig("query", "@type") == "getMe" && !@postponed
        @postponed = true
        event("updateSimBindingState", "state" => { "@type" => "simBindingState",
          "is_required" => true, "is_restricted" => true })
        event("user", "@extra" => data.dig("query", "@extra"), "id" => 999)
        next {}
      end
      super(data, token)
    end
    assert @hub.connect_telegram(@api) { |step| login_input(step) }
    assert_nil @api.account_id
    assert_equal :td_sim, @hub.connection_failure("telegram")
    sim_update(restricted: false)
    @hub.refresh
    assert_equal "501", @api.account_id
    assert_nil @hub.connection_failure("telegram")
  end

  def test_sim_restriction_does_not_block_other_networks_or_survive_switching_routes
    @hub.configure(%w[telegram messenger], false, false, routes: { "messenger" => "beeper" })
    connect
    @hub.connect(Beeper.new(FixtureAPI.new))
    chat = @hub.inbox.chats.values.fetch(0)
    @hub.save_draft(chat.key, "draft")
    sim_update
    @hub.refresh
    assert_equal [["telegram", :td_sim]], @hub.inbox.errors
    assert_equal "draft", @hub.drafts[chat.key]
    assert @hub.inbox.chats.key?(chat.key)
    notice = @host.notices.last
    refute notice.revoked
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    assert notice.revoked
    assert @pipe.closed
    assert @hub.beeper?
    assert_empty @hub.inbox.errors
  ensure
    @hub.disconnect
  end

  def test_slow_download_gets_more_time_than_a_normal_request
    connect
    elapsed = 0
    delay = 21
    @api.define_singleton_method(:now) { elapsed }
    @pipe.define_singleton_method(:call) do |data, token|
      if data["op"] == "send"
        event("ok", "@extra" => "unrelated")
        event("file", "@extra" => data.fetch("query").fetch("@extra"))
        {}
      else
        elapsed += delay if events.first&.fetch("@extra", nil) == "unrelated"
        super(data, token)
      end
    end
    download = { "@type" => "downloadFile", "synchronous" => true }
    assert_equal "file", @api.request(download, @token)["@type"]
    assert_equal :timeout, assert_raises(Failure) { @api.request({ "@type" => "getFile" }, @token) }.reason
    @pipe.events.clear
    delay = 41
    assert_equal :timeout, assert_raises(Failure) { @api.request(download, @token) }.reason
    log = @hub.diagnostics.last_problem(network: "telegram").join
    assert_includes log, "result=timeout point=td_response ipc_action=download reason=timeout"
    assert_includes log, "timeout_ms=40000 elapsed_ms=41000"
    refute_includes log, "unrelated"
    @pipe.events.clear
    assert_equal "file", @api.request(download.merge("limit" => Document::MAX_BYTES + 1), @token)["@type"]
  end

  def test_td_response_records_operation_and_error_code_without_parameters
    connect
    @pipe.reject_method, @pipe.reject = "getChatHistory", 403
    query = { "@type" => "getChatHistory", "chat_id" => 987_654_321 }
    assert_equal :denied, assert_raises(Failure) { @api.request(query, @token) }.reason
    report = @hub.diagnostics.last_problem(network: "telegram").join
    assert_includes report, "result=denied point=td_response ipc_action=history td_code=403"
    refute_match(/987654321|sensitive fault|private_|@extra/, report)
  end

  def test_file_data_is_kept_only_for_the_matching_request
    connect
    abandoned = +"old bytes"
    @pipe.event("data", "@extra" => "expired", "data" => abandoned)
    @api.drain(@token)
    assert_empty abandoned
    @pipe.define_singleton_method(:call) do |data, token|
      if data["op"] == "send"
        event("data", "@extra" => data.fetch("query").fetch("@extra"), "data" => +"expected")
        {}
      else
        super(data, token)
      end
    end
    assert_equal "expected", @api.request({ "@type" => "readFilePart" }, @token)["data"]
  end

  def test_explicit_logout_waits_for_the_helper_and_drops_the_client
    connect
    @hub.leave_telegram
    assert_equal "logout", @pipe.operations.last
    assert @pipe.closed
    refute @hub.telegram?
    assert @hub.diagnostics.entries.any? { |e| e.stage == :td_logout && e.result == :ok }
  end

  def test_notification_flags_are_scoped_to_the_message_and_only_become_more_restrictive
    connect
    option = @pipe.requests.select { |query| query["@type"] == "setOption" }
    assert_equal [{ "@type" => "setOption", "name" => "notification_group_count_max",
      "value" => { "@type" => "optionValueInteger", "value" => "25" } }], option.map { |query| query.except("@extra") }
    sent = @pipe.requests.size
    incoming = { "@type" => "message", "id" => 21, "chat_id" => -10, "is_outgoing" => false, "text" => "private" }
    type = { "@type" => "notificationTypeNewMessage", "show_preview" => true, "message" => incoming }
    notice = { "@type" => "notification", "id" => 5, "type" => type, "is_silent" => true }
    group = { "notification_group_id" => 2, "chat_id" => -10, "notification_sound_id" => "-1" }
    old = @api.chat_revision(-10)
    @pipe.event("updateNotificationGroup", group.merge("added_notifications" => [notice]))
    @api.drain(@token)
    assert_operator @api.chat_revision(-10), :>, old
    assert_equal({ silent: true, hidden: false }, @api.notification_limits(-10, 21))
    assert_nil @api.notification_limits(-11, 21)
    assert_nil @api.notification_limits(-10, 22)
    altered = notice.merge("is_silent" => false, "type" => type.merge("show_preview" => false))
    @pipe.event("updateNotification", "notification_group_id" => 2, "notification" => altered)
    @pipe.event("updateNotification", "notification_group_id" => 2, "notification" => notice)
    @api.drain(@token)
    assert_equal({ silent: true, hidden: true }, @api.notification_limits(-10, 21))
    assert_equal sent, @pipe.requests.size
    refute_includes @hub.diagnostics.report, "private"
    @api.close
    assert_nil @api.notification_limits(-10, 21)
  end

  def test_unavailable_notification_metadata_does_not_prevent_login
    @pipe.reject_method, @pipe.reject = "setOption", 400
    connect
    assert @hub.diagnostics.entries.any? { |entry| entry.stage == :poll && entry.result == :unsupported }
    assert_match(/module=telegram .*stage=poll result=unsupported .*exception=Communicator::Failure/, @hub.diagnostics.report)
    assert_includes @hub.diagnostics.report, "point=td_fallback td_step=notification_setup reason=rejected handled=true"
    refute_includes @hub.diagnostics.report, "sensitive fault"
    client = Telegram.new(@api, @hub.diagnostics)
    client.snapshot(["telegram"], 20, @token)
    assert_equal @api.account_id, client.account.id
  end

  def test_call_poll_is_quiet_and_does_not_inherit_the_open_form
    connect
    log = @hub.diagnostics
    log.clear
    contexts = []
    @api.define_singleton_method(:drain_locked) do |*, **|
      contexts << Diagnostics.current
      true
    end
    log.action(:settings, network: :messenger) do
      parent = Diagnostics.current
      4.times { assert_empty @api.drain_calls }
      assert_same parent, Diagnostics.current
    end
    assert_equal 4, contexts.size
    contexts.each do |context|
      assert context.background
      assert_equal "telegram", context.network
      assert_nil context.parent
    end
    refute_match(/module=telegram|point=td_call_poll/, log.report)
  ensure
    @hub.disconnect
  end

  def test_call_poll_carries_the_real_task_error_and_keeps_retrying
    connect
    log = @hub.diagnostics
    log.level = "DEBUG"
    [[:timeout, EltenAPI::Tasks::TimedOut.new("private-timeout")],
     [:interrupted, EltenAPI::Tasks::Cancelled.new("private-cancel")],
     [:denied, Failure.new(:denied)], [:error, IOError.new("private-path")]].each do |result, failure|
      log.clear
      @api.drain_calls
      task = @api.instance_variable_get(:@call_task)
      begin
        raise failure
      rescue StandardError => error
        outcome = Struct.new(:error).new(error)
      end
      task.define_singleton_method(:take) { outcome }
      assert_empty @api.drain_calls
      refute_same task, @api.instance_variable_get(:@call_task)
      report = log.report
      assert_match(/module=telegram .*stage=poll result=#{result} .*exception=#{failure.class.name} backtrace=telegram_api.rb/, report)
      assert_includes report, "result=#{result} point=td_call_poll phase=finish handled=#{result != :error}"
      assert_equal 1, report.scan(/ trace=\S+/).uniq.size
      refute_match(/private-|temporary-test/, report)
    end
  ensure
    @hub.disconnect
  end

  def test_call_poll_busy_is_reported_once_per_episode_without_delaying_the_next_try
    connect
    tasks = EltenAPI::Tasks
    start = tasks.method(:start)
    busy = true
    attempts = 0
    tasks.define_singleton_method(:start) do |**options, &block|
      attempts += 1
      raise EltenAPI::Tasks::Busy, "private-task" if busy
      start.call(**options, &block)
    end
    3.times { @api.drain_calls }
    busy = false
    @api.drain_calls
    busy = true
    @api.drain_calls
    assert_equal 5, attempts
    report = @hub.diagnostics.report
    assert_equal 2, report.scan("result=busy point=td_call_poll phase=enqueue handled=true reason=worker_busy retry=true").size
    refute_match(/private-task|stage=poll result=error/, report)
  ensure
    tasks.define_singleton_method(:start, start) if start
    @hub.disconnect
  end

  def test_call_poll_timeout_keeps_the_waiting_stack_and_the_late_worker_error
    connect
    log = @hub.diagnostics
    log.clear
    started, resume = Queue.new, Queue.new
    @api.define_singleton_method(:drain_locked) do |*, **|
      started.push(true)
      resume.pop
      raise IOError, "private-worker"
    end
    tasks = EltenAPI::Tasks
    original = tasks.method(:start)
    worker = nil
    tasks.define_singleton_method(:start) do |**options, &work|
      worker = Thread.new do
        work.call(EltenAPI::Tasks::CancellationToken.new)
      rescue IOError
        :discarded
      end
      task = Object.new
      def task.done? = true
      def task.take = Struct.new(:error).new(EltenAPI::Tasks::TimedOut.new("private-timeout"))
      def task.close = nil
      task
    end
    assert_empty @api.drain_calls
    assert started.pop(timeout: 2)
    assert_empty @api.drain_calls
    resume.push(true)
    assert worker.join(2)
    assert_equal :discarded, worker.value
    report = log.report
    assert_match(/result=timeout point=td_call_poll phase=finish .*worker_stack=.*telegram_calls.rb/, report)
    assert_match(/result=error point=td_call_poll phase=execute handled=false .*exception=IOError/, report)
    assert_equal 1, report.scan(/ trace=\S+/).uniq.size
    refute_match(/private-worker|private-timeout/, report)
  ensure
    tasks.define_singleton_method(:start, original) if original
    resume&.close
    worker&.join(2)
    @hub.disconnect
  end

  def test_rejected_upload_cleanup_does_not_replace_the_primary_error
    def @pipe.call(*) = raise(Communicator::Failure.new(:offline))
    @api.send(:cancel_generation, "private-generation")
    report = @hub.diagnostics.report
    assert_match(/module=telegram .*stage=td_workspace result=offline .*exception=Communicator::Failure/, report)
    assert_includes report, "point=td_fallback td_step=cancel_upload handled=true"
    refute_includes report, "private-generation"
  end

  def test_call_cleanup_after_a_failed_start_preserves_the_error_without_the_ticket
    ticket = "private-call"
    @api.instance_variable_set(:@live_ticket, ticket)
    @api.define_singleton_method(:live_request) { |*| raise Communicator::Failure.new(:unavailable) }
    @api.end_live(ticket)
    assert_nil @api.instance_variable_get(:@live_ticket)
    refute @pipe.closed
    assert_includes @hub.diagnostics.report, "result=skipped point=call_cleanup call_action=hangup reason=unavailable handled=true"
    @api.instance_variable_set(:@live_ticket, ticket)
    @api.define_singleton_method(:live_request) { |*| raise IOError, "private-failure" }
    def @pipe.close = shutdown
    @api.end_live(ticket)
    assert_nil @api.instance_variable_get(:@live_ticket)
    assert @pipe.closed
    report = @hub.diagnostics.report
    assert_match(/module=telegram .*stage=calls result=cleanup_failed .*exception=IOError/, report)
    refute_match(/private-call|private-failure/, report)
  end

  def test_active_notifications_push_updates_and_disabled_network_sounds
    connect
    type = { "@type" => "notificationTypeNewPushMessage", "message_id" => 41, "is_outgoing" => false,
      "content" => { "@type" => "pushMessageContentHidden" } }
    push = { "@type" => "notification", "type" => type, "is_silent" => false }
    @pipe.event("updateActiveNotifications", "groups" => [{ "id" => 4, "chat_id" => 9, "notifications" => [push] }])
    @api.drain(@token)
    assert_equal({ silent: false, hidden: true }, @api.notification_limits(9, 41))
    @pipe.event("updateNotification", "notification_group_id" => 4, "notification" => push.merge("is_silent" => true))
    regular = type.merge("content" => { "@type" => "pushMessageContentText" }, "message_id" => 42)
    @pipe.event("updateNotificationGroup", "notification_group_id" => 4, "chat_id" => 9,
      "notification_sound_id" => "0", "added_notifications" => [push.merge("type" => regular),
        push.merge("type" => regular.merge("message_id" => 43, "is_outgoing" => true)), nil])
    @api.drain(@token)
    assert_equal({ silent: true, hidden: true }, @api.notification_limits(9, 41))
    assert_equal({ silent: true, hidden: false }, @api.notification_limits(9, 42))
    assert_nil @api.notification_limits(9, 43)
    revision = @api.chat_revision(9)
    @pipe.event("updateMessageMentionRead", "chat_id" => 9, "message_id" => 42)
    @api.drain(@token)
    assert_operator @api.chat_revision(9), :>, revision
  end

  def test_unconfirmed_logout_drops_the_client_and_reports_the_error
    connect
    @pipe.reject = :offline
    assert_equal :offline, assert_raises(Failure) { @hub.leave_telegram }.reason
    assert @pipe.closed
    refute @hub.telegram?
    assert @hub.diagnostics.entries.any? { |e| e.stage == :td_logout && e.result == :offline }
  end

  def test_diagnostic_probes_workspace_without_starting_or_requesting_credentials
    assert @api.check_installation(@token)
    assert_equal %w[hello check_workspace], @pipe.operations
    assert_empty @pipe.requests
    assert_nil @api.dir
    assert_equal [:td_workspace, :ok], @hub.diagnostics.entries.last.to_h.values_at(:stage, :result)
    @pipe.storage_failure = true
    assert_equal :td_storage, assert_raises(Failure) { @api.check_installation(@token) }.reason
    assert_empty @pipe.requests
  end

  def test_workspace_failure_before_api_id_and_retry
    @pipe.storage_failure = true
    assert_equal :td_storage, TelegramPipe::ERRORS.fetch("td_storage")
    assert_equal :td_storage, assert_raises(Failure) { @hub.connect_telegram(@api) { flunk } }.reason
    assert @pipe.closed
    assert_equal %w[hello start], @pipe.operations
    assert_includes @hub.diagnostics.report, "stage=td_start"
    assert_includes @hub.diagnostics.report, "result=td_storage"
    assert_includes @hub.diagnostics.entries.map { |e| [e.stage, e.result] }, [:td_start, :td_storage]
    refute_includes @hub.diagnostics.report, "temporary-test"
    view = View.new(@host)
    assert_match(/plikami tymczasowymi/, view.connection_actions.fetch(:connect_telegram))
    assert_match(/plików tymczasowych/, view.connection_status)
    refute_includes view.connection_status, "Brak dostępnego"
    @pipe = Pipe.new
    @api = TelegramAPI.new(@pipe, @hub.diagnostics)
    connect
    assert_nil @hub.connection_failure("telegram")
    assert_empty @hub.inbox.chats
    @hub.disconnect
  end

  def test_missing_elten_session_stops_before_starting_a_client
    Session.token = nil
    assert_equal :elten_login, assert_raises(Failure) { @hub.connect_telegram(@api) { flunk } }.reason
    assert_includes @hub.diagnostics.report, "result=elten_login"
    assert_empty @pipe.operations
  ensure
    Session.token = "session"
  end

  def test_missing_state_profile_and_chat_list_are_distinguished_from_a_missing_chat
    { "getAuthorizationState" => [:td_state, :td_initial, /logowania/],
      "getMe" => [:td_account, :td_profile, /profilu/],
      "getChats" => [:td_chats, :chats, /listy rozmów/] }.each do |method, (reason, stage, label)|
      pipe = Pipe.new
      pipe.reject_method, pipe.reject = method, 404
      api = TelegramAPI.new(pipe, @hub.diagnostics)
      assert_equal reason, assert_raises(Failure) { @hub.connect_telegram(api) { |step| login_input(step) } }.reason
      assert_equal method, pipe.requests.last["@type"]
      assert pipe.closed
      refute @hub.telegram?
      assert @hub.diagnostics.entries.any? { |row| row.stage == stage && row.result == reason }
      assert_match label, View.new(@host).connection_status
      refute_match(/Brak dostępnego|sensitive fault|private_|temporary-test/, @hub.diagnostics.report)
    end
  end

  def test_authentication_and_scoped_updates
    connect
    @pipe.event("updateMessageEdited", "chat_id" => 444)
    @pipe.event("updateChatAction", "chat_id" => 444, "action" => { "@type" => "chatActionTyping" })
    @api.drain(@token)
    assert_equal 1, @api.chat_revision(444)
    assert_equal 0, @api.chat_revision(555)
    assert @api.typing?("444")
    @pipe.event("updateUser", "user" => { "id" => 9, "first_name" => "Tester" })
    @pipe.event("updateScopeNotificationSettings")
    @pipe.event("updateChatAction", "chat_id" => 444, "action" => { "@type" => "chatActionCancel" })
    @api.drain(@token)
    assert_equal 3, @api.chat_revision(555)
    assert_equal "Tester", @api.cached_user(9)["first_name"]
    refute @api.typing?("444")
    @pipe.reject = 404
    assert_equal :unavailable, assert_raises(Failure) { @api.request({ "@type" => "getChat" }, @token) }.reason
    @pipe.state("Closed")
    assert_equal :expired, assert_raises(Failure) { @api.drain(@token) }.reason
    @hub.disconnect
    assert @pipe.closed
  end

  def test_unread_reaction_deltas_ignore_history_replay_and_clear_before_poll
    connect
    alice = { "@type" => "messageSenderUser", "user_id" => 444 }
    key = { "chat_id" => 444, "message_id" => 91 }
    old = { "sender_id" => alice, "type" => { "@type" => "reactionTypeEmoji", "emoji" => "👍" } }
    current = old.merge("type" => { "@type" => "reactionTypeEmoji", "emoji" => "❤" })
    @pipe.event("messages", "messages" => [{ "chat_id" => 444, "id" => 91, "unread_reactions" => [old] }])
    @pipe.event("updateMessageUnreadReactions", key.merge("unread_reactions" => [old]))
    @api.drain(@token)
    assert_empty @api.take_reaction_updates
    2.times { @pipe.event("updateMessageUnreadReactions", key.merge("unread_reactions" => [old, current])) }
    @api.drain(@token)
    assert_equal({ [444, 91] => [[alice, current["type"]]] }, @api.take_reaction_updates)
    assert_empty @api.take_reaction_updates
    @pipe.event("updateMessageUnreadReactions", key.merge("unread_reactions" => [current]))
    @pipe.event("updateMessageUnreadReactions", key.merge("unread_reactions" => [old]))
    @pipe.event("updateMessageUnreadReactions", key.merge("unread_reactions" => []))
    @api.drain(@token)
    assert_empty @api.take_reaction_updates
    assert_operator @api.chat_revision(444), :>, 0
    assert_equal 0, @api.chat_revision(445)
    @hub.disconnect
  end

  def queue_call(state = "Pending", id: 21, user: 444, video: false, outgoing: false, reason: nil)
    data = { "@type" => "callState#{state}", "encryption_key" => "secret-key" }
    data["reason"] = { "@type" => "callDiscardReason#{reason}" } if reason
    @pipe.event("updateCall", "call" => { "@type" => "call", "id" => id, "user_id" => user,
      "unique_id" => "765432101234567890", "is_outgoing" => outgoing, "is_video" => video, "state" => data })
  end

  def test_incoming_call_during_rpc_and_end_during_idle_poll
    connect
    client = Telegram.new(@api, @hub.diagnostics)
    @pipe.event("updateUser", "user" => { "id" => 444, "first_name" => "Maja" })
    2.times { queue_call(video: true) }
    queue_call(id: 22, outgoing: true)
    queue_call(id: -1)
    queue_call(id: 23, user: "444")
    queue_call(id: 24, video: 0)
    result = @api.request({ "@type" => "getChats" }, @token)
    assert_equal "chats", result["@type"]
    calls = client.drain_calls
    assert_equal 1, calls.size
    event = calls.first
    assert_match(/\A[0-9a-f]{32}\z/, event.fetch("id"))
    assert_in_delta Time.now.to_i, event.fetch("time"), 5
    assert_equal({ "event" => "call", "state" => "incoming", "name" => "Maja", "chat" => "444",
      "rejectable" => true, "video" => true }, event.except("time", "id"))
    assert_empty client.drain_calls
    queue_call("Discarded", user: 777, reason: "Missed")
    @pipe.event("updateMessageEdited", "chat_id" => 444)
    @pipe.event("updateChatAction", "chat_id" => 444, "action" => { "@type" => "chatActionTyping" })
    assert_empty client.drain_calls
    assert @api.typing?("444")
    assert_operator @api.chat_revision(444), :>, @api.chat_revision(445)
    queue_call("Discarded", reason: "Missed")
    assert_equal [event.merge("state" => "missed", "rejectable" => false)], client.drain_calls
    refute_match(/secret-key|765432101234567890|Maja/, @hub.diagnostics.report)
    refute @pipe.requests.any? { |request| request["@type"].end_with?("Call") }
  ensure
    @hub.disconnect
  end

  def test_explicit_reject_matches_only_the_ringing_telegram_call
    connect
    client = Telegram.new(@api, @hub.diagnostics)
    queue_call(video: true)
    queue_call(id: 22, user: 555)
    first, second = client.drain_calls
    refute_equal first.fetch("id"), second.fetch("id")
    assert_equal :unavailable, assert_raises(Failure) { client.reject_call("21", @token) }.reason
    130.times { @pipe.event("updateMessageEdited", "chat_id" => 987) }
    assert client.reject_call(first["id"], @token)
    assert_equal 130, @api.chat_revision(987)
    assert_equal({ "@type" => "discardCall", "call_id" => 21, "is_disconnected" => false, "invite_link" => "",
      "duration" => 0, "is_video" => true, "connection_id" => "0" }, @pipe.requests.last.except("@extra"))
    assert_equal :unavailable, assert_raises(Failure) { client.reject_call(first["id"], @token) }.reason
    assert_equal [first.merge("state" => "declined", "rejectable" => false)], client.drain_calls
    queue_call("Ready", id: 22, user: 555)
    assert_equal :unavailable, assert_raises(Failure) { client.reject_call(second["id"], @token) }.reason
    assert_equal [second.merge("state" => "answered", "rejectable" => false)], client.drain_calls
    assert_equal 1, @pipe.requests.count { |request| request["@type"] == "discardCall" }
  ensure
    @hub.disconnect
  end

  def test_incoming_call_does_not_wait_for_an_unrelated_telegram_request
    connect
    client = Telegram.new(@api, @hub.diagnostics)
    ready, resume = Queue.new, Queue.new
    queue_call
    original = @pipe.method(:call)
    @pipe.define_singleton_method(:call) do |data, token|
      response = original.call(data, token)
      if response.dig("event", "@type") == "chats"
        ready.push(true)
        resume.pop
      end
      response
    end
    reader = Thread.new { @api.request({ "@type" => "getChats" }, @token) }
    Timeout.timeout(3) do
      ready.pop
      assert_equal ["incoming"], client.drain_calls.map { |event| event["state"] }
      assert_empty client.drain_calls
    end
    resume.push(true)
    assert_equal "chats", reader.value["@type"]
  ensure
    resume&.close
    reader&.join(1)
    @hub.disconnect
  end

  def test_cancelled_and_failed_rejection_and_session_close
    connect
    client = Telegram.new(@api, @hub.diagnostics)
    queue_call
    call = client.drain_calls.fetch(0)
    token = EltenAPI::Tasks::CancellationToken.new
    token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { client.reject_call(call["id"], token) }
    @pipe.reject = 403
    assert_equal :denied, assert_raises(Failure) { client.reject_call(call["id"], @token) }.reason
    assert_empty client.drain_calls
    queue_call("Error")
    assert_equal ["ended"], client.drain_calls.map { |event| event["state"] }
    queue_call(id: 22)
    queue_call("Discarded", id: 22, reason: "Declined")
    assert_equal ["declined"], client.drain_calls.map { |event| event["state"] }
    queue_call(id: 23)
    @api.drain(@token)
    client.close
    queue_call(id: 24)
    assert_empty client.drain_calls
    assert_equal 1, @pipe.events.size
    assert_equal :expired, assert_raises(Failure) { client.reject_call(call["id"], @token) }.reason
    assert_equal 1, @pipe.requests.count { |request| request["@type"] == "discardCall" }
  ensure
    @hub.disconnect
  end

  def test_three_connections_do_not_route_through_each_other
    @hub.configure(NETWORKS.keys, false, false, routes: { "messenger" => "beeper" })
    connect
    beeper = FixtureAPI.new
    @hub.connect(Beeper.new(beeper))
    wa = WhatsAppTest::Pipe.new
    @hub.pair_whatsapp("12025550143", WhatsApp.new(wa, @hub.diagnostics)) { true }
    @hub.refresh
    assert @hub.whatsapp?
    assert @hub.beeper?
    assert @hub.telegram?
    assert_empty @hub.inbox.errors
    @hub.detach("beeper")
    assert beeper.closed
    assert @hub.whatsapp?
    assert @hub.telegram?
    @hub.detach("telegram")
    assert @pipe.closed
    assert @hub.whatsapp?
    @hub.disconnect
    assert wa.closed
  end

  def test_cancel_and_reject_leave_client_disconnected
    refute @hub.connect_telegram(@api) { nil }
    assert @pipe.closed
    pipe = Pipe.new
    problem = assert_raises(Failure) do
      @hub.connect_telegram(TelegramAPI.new(pipe, @hub.diagnostics)) do |_|
        pipe.reject = 400
        { "api_id" => 12, "api_hash" => +"private" }
      end
    end
    assert_equal :rejected, problem.reason
    refute_includes @hub.diagnostics.report, "sensitive fault"
    refute @hub.telegram?
    assert pipe.closed
  end

  def test_incompatible_build_cannot_reach_the_credentials_form
    @pipe.version = "0"
    assert_equal :binary, assert_raises(Failure) { @hub.connect_telegram(@api) { flunk } }.reason
    assert @pipe.closed
    assert_empty @pipe.requests
  end

  def with_telegram_platform(target)
    original = Programs.method(:platform_target)
    Programs.define_singleton_method(:platform_target) { target }
    yield
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_windows_checks_the_tdlib_version_of_the_native_helper
    { "windows-arm64" => "1.8.72", "windows-x64" => "1.8.73" }.each do |platform, version|
      with_telegram_platform(platform) do
        @pipe.version = version
        assert @api.verify_binary(@token)
        @pipe.version = version == "1.8.72" ? "1.8.73" : "1.8.72"
        assert_equal :binary, assert_raises(Failure) { @api.verify_binary(@token) }.reason
      end
    end
  end

  def test_mac_telegram_uses_its_own_library_before_login
    with_telegram_platform("osx-arm64") do
      @pipe.version = "1.8.72"
      assert_equal :binary, assert_raises(Failure) { @api.verify_binary(@token) }.reason
      assert_empty @pipe.requests
      @pipe.version = "1.8.73"
      connect
      assert_equal "macOS", @pipe.requests[1]["system_version"]
      @hub.disconnect
      assert @pipe.closed
    end
  end

  def test_linux_telegram_and_session_storage_identify_the_right_platform
    %w[linux-x64 linux-arm64].each do |platform|
      with_telegram_platform(platform) do
        assert_equal "1.8.73", TelegramBuild.version
        assert Communicator.posix?
        refute Communicator.mac?
        assert_nil SessionFiles.legacy_root
        files = Object.new
        files.define_singleton_method(:file?) { |path| path == "/usr/bin/secret-tool" }
        files.define_singleton_method(:executable?) { |_| false }
        assert_equal :secret_tool, assert_raises(Failure) { SessionFiles.check_key_store(files) }.reason
        files.define_singleton_method(:executable?) { |_| true }
        assert_nil SessionFiles.check_key_store(files)
        assert_match(/secret-tool/, Communicator.session_protection)
        assert_match(/secret-tool/, View.new(@host).error_text(:storage))
        refute_match(/Windows/, View.new(@host).error_text(:storage))
      end
    end
    with_telegram_platform("linux-x64") do
      @pipe.version = TelegramBuild.version
      connect
      assert_equal "Linux", @pipe.requests[1]["system_version"]
      @hub.disconnect
      assert @pipe.closed
    end
  end

  def test_voice_directory_is_only_used_for_the_telegram_helper_on_posix
    with_telegram_platform("linux-x64") do
      path = "/program folder/egc-telegram"
      library = Struct.new(:verified_directory).new("/cache folder/verified")
      factory = TelegramVoiceLibrary.method(:new)
      begin
        TelegramVoiceLibrary.define_singleton_method(:new) { |_host| library }
        assert_equal [path, "--stdio", "--voice-dir", library.verified_directory],
          TelegramPipe.new(nil).send(:process_command, path)
        library.verified_directory = nil
        assert_equal [path, "--stdio"], TelegramPipe.new(nil).send(:process_command, path)
      ensure
        TelegramVoiceLibrary.define_singleton_method(:new, factory)
      end
    end
  end

  def test_linux_telegram_rejects_unexpected_versioned_libraries
    %w[linux-x64 linux-arm64].each do |platform|
      with_telegram_platform(platform) do
        Dir.mktmpdir("EGK test ł ") do |dir|
          folder = File.join(dir, "bin", platform, "telegram")
          FileUtils.mkdir_p(folder)
          pipe = TelegramPipe.new(Struct.new(:root) { def cache_path(name) = File.join(root, name) }.new(dir))
          verified = []
          pipe.define_singleton_method(:verify_asset) do |relative, digest, executable:|
            verified << [relative, digest, executable]
            File.join(dir, relative)
          end
          path = File.join(folder, "egc-telegram")
          assert_equal path, pipe.send(:verified_path)
          assert_equal TelegramBuild::BY_TARGET.fetch(platform).map { |name, hash|
            ["bin/#{platform}/telegram/#{name}", hash, name == "egc-telegram"]
          }, verified
          assert_equal [path, "--stdio"], pipe.send(:process_command, path)
          File.binwrite(File.join(folder, "unexpected.so.1"), "fixture")
          assert_equal :binary, assert_raises(Failure) { pipe.send(:verified_path) }.reason
        end
      end
    end
  end

  def test_mac_version_error_is_reported_without_requesting_credentials
    with_telegram_platform("osx-arm64") do
      def @pipe.call(data, token)
        raise "Unexpected operation" unless data["op"] == "hello"
        raise Communicator::Failure.new(Communicator::TelegramPipe::ERRORS.fetch("macos_version"))
      end
      error = assert_raises(Failure) { @hub.connect_telegram(@api) { flunk } }
      assert_equal :macos_version, error.reason
      assert @pipe.closed
      assert_match(/result=macos_version/, @hub.diagnostics.report)
      assert_match(/macOS 26/, View.new(@host).error_text(error.reason))
    end
  end

  def test_package_has_separate_verified_telegram_binaries
    root = File.expand_path("../src", __dir__)
    [["osx-arm64", TelegramBuild::MAC_FILES, "1.8.73"],
      ["windows-x64", TelegramBuild::FILES, "1.8.73"],
      ["windows-arm64", TelegramBuild::WINDOWS_ARM64_FILES, "1.8.72"]].each do |platform, files, version|
      with_telegram_platform(platform) do
        assert_equal version, TelegramBuild.version
        directory = File.join(root, "bin", platform, "telegram")
        installed = Dir.children(directory).select { |name| File.file?(File.join(directory, name)) }
        assert_equal files.keys.sort, installed.sort
        files.each do |name, digest|
          path = File.join(directory, name)
          assert_equal digest, Digest::SHA256.file(path).hexdigest
          next unless Communicator.mac?
          magic, cpu, _, kind = File.binread(path, 16).unpack("V4")
          assert_equal [0xfeedfacf, 0x0100000c, name == "egc-telegram" ? 2 : 6], [magic, cpu, kind]
        end
      end
    end
  end

  def test_mac_pipe_checks_the_dylib_and_rejects_an_extra_one
    with_telegram_platform("osx-arm64") do
      Dir.mktmpdir("EGK test ł ") do |dir|
        folder = File.join(dir, "bin/osx-arm64/telegram")
        FileUtils.mkdir_p(folder)
        pipe = TelegramPipe.new(Struct.new(:root) { def cache_path(name) = File.join(root, name) }.new(dir))
        verified = []
        pipe.define_singleton_method(:verify_asset) do |relative, digest, executable:|
          verified << [relative, digest, executable]
          File.join(dir, relative)
        end
        path = File.join(folder, "egc-telegram")
        assert_equal path, pipe.send(:verified_path)
        assert_equal TelegramBuild::MAC_FILES.map { |name, hash| ["bin/osx-arm64/telegram/#{name}", hash, name == "egc-telegram"] }, verified
        assert_equal [path, "--stdio"], pipe.send(:process_command, path)
        File.binwrite(File.join(folder, "unexpected.DYLIB"), "fixture")
        assert_equal :binary, assert_raises(Failure) { pipe.send(:verified_path) }.reason
      end
    end
  end

  def test_windows_arm64_negotiates_native_audio_and_group_calls
    with_telegram_platform("windows-arm64") do
      assert TelegramBuild.calls_available?("windows-arm64")
      live_pipe("windows-arm64", pcm: "pcm48")
      assert @api.live_pcm?
      @pipe.group_audio = true
      @api.verify_binary(@token)
      assert @api.live_group_audio?
    end
  ensure
    @hub.disconnect
  end

  def test_windows_arm64_requires_native_dlls_even_with_an_old_x64_directory
    with_telegram_platform("windows-arm64") do
      prefix = "bin/windows-arm64/telegram"
      manifest = TelegramBuild::WINDOWS_ARM64_FILES
      expected = manifest.transform_keys { |name| "#{prefix}/#{name}" }
      assert_equal expected, EgkBuild.binaries("windows-arm64").select { |key, _| key.start_with?("#{prefix}/") }
      Dir.mktmpdir("egk-arm-") do |dir|
        folder = File.join(dir, prefix)
        legacy = File.join(folder, "x64")
        FileUtils.mkdir_p(legacy)
        TelegramBuild::FILES.each_key { |name| File.binwrite(File.join(legacy, name), "old") }
        manifest.each_key { |name| File.binwrite(File.join(folder, name), "native") }
        pipe = TelegramPipe.new(nil)
        checked = {}
        pipe.define_singleton_method(:verify_asset) do |relative, digest, executable:|
          checked[relative] = digest
          path = File.join(dir, relative)
          raise Communicator::Failure.new(:binary) unless File.file?(path)
          path
        end
        path = pipe.send(:verified_path)
        assert_equal File.join(folder, "egc-telegram.exe"), path
        assert_equal manifest, pipe.send(:windows_files, path)
        assert_equal expected, checked
        foreign = File.join(folder, "unexpected.DLL")
        File.binwrite(foreign, "foreign")
        assert_equal :binary, assert_raises(Failure) { pipe.send(:verified_path) }.reason
        File.delete(foreign)
        File.delete(File.join(folder, "ntgcalls.dll"))
        assert_equal :binary, assert_raises(Failure) { pipe.send(:verified_path) }.reason
        assert_equal expected, checked
      end
    end
  end

  def test_session_change_while_entering_secret_aborts
    assert_equal :interrupted, assert_raises(Failure) {
      @hub.connect_telegram(@api) do
        Session.token = "other"
        +"private"
      end
    }.reason
    assert @pipe.closed
    assert_equal ["getAuthorizationState"], @pipe.requests.map { |r| r["@type"] }
  end
end
