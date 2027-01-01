# Use the existing TDLib fixture alongside the WhatsApp pipe and the local Beeper API.
class TelegramTest
  def three_networks(order)
    Session.token = "simulated"
    host = Host.new
    @hub = host.hub = Hub.new(host)
    @hub.configure(NETWORKS.keys, true, true, wa_auto: false, routes: { "messenger" => "beeper" })
    @hub.define_singleton_method(:saved_whatsapp?) { false }
    @view = View.new(host)
    @pipe = WhatsAppTest::Pipe.new
    @beeper = FixtureAPI.new
    @api.define_singleton_method(:start) { |_| :td_ready }
    @chats = {}
    order.each do |network|
      case network
      when "whatsapp" then @hub.pair_whatsapp("12025550143", WhatsApp.new(@pipe, @hub.diagnostics)) { true }
      when "telegram" then @hub.connect_telegram(@api)
      when "messenger" then @hub.connect(Beeper.new(@beeper))
      end
      @hub.refresh
      chat = @hub.inbox.visible.find { |item| item.account.network == network }
      refute_nil chat
      @chats[network] = chat
      @hub.save_draft(chat.key, "draft #{network}")
      @hub.inbox.pin(chat.key, true)
      @hub.inbox.bookmark(chat.key, @hub.history(chat).items.fetch(0).id, true)
      assert_equal @chats.values.map(&:key).sort, @hub.drafts.keys.sort
    end
    assert_empty host.notices
    assert_equal 1, @view.connection_summary.scan(/Połączono/).size
    refute_match(/konto Połączenie bezpośrednie/, @view.chat_name(@chats["whatsapp"]))
  end

  NETWORKS.keys.permutation.each_with_index do |order, first|
    NETWORKS.keys.permutation.each_with_index do |leaving, second|
      define_method("test_add_remove_networks_#{first}_#{second}") do
        three_networks(order)
        enabled = order.dup
        leaving.each do |network|
          enabled.delete(network)
          @hub.configure(enabled, true, true)
          @hub.refresh
          assert_equal enabled.sort, @hub.inbox.visible.map { |c| c.account.network }.sort
          assert_equal enabled.sort, @hub.drafts.keys.map(&:first).sort
          @chats.each do |name, chat|
            active = enabled.include?(name)
            assert_equal active, @hub.connected_network?(name)
            assert_equal active, @hub.inbox.pinned?(chat.key)
            assert_equal active, @hub.inbox.bookmarked?(chat.key)
          end
        end
        assert @pipe.closed
        assert @api.closed
        assert @beeper.closed
        refute @hub.ready?
        assert_empty @beeper.requests.filter_map(&:last)
        refute @pipe.requests.any? { |request| %w[send read logout].include?(request["op"]) }
        assert_empty @api.methods_called.grep(/^(send|view|edit|delete)/)
      end
    end
  end

  def test_three_networks_partial_outage_and_return_during_telegram_reply
    three_networks(NETWORKS.keys)
    @hub.configure(NETWORKS.keys, true, true)
    chat = @chats.fetch("telegram")
    Form.steps = [proc do |form|
      list, editor = form.fields
      list.options_menu.choose(/^Odpowiedz$/)
      editor.set_text("Jeszcze piszę")
      @beeper.data["accounts"] = Failure.new(:offline)
      @pipe.account = "different"
      @hub.refresh
      form.timer.call
      assert_equal :expired, @hub.connection_failure("whatsapp")
      assert_equal :offline, @hub.connection_failure("messenger")
      assert_equal [chat.key], @hub.inbox.chats.keys
      refute @hub.drafts.key?(@chats.fetch("messenger").key)
      refute_includes @hub.draft_networks, "whatsapp"
      refute form.instance_variable_get(:@resumed)
      @hub.connect(Beeper.new(FixtureAPI.new))
      form.timer.call
      assert_nil @hub.connection_failure("messenger")
      assert_equal :expired, @hub.connection_failure("whatsapp")
      assert_equal "Jeszcze piszę", editor.text
      assert_equal :older, list.keys.last
      assert_match(/Odpowiadasz/, list.options.fetch(list.index))
      form.cancel_button.press
    end]
    ThreadView.new(@hub, @view, chat).run
    assert_equal({ chat.key => "Jeszcze piszę", @chats.fetch("messenger").key => "draft messenger" }, @hub.drafts)
    assert_equal ["sendChatAction"], @api.methods_called.grep(/^send/)
    refute_includes @api.requests.inspect, "Jeszcze piszę"
  end
end
