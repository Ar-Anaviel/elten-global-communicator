class WhatsAppPairingTest < Minitest::Test
  include Communicator

  class Pipe < WhatsAppTest::Pipe
    attr_accessor :saved, :states, :reconnect_errors, :drop_snapshot

    def initialize
      super
      @states, @reconnect_errors = [], []
      @saved = false
    end

    def call(data, token, **options)
      token.raise_if_cancelled!
      case data.fetch("op")
      when "status"
        @requests << data
        step = @states.shift || raise("extra check")
        raise step if step.is_a?(Exception)
        @saved = true if step["saved"]
        step
      when "reconnect"
        @requests << data
        error = @reconnect_errors.shift
        raise error if error
        {}
      when "snapshot"
        if @drop_snapshot
          @drop_snapshot = false
          @requests << data
          raise Communicator::Failure.new(:offline)
        end
        super
      else
        super
      end
    end
  end

  def setup
    Session.token = "sim"
    host = Host.new
    @hub = host.hub = Hub.new(host)
    @hub.configure(["whatsapp"], false, false)
    @view = View.new(host)
    pipe = @pipe = Pipe.new
    @hub.define_singleton_method(:saved_whatsapp?) { pipe.saved }
    @client = WhatsApp.new(pipe, @hub.diagnostics)
    @client.define_singleton_method(:sleep) { |_| nil }
  end

  def step(state, saved: true, retry_allowed: false)
    { "state" => state, "paired" => saved, "saved" => saved, "retry" => retry_allowed }
  end

  def pair
    @hub.pair_whatsapp("12025550143", @client, remember: true) { true }
  end

  def calls
    @pipe.requests.map { |req| req["op"] }
  end

  def test_disconnect_before_ready_then_retry_without_new_code
    @hub.diagnostics.level = "DEBUG"
    @pipe.states = [step("waiting"), step("offline", retry_allowed: true), step("ready")]
    assert pair
    assert @hub.whatsapp?
    assert_equal %w[hello pair status status reconnect status snapshot remember], calls
    events = @hub.diagnostics.entries.map(&:stage)
    assert_operator events.index(:wa_save), :<, events.index(:wa_sync)
    assert_equal 1, events.count(:wa_paired)
    assert_includes events, :wa_checkpoint
    refute_match(/12025550143|ABCD|trial-account/, @hub.diagnostics.report)
  end

  def test_late_pair_success_after_disconnect_is_not_discarded
    @pipe.states = [step("offline", saved: false), step("offline"), step("ready")]
    assert pair
    assert_equal 1, calls.count("pair")
    assert_equal 0, calls.count("reconnect")
  end

  def test_timeout_after_confirmation_offers_restore_instead_of_pairing
    @pipe.states = [step("waiting"), EltenAPI::Tasks::TimedOut.new]
    assert_equal :timeout, assert_raises(Failure) { pair }.reason
    assert @pipe.closed
    refute @hub.whatsapp?
    assert @hub.saved_whatsapp?
    assert_match(/Sesja jest zapisana.*Wznów/, @view.connection_status)
    refute_match(/Sparuj/, @view.connection_actions.fetch(:pair_whatsapp))
    refute_includes calls, "logout"
    refute_includes calls, "snapshot"
    @pipe.states = [step("ready", saved: false)]
    assert @hub.pair_whatsapp(nil, @client, restore: true)
    assert_equal 1, calls.count("pair")
    assert_equal 1, calls.count("restore")
  end

  def test_no_confirmation_reports_possible_phone_entry_and_does_not_restore
    @pipe.states = [EltenAPI::Tasks::TimedOut.new]
    assert_equal :wa_unconfirmed, assert_raises(Failure) { pair }.reason
    assert_includes @hub.diagnostics.report, "result=wa_unconfirmed point=auth_state auth_field=session phase=response"
    assert_match(/Brak zapisanej sesji.*Połączone urządzenia/, @view.connection_status)
    assert_includes @view.connection_actions.fetch(:pair_whatsapp), "Sparuj"
    assert_equal %w[hello pair status], calls
    assert @pipe.closed
  end

  def test_lost_link_before_confirmation_cannot_attempt_reconnect
    @pipe.states = Array.new(10) { step("offline", saved: false, retry_allowed: true) }
    assert_equal :wa_pair_offline, assert_raises(Failure) { pair }.reason
    assert_includes @hub.diagnostics.report, "result=wa_pair_offline point=auth_state auth_field=session phase=response"
    assert_match(/Połączenie przerwane przed zapisem/, @view.connection_status)
    refute_includes calls, "reconnect"
    refute_includes calls, "remember"
  end

  def test_retry_limit_and_saved_session_preserved
    @pipe.states = Array.new(2) { step("offline", retry_allowed: true) }
    @pipe.reconnect_errors = Array.new(2) { Failure.new(:offline) }
    assert_equal :offline, assert_raises(Failure) { pair }.reason
    assert_equal 2, calls.count("reconnect")
    assert @hub.saved_whatsapp?
    assert @pipe.closed
    refute_includes calls, "logout"
  end

  def test_first_sync_can_resume_after_connection_drop
    @pipe.states = [step("ready"), step("offline"), step("ready")]
    @pipe.drop_snapshot = true
    assert pair
    assert_equal 2, calls.count("snapshot")
    assert_equal 1, calls.count("pair")
    assert_equal 1, calls.count("remember")
  end

  def test_cancel_after_confirmation_does_not_delete_saved_session
    @pipe.states = [step("waiting"), EltenAPI::Tasks::Cancelled.new]
    assert_equal :interrupted, assert_raises(Failure) { pair }.reason
    assert @hub.saved_whatsapp?
    assert @pipe.closed
    assert_match(/Możesz ją wznowić/, @view.connection_status)
    refute_includes calls, "logout"
    refute_includes calls, "forget"
  end

  [:timeout, :interrupted, :offline].each do |ending|
    define_method("test_phone_confirmed_but_local_save_failed_before_#{ending}") do
      confirmed = step("waiting", saved: false).merge("paired" => true)
      final = case ending
      when :timeout then EltenAPI::Tasks::TimedOut.new
      when :interrupted then EltenAPI::Tasks::Cancelled.new
      when :offline then confirmed.merge("state" => "offline")
      end
      @pipe.states = [confirmed, final]
      assert_equal :wa_unsaved, assert_raises(Failure) { pair }.reason
      assert_match(/potwierdził parowanie/, @view.connection_status)
      assert_match(/Brak zapisanej sesji/, @view.connection_summary)
      refute_match(/Wznów|usuń zapisane klucze/i, @view.connection_actions.fetch(:pair_whatsapp))
      assert_equal [:ok], @hub.diagnostics.entries.select { |e| e.stage == :wa_paired }.map(&:result)
      assert_empty calls & %w[restore reconnect logout forget]
      assert @pipe.closed
      @pipe.saved = true
      assert_match(/Wznów/, @view.connection_actions.fetch(:pair_whatsapp))
      refute_match(/Brak zapisanej sesji|Sparuj/, @view.connection_summary)
    end
  end

  [0, 1, 5, 9].product([0, 1, 2, 3], [false, true]).each do |delay, attempts, drop|
    define_method("test_pairing_delay_#{delay}_retries_#{attempts}_sync_drop_#{drop}") do
      @pipe.states = Array.new(delay) { step("offline", saved: false, retry_allowed: true) }
      @pipe.states.concat(Array.new(attempts) { step("offline", retry_allowed: true) })
      @pipe.states << step("ready")
      @pipe.states << step("ready") if drop
      @pipe.drop_snapshot = drop
      assert pair
      assert @hub.whatsapp?
      assert_equal [attempts, 2].min, calls.count("reconnect")
      assert_equal 1, calls.count("pair")
      assert_equal 1, calls.count("remember")
      assert_equal drop ? 2 : 1, calls.count("snapshot")
      assert_empty calls & %w[restore logout forget]
      assert_empty @pipe.states
      refute_match(/12025550143|ABCD|trial-account/, @hub.diagnostics.report)
    end
  end

  def test_diagnostics_show_most_recent_pairing_first
    log = @hub.diagnostics
    before = log.report.lines.drop(1)
    2.times do
      log.begin_attempt
      log.record(:wa_code, :ok)
      log.preserve_login
    end
    assert_match(/login=2/, log.report.lines[1])
    assert_match(/login=1/, log.report.lines[2])
    assert_equal before, log.report.lines.drop(3)
  end
end
