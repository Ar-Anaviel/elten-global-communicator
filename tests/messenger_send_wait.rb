class MessengerSendWaitTest < Minitest::Test
  include Communicator

  def setup
    @bridge = bridge = WhatsAppPipeTest::Bridge.new
    @pipe = MessengerPipe.new(nil)
    @pipe.define_singleton_method(:launch) { bridge }
    @nonce = "a0" * 16
    @bridge.handler = proc do |request|
      case request.fetch("op")
      when "continue_send", "close" then bridge.reply("ok" => true)
      when "cancel_send" then bridge.reply("ok" => false, "error" => "send_wait")
      end
    end
  end

  def teardown
    @pipe.close
    assert @pipe.instance_variable_get(:@worker).join(2)
  end

  def begin_send(op = "send")
    @token = WhatsAppPipeTest::Token.new
    caller_thread = Thread.new do
      @pipe.call({ "op" => op, "text" => "test" }, @token, timeout: 3)
    rescue WhatsAppPipeTest::Cancelled
      :cancelled
    rescue Failure => e
      e.reason
    end
    assert_equal op, @bridge.requests.pop(timeout: 2).fetch("op")
    caller_thread
  end

  def ready(nonce = @nonce)
    @bridge.reply("event" => "send_ready", "nonce" => nonce)
  end

  def test_confirmation_does_not_repeat_the_payload_or_turn_into_a_call
    action = begin_send
    @bridge.reply("event" => "call", "id" => "ring")
    ready
    assert_equal true, action.value["ok"]
    assert_equal({ "op" => "continue_send", "nonce" => @nonce }, @bridge.requests.pop(timeout: 1))
    assert @bridge.requests.empty?
    assert_equal ["ring"], @pipe.drain_calls.map { |event| event["id"] }
  end

  def test_cancelled_send_does_not_execute_after_network_recovery
    action = begin_send("send_voice")
    @token.cancel
    assert_equal :cancelled, action.value
    ready
    assert_equal({ "op" => "cancel_send", "nonce" => @nonce }, @bridge.requests.pop(timeout: 1))
    assert @bridge.requests.empty?
  end

  def test_cancel_during_confirmation_lock_wait_sends_only_the_matching_cancel
    action = begin_send
    waiting = Queue.new
    @pipe.define_singleton_method(:write_line) do |job, &before|
      waiting << true
      super(job, &before)
    end
    @pipe.instance_variable_get(:@write_lock).synchronize do
      ready
      assert waiting.pop(timeout: 2)
      @token.cancel
      assert_equal :cancelled, action.value
    end
    assert_equal({ "op" => "cancel_send", "nonce" => @nonce }, @bridge.requests.pop(timeout: 1))
    assert_empty @bridge.requests
  end

  def test_cancelled_poll_is_not_sent_after_reconnect
    action = begin_send("send_poll")
    @token.cancel
    assert_equal :cancelled, action.value
    ready
    assert_equal({ "op" => "cancel_send", "nonce" => @nonce }, @bridge.requests.pop(timeout: 1))
    assert @bridge.requests.empty?
  end

  def test_shutdown_prevents_waiting_send_but_allows_normal_session_close
    action = begin_send("forward")
    @pipe.shutdown
    ready
    assert_equal :send_wait, action.value
    assert_equal "cancel_send", @bridge.requests.pop(timeout: 1).fetch("op")
    assert_equal "close", @bridge.requests.pop(timeout: 1).fetch("op")
    assert @bridge.closed.pop(timeout: 2)
  end

  def test_invalid_confirmation_does_not_release_send
    action = begin_send("edit")
    ready("bad")
    assert_equal :uncertain, action.value
    assert @bridge.requests.empty?
  end

  def test_other_operations_cannot_confirm_a_send
    action = begin_send("history")
    ready
    assert_equal :format, action.value
    assert @bridge.requests.empty?
  end
end
