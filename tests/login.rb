class LoginTest < Minitest::Test
  include Communicator

  class Provider < TransportTest::Response
    attr_reader :metadata, :registration, :form
    attr_accessor :mode

    def initialize
      super
      @metadata = {
        "issuer" => "http://localhost:23373",
        "registration_endpoint" => "http://localhost:23373/oauth/register",
        "authorization_endpoint" => "http://localhost:23373/oauth/authorize",
        "token_endpoint" => "http://localhost:23373/oauth/token",
        "response_types_supported" => ["code"], "code_challenge_methods_supported" => ["S256"]
      }
    end

    def request(request, &block)
      @code = "200"
      response = case request.path
      when "/.well-known/oauth-authorization-server"
        @metadata
      when "/oauth/register"
        @registration = JSON.parse(request.body)
        @code = "201"
        { "client_id" => "TESTCLIENT", "redirect_uris" => @registration.fetch("redirect_uris") }
      when "/oauth/token"
        @form = URI.decode_www_form(request.body).to_h
        @code = "400" if @mode == :reject
        { "access_token" => "TESTACCESS", "refresh_token" => "TESTREFRESH", "token_type" => "Bearer",
          "expires_in" => @mode == :expired ? 0 : 3600 }
      else
        raise "Unexpected request"
      end
      @payload = JSON.generate(response)
      super(request, &block)
    end
  end

  def setup
    Session.token = "sample-session"
    @log = Diagnostics.new
    @token = EltenAPI::Tasks::CancellationToken.new
    @provider = Provider.new
    @oauth = OAuth.new(@log)
    provider = @provider
    @oauth.define_singleton_method(:local_http) { provider }
    @sockets = []
  end

  def teardown
    @sockets.each(&:close)
  end

  def visit(url, error: false)
    uri = URI.parse(url)
    assert_equal "localhost", uri.host
    assert_equal 23373, uri.port
    assert_equal "/oauth/authorize", uri.path
    @query = URI.decode_www_form(uri.query).to_h
    refute @query.key?("code_verifier")
    refute @query.key?("access_token")
    @redirect = URI.parse(@query.fetch("redirect_uri"))
    assert_equal "127.0.0.1", @redirect.host
    assert_operator @redirect.port, :>, 0
    @state = @query.fetch("state")
    params = error ? { "error" => "access_denied" } : { "code" => "TESTCODE" }
    send_callback(@redirect, URI.encode_www_form(params.merge("state" => @state)))
    true
  end

  def send_callback(uri, query, host: nil)
    client = TCPSocket.new("127.0.0.1", uri.port)
    @sockets << client
    host ||= "127.0.0.1:#{uri.port}"
    client.write("GET #{uri.path}?#{query} HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n")
    client
  end

  def test_oauth_flow_and_pkce
    api = @oauth.authorize(@token) { |url| visit(url) }
    assert_instance_of LocalAPI, api
    assert_equal ["authorization_code"], @provider.registration["grant_types"]
    assert_equal "none", @provider.registration["token_endpoint_auth_method"]
    assert_equal [@redirect.to_s], @provider.registration["redirect_uris"]
    assert_equal @redirect.to_s, @provider.form["redirect_uri"]
    assert_equal "TESTCODE", @provider.form["code"]
    assert_equal "TESTCLIENT", @provider.form["client_id"]
    assert_equal "S256", @query["code_challenge_method"]
    verifier = @provider.form.fetch("code_verifier")
    assert_equal 43, verifier.size
    assert_equal [Digest::SHA256.digest(verifier)].pack("m0").tr("+/", "-_").delete("="), @query["code_challenge"]
    assert_equal "application/x-www-form-urlencoded", @provider.requests.last["Content-Type"]
    assert_empty @provider.requests.last.body
    assert_equal %w[GET POST POST], @provider.requests.map(&:method)
    assert @provider.requests.all? { |request| request["Authorization"].nil? }
    response = @sockets.last.read
    assert_includes response, "200 OK"
    refute_includes response, "TESTCODE"
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", @redirect.port).close }
    report = @log.report
    assert_includes report, "http=201"
    [@state, @query["code_challenge"], @redirect.to_s, "TESTCODE", "TESTACCESS", "TESTREFRESH", verifier,
      "TESTCLIENT", "127.0.0.1", "localhost"].each { |value| refute_includes report, value }
    api.close
  end

  def test_pkce_standard_vector
    value = @oauth.send(:challenge, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    assert_equal "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", value
  end

  def test_probe_only_discovers
    @oauth.discover(@token)
    assert_equal ["/.well-known/oauth-authorization-server"], @provider.requests.map(&:path)
    assert_nil @provider.requests.first["Authorization"]
    assert_nil @provider.registration
  end

  def test_fresh_state_and_verifier
    @oauth.authorize(@token) { |url| visit(url) }.close
    state, verifier = @state, @provider.form.fetch("code_verifier")
    @oauth.authorize(@token) { |url| visit(url) }.close
    refute_equal state, @state
    refute_equal verifier, @provider.form.fetch("code_verifier")
  end

  def test_unsafe_discovery
    ["http://localhost:23373.evil.invalid/oauth/token", "http://localhost:23374/oauth/token",
     "https://example.invalid/oauth/token", "http://127.0.0.1:23373/oauth/token?query=x",
     "http://localhost:23373/oauth/../token"].each do |url|
      @provider.metadata["token_endpoint"] = url
      error = assert_raises(Failure) { @oauth.authorize(@token) { flunk } }
      assert_equal :unsafe, error.reason
      assert_nil @provider.registration
    end
  end

  def test_no_downgrade
    @provider.metadata["code_challenge_methods_supported"] = ["plain"]
    assert_equal :unsupported, assert_raises(Failure) { @oauth.authorize(@token) { flunk } }.reason
    assert_nil @provider.registration
  end

  def test_consent_denied_does_not_exchange
    error = assert_raises(Failure) { @oauth.authorize(@token) { |url| visit(url, error: true) } }
    assert_equal :denied, error.reason
    assert_nil @provider.form
    assert_equal :denied, @log.entries.last.result
  end

  def test_browser_failure_closes_listener
    error = assert_raises(Failure) { @oauth.authorize(@token) { false } }
    assert_equal :browser, error.reason
    assert_nil @provider.form
    port = URI.parse(@provider.registration["redirect_uris"].first).port
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", port).close }
  end

  def test_ignores_invalid_returns
    callback = OAuthCallback.new(@log)
    uri = URI.parse(callback.redirect_uri)
    send_callback(uri, "state=correct&code=A", host: "other.invalid")
    send_callback(uri, "state=wrong&code=B")
    send_callback(uri, "state=correct&state=wrong&code=C")
    send_callback(uri, "state=correct&code=D&error=declined")
    send_callback(uri, "state=correct&code=E")
    assert_equal "E", callback.wait("correct", @token, timeout: 2)
    assert_equal [:invalid_callback, :state, :invalid_callback, :invalid_callback, :ok], @log.entries.map(&:result)
    assert_equal %w[wrong_host state duplicate conflict], @log.report.scan(/callback_issue=(\w+)/).flatten.reverse
    refute_match(/correct|wrong&|other\.invalid|denied&|code=E|127\.0\.0\.1/, @log.report)
  ensure
    callback&.close
  end

  def test_callback_reports_only_validation_categories_and_response_failures
    callback = OAuthCallback.new(@log)
    host = URI.parse(callback.redirect_uri).authority
    request = "GET /oauth/callback?state=private-state"
    ["", "private-malformed", request, request + "&code=private%00value"].each do |line|
      line = line + " HTTP/1.1\r\nHost: #{host}" unless line.empty?
      assert_equal [:invalid_callback], callback.send(:decode, line, "private-state")
    end
    [:wait_writable, 1, :failure, :ok].each do |result|
      socket = Object.new
      socket.define_singleton_method(:write_nonblock) do |body, **|
        raise Errno::EPIPE, "private-response" if result == :failure
        result == :ok ? body.bytesize : result
      end
      callback.send(:respond, socket, :ok)
    end
    report = @log.report
    assert_equal %w[incomplete malformed missing_code invalid_code write_blocked short_write write_failed],
      report.scan(/callback_issue=(\w+)/).flatten.reverse
    assert_equal 3, report.scan(/result=unconfirmed point=auth_callback phase=response/).size
    assert_includes report, "exception=Errno::EPIPE"
    refute_match(/private-|127\.0\.0\.1|HTTP|Host:/, report)
  ensure
    callback&.close
  end

  def test_cancel_and_timeout
    callback = OAuthCallback.new(@log)
    assert_equal :timeout, assert_raises(Failure) { callback.wait("state", @token, timeout: 0) }.reason
    assert_raises(EltenAPI::Tasks::Cancelled) do
      @oauth.authorize(@token) do |_url|
        @token.cancel
        true
      end
    end
    assert_nil @provider.form
    assert_equal :interrupted, @log.entries.last.result
  end

  def test_exchange_errors_and_expiry
    @provider.mode = :reject
    error = assert_raises(Failure) { @oauth.authorize(@token) { |url| visit(url) } }
    assert_equal :service, error.reason
    assert_equal 400, @log.entries.last.http
    assert_equal 1, @provider.requests.count { |request| request.path == "/oauth/token" }
    @provider.mode = :expired
    assert_equal :expired, assert_raises(Failure) { @oauth.authorize(@token) { |url| visit(url) } }.reason
  end

  def test_diagnostics_boundary
    @log.record("TESTCHAT", "TESTNAME", http: "TESTACCESS", ms: "TESTCODE")
    assert_raises(RuntimeError) { @log.track(:accounts) { raise "TESTSECRET" } }
    report = @log.report
    refute_includes report, "TEST"
    assert_includes report, "stage=internal result=error"
    130.times { @log.record(:session, :ready) }
    assert_equal 120, @log.entries.size
    @log.clear
    assert_empty @log.entries
  end

  def test_session_switch_and_manual_failure
    hub = Hub.new(Host.new)
    hub.configure(["telegram"], true, false, routes: { "telegram" => "beeper" })
    assert_equal :credentials, assert_raises(Failure) { hub.manual("TESTSECRET\n") }.reason
    refute hub.ready?
    refute_includes hub.diagnostics.report, "TESTSECRET"
    assert_match(/module=beeper .*point=auth_validation auth_field=token auth_issue=invalid_format/, hub.diagnostics.report)
    assert_equal :credentials, hub.diagnostics.entries.last.result
    Session.token = "second"
    hub.check_session
    assert_equal [:changed], hub.diagnostics.entries.map(&:result)
  end

  def test_beeper_auth_rejects_empty_token_before_calling_manual_login
    host = Host.new
    hub = host.hub = Hub.new(host)
    hub.configure(["telegram"], true, false, routes: { "telegram" => "beeper" })
    view = View.new(host)
    view.define_singleton_method(:choose_index) { |*, **| 1 }
    view.define_singleton_method(:confirm) { |_| true }
    view.define_singleton_method(:secret_input) { |*, **| +"" }
    hub.define_singleton_method(:manual) { |_| raise "unexpected login" }
    assert_nil view.send(:connect)
    report = hub.diagnostics.report
    assert_match(/module=beeper .*point=auth_validation auth_field=token auth_issue=empty/, report)
    refute_includes report, "point=auth_submit"
    assert_nil Diagnostics.current
  end

  def test_login_refused_before_starting_any_client
    hub = Hub.new(Host.new)
    hub.instance_variable_set(:@pairing, Object.new)
    assert_equal :busy, assert_raises(Failure) { hub.pair_whatsapp(nil) }.reason
    assert_equal :busy, assert_raises(Failure) { hub.connect_messenger }.reason
    assert_equal :busy, assert_raises(Failure) { hub.connect_telegram }.reason
    assert_equal :unavailable, assert_raises(Failure) { hub.connect }.reason
    hub.instance_variable_set(:@operation, @token)
    assert_equal :busy, assert_raises(Failure) { hub.connect }.reason
    report = hub.diagnostics.report
    assert_match(/module=beeper .*result=unavailable point=auth_flow auth_field=session auth_issue=unavailable phase=before/, report)
    %w[whatsapp messenger telegram beeper].each do |network|
      assert_match(/module=#{network} .*result=busy point=auth_flow auth_field=session auth_issue=busy phase=before/, report)
    end
    refute_includes report, "point=auth_submit"
  end

  def test_beeper_exchange_maps_transport_failures_without_logging_raw_responses
    {
      JSON::ParserError => :format, Net::HTTPBadResponse => :format, Timeout::Error => :timeout, IOError => :offline
    }.each do |type, reason|
      log = Diagnostics.new
      api = LocalAPI.new("PRIVATE-TOKEN", log)
      http = TransportTest::Response.new
      http.define_singleton_method(:read_body) { raise type, "private-response C:/private/data" }
      api.define_singleton_method(:local_http) { http }
      failure = assert_raises(Failure) { api.request("accounts", @token) }
      assert_equal reason, failure.reason
      assert_nil failure.cause
      report = log.report
      assert_match(/module=beeper .*result=#{reason} point=beeper_exchange phase=response .*exception=#{type.name}/, report)
      assert_equal 1, report.scan(/ trace=\S+/).uniq.size
      refute_match(/PRIVATE-TOKEN|private-response|private\/data/, report)
    end
  end

  def test_no_account_no_stored_access
    hub = Hub.new(Host.new)
    hub.configure(["telegram"], true, false, routes: { "telegram" => "beeper" })
    api = FixtureAPI.new
    assert_equal :unavailable, assert_raises(Failure) { hub.connect(Beeper.new(api)) }.reason
    refute hub.ready?
    assert api.closed
    assert_empty hub.inbox.chats
  end

  def test_login_adopts_only_validated_session
    hub = Hub.new(Host.new)
    hub.configure(["messenger"], true, false, routes: { "messenger" => "beeper" })
    api = FixtureAPI.new
    assert hub.connect(nil, oauth: true) { |token, _progress| token.raise_if_cancelled!; api }
    assert hub.connected?
    assert_equal 1, hub.inbox.visible.size
    assert_equal :ready, hub.diagnostics.entries.last.result
    refute_includes hub.diagnostics.report, api.chat["title"]
    hub.disconnect
    assert api.closed
    refute hub.connected?
  end

  def test_session_switch_during_login_discards_result
    hub = Hub.new(Host.new)
    hub.configure(["messenger"], true, false, routes: { "messenger" => "beeper" })
    api = FixtureAPI.new
    error = assert_raises(Failure) do
      hub.connect(nil, oauth: true) do |_token, _progress|
        Session.token = "new-session"
        api
      end
    end
    assert_equal :unavailable, error.reason
    assert api.closed
    refute hub.connected?
    assert_empty hub.inbox.chats
    assert_equal [:changed], hub.diagnostics.entries.map(&:result)
  end

end

class TelegramAuthorizationTest < Minitest::Test
  include Communicator

  def setup
    @log = Diagnostics.new
    @auth = TelegramAuthorization.new(7, @log)
  end

  def transition(state, id = 7)
    @auth.accept({ "@client_id" => id, "@type" => "updateAuthorizationState",
      "authorization_state" => { "@type" => "authorizationState#{state}", "password_hint" => "TESTHINT" } })
  end

  def test_international_phone_prefix_only_affects_the_phone_step
    login = TelegramLogin.new(Struct.new(:diagnostics, :check_session).new(@log, 1))
    inputs = []
    login.define_singleton_method(:input_text) { |*, **| inputs.shift }
    login.define_singleton_method(:secret_input) { |*, **| inputs.shift }
    ["001 (202) 555-0100", "+1 202 555 0100", "12025550100"].each do |raw|
      inputs << raw.dup
      assert transition("WaitPhoneNumber")
      result = login.send(:ask, :td_phone, 1)
      assert_equal "+12025550100", @auth.request(:td_phone, result)["phone_number"]
      assert transition("WaitCode")
      inputs << +"001234"
      assert_equal "001234", @auth.request(:td_code, login.send(:ask, :td_code, 1))["code"]
    end
    ["00", "00012025550100", "+0012025550100", "00+12025550100", "012025550100",
     "00123456", "001234567890123456", "00x12025550100"].each do |raw|
      number = raw.dup
      inputs << number
      assert_equal :format, assert_raises(Failure) { login.send(:ask, :td_phone, 1) }.reason
      assert_empty number
    end
    assert_nil login.send(:ask, :td_phone, 1)
    refute_match(/12025550100|555-0100|001234/, @log.report)
  end

  def test_authentication_states_and_payloads
    assert transition("WaitTdlibParameters")
    assert_raises(Failure) { @auth.request(:td_parameters, {}) }
    settings = { "api_id" => 1, "api_hash" => "TESTHASH", "database_directory" => "TESTDIR",
      "files_directory" => "TESTFILES", "database_encryption_key" => "TESTKEY" }
    assert_equal "setTdlibParameters", @auth.request(:td_parameters, settings)["@type"]
    assert transition("WaitPhoneNumber")
    phone = @auth.request(:td_phone, "TESTPHONE")
    assert_equal "setAuthenticationPhoneNumber", phone["@type"]
    assert_equal "TESTPHONE", phone["phone_number"]
    assert transition("WaitEmailAddress")
    assert_equal "setAuthenticationEmailAddress", @auth.request(:td_email, "TESTMAIL")["@type"]
    assert transition("WaitEmailCode")
    code = @auth.request(:td_email_code, "TESTCODE")
    assert_equal "emailAddressAuthenticationCode", code["code"]["@type"]
    assert transition("WaitCode")
    assert_equal "checkAuthenticationCode", @auth.request(:td_code, "TESTCODE")["@type"]
    assert transition("WaitPassword")
    assert_equal "checkAuthenticationPassword", @auth.request(:td_password, "TESTPASSWORD")["@type"]
    assert transition("Ready")
    assert_equal :td_ready, @auth.step
    assert_raises(Failure) { @auth.request(:td_password, "TESTPASSWORD") }
    assert_includes @log.report, "result=interrupted point=auth_validation auth_field=password auth_issue=step_changed"
    assert transition("Closing")
    refute transition("Ready")
    assert transition("Closed")
    refute transition("WaitPhoneNumber")
    refute_includes @log.report, "TEST"
    refute_includes @auth.inspect, "TEST"
  end

  def test_tdlib_reports_the_platform_and_egk_version
    original = Communicator.method(:mac?)
    { true => "macOS", false => "Windows" }.each do |mac, platform|
      Communicator.define_singleton_method(:mac?) { mac }
      @auth = TelegramAuthorization.new(7, @log)
      assert transition("WaitTdlibParameters")
      settings = { "api_id" => 1, "api_hash" => "TESTHASH", "database_directory" => "TESTDIR",
        "files_directory" => "TESTFILES", "database_encryption_key" => "TESTKEY" }
      params = @auth.request(:td_parameters, settings)
      assert_equal platform, params["system_version"]
      assert_equal "Elten Global Communicator", params["device_model"]
      assert_equal VERSION, params["application_version"]
    end
  ensure
    Communicator.define_singleton_method(:mac?, original)
  end

  def test_wrong_client_stale_response_and_throttle
    refute transition("Ready", 8)
    assert transition("WaitCode")
    first = @auth.request(:td_code, "TEST")
    assert_raises(Failure) { @auth.request(:td_code, "TEST") }
    wrong = { "@client_id" => 7, "@extra" => "bad", "@type" => "error", "code" => 400, "message" => "TEST" }
    refute @auth.accept(wrong)
    first_error = wrong.merge("@extra" => first["@extra"])
    assert @auth.accept(first_error)
    assert_equal :rejected, @auth.fault
    second = @auth.request(:td_code, "TEST")
    refute @auth.accept(first_error)
    assert @auth.accept(first_error.merge("@extra" => second["@extra"], "code" => 429))
    assert_equal :busy, assert_raises(Failure) { @auth.request(:td_code, "TEST") }.reason
    assert_includes @log.report, "result=busy point=auth_validation auth_field=code auth_issue=busy"
    assert_includes @log.report, "result=rejected point=auth_submit auth_field=code phase=response"
    refute_includes @log.report, "TEST"
  end

  def test_unsupported_state_does_not_authorize
    assert transition("WaitRegistration")
    assert_equal :unsupported, @auth.fault
    assert_raises(Failure) { @auth.request(:td_phone, "TEST") }
    @auth.close
    refute transition("Ready")
  end

  def test_local_checks_and_report_retention
    Session.token = "session-sample"
    hub = Hub.new(Host.new)
    assert hub.check_environment
    assert_equal [:environment, :pkce, :pkce, :listener, :listener, :environment],
      hub.diagnostics.entries.map(&:stage)
    hub.configure(["telegram"], true, false, routes: { "telegram" => "beeper" })
    assert_raises(Failure) { hub.manual("TESTSECRET\n") }
    150.times { hub.diagnostics.record(:poll, :ok) }
    assert_includes hub.diagnostics.report, "stage=credentials result=credentials"
    refute_includes hub.diagnostics.report, "TESTSECRET"
    hub.diagnostics.clear
    refute_includes hub.diagnostics.report, "stage=credentials result=credentials"
  end
end
