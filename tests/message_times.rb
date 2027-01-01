class MessageTimesTest < Minitest::Test
  include Communicator
  include Communicator::MessageTimes

  def setup
    @today = Date.new(2027, 1, 1)
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @chat = Struct.new(:group, :account).new(false, Struct.new(:network).new("messenger"))
    @sent = Time.local(2026, 12, 31, 23, 58)
    @delivery = Time.local(2027, 1, 1, 0, 3)
    @read = Time.local(2027, 1, 1, 0, 17)
    @message = Message.new("m", "", "Tekst", @sent, true, nil, nil, false, "SUCCESS", nil, nil)
  end

  def test_local_calendar_day_not_elapsed_hours
    assert_equal "wczoraj o 23:58", message_time(@sent.getutc, @today)
    assert_equal "dzisiaj o 00:03", message_time(@delivery.getutc, @today)
    assert_equal "30.12.2026 o 12:35", message_time(Time.local(2026, 12, 30, 12, 35), @today)
    assert_nil message_time(Time.at(0), @today)
    assert_nil message_time(nil, @today)
  end

  def test_compact_time_uses_local_dates_even_across_the_new_year
    assert_equal "23:58", message_time(@sent.getutc, @today.prev_day, compact: true)
    assert_equal "31.12.2026, 23:58", message_time(@sent.getutc, @today, compact: true)
    assert_equal "00:03", message_time(@delivery.getutc, @today, compact: true)
    assert_nil message_time(Time.at(0), @today, compact: true)
    assert_nil message_time(nil, @today, compact: true)
  end

  def test_full_message_does_not_attribute_the_send_time_to_delivery_or_read
    assert_equal "Wysłano wczoraj o 23:58", message_stamp(@message, @today)
    assert_equal "Wyświetlono. Wysłano wczoraj o 23:58", message_stamp(@message.with(status: "READ"), @today)
    assert_equal "Dostarczono. Wysłano wczoraj o 23:58", message_stamp(@message.with(status: "DELIVERED"), @today)
    assert_equal "Wysłano wczoraj o 23:58", message_stamp(@message.with(mine: false), @today)
    assert_nil message_stamp(@message.with(mine: false, time: nil), @today)
    %w[PENDING FAIL_RETRIABLE FAIL_PERMANENT].each do |status|
      refute_match(/Wysłano/, message_stamp(@message.with(status: status), @today))
      refute_match(/Wysłano/, receipt_lines(MessageInfo.new(@message, status, [], []), @today).join)
    end
  end

  def test_exact_receipts_and_status_only
    info = MessageInfo.new(@message, "READ", [Receipt.new("Ada", @delivery)], [Receipt.new("Ada", @read)])
    assert_equal ["Wysłano wczoraj o 23:58", "Dostarczono dzisiaj o 00:03", "Wyświetlono dzisiaj o 00:17"],
      receipt_lines(info, @today)
    assert_equal ["Wysłano wczoraj o 23:58", "Dostarczono", "Wyświetlono"],
      receipt_lines(info.with(delivered: [Receipt.new("Ada", nil)], readers: []), @today)
    assert_equal ["Wysłano wczoraj o 23:58", "Wyświetlono"], receipt_lines(info.with(delivered: [], readers: []), @today)
  end

  def test_group_displays_only_known_times_for_each_person
    @chat.group = true
    info = MessageInfo.new(@message, "SUCCESS", [Receipt.new("Ada", @delivery), Receipt.new("Emil", nil)],
      [Receipt.new("Emil", @read)])
    assert_equal ["Wysłano wczoraj o 23:58", "Potwierdzenia doręczenia", "Ada, dzisiaj o 00:03", "Emil",
      "Potwierdzenia odczytu", "Emil, dzisiaj o 00:17"], receipt_lines(info, @today)
  end

  def test_whatsapp_readers_precede_deliveries_in_group_and_private_chats
    @chat.account.network = "whatsapp"
    info = MessageInfo.new(@message, "READ", [Receipt.new("Ada", @delivery)], [Receipt.new("Ada", @read)])
    assert_equal ["Wysłano wczoraj o 23:58", "Wyświetlono dzisiaj o 00:17", "Dostarczono dzisiaj o 00:03"],
      receipt_lines(info, @today)
    @chat.group = true
    assert_equal ["Wysłano wczoraj o 23:58", "Potwierdzenia odczytu", "Ada, dzisiaj o 00:17",
      "Potwierdzenia doręczenia", "Ada, dzisiaj o 00:03"], receipt_lines(info, @today)
    assert_equal ["Wysłano wczoraj o 23:58", "Brak potwierdzeń odczytu.", "Potwierdzenia doręczenia",
      "Ada, dzisiaj o 00:03"], receipt_lines(info.with(status: "DELIVERED", readers: []), @today)
  end

  def test_bridge_does_not_mix_up_recipients_or_use_invalid_times
    row = { "id" => "m", "text" => "Tekst", "mine" => true, "time" => @sent.to_i }
    data = { "message" => row, "delivered" => ["Ala", "123456789@lid"], "delivered_at" => [@delivery.to_i, 0],
      "readers" => [{ "name" => "Emil", "time" => @read.to_i }] }
    [WhatsApp, Messenger].each do |client|
      source = client.allocate
      source.define_singleton_method(:query) { |*| data }
      data["delivered_at"] = [@delivery.to_i, 0]
      info = source.message_info(@chat, "m", nil)
      assert_equal "READ", info.status
      assert_equal [Receipt.new("Ala", @delivery), Receipt.new(nil, nil)], info.delivered
      assert_equal [Receipt.new("Emil", @read)], info.readers
      [nil, [@delivery.to_i], [0, -1], [1_800_000_000_000, "invalid"]].each do |times|
        data["delivered_at"] = times
        assert_equal [nil, nil], source.message_info(@chat, "m", nil).delivered.map(&:time)
      end
    end
  end
end
