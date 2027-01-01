class UsageSimulationTest < Minitest::Test
  include Communicator

  Context = Struct.new(:state, :current_control)
  FILTERS = [nil, :pinned, :unread, :drafts, :muted, :favourites, :bookmarks, :groups, :private, *NETWORKS.keys].freeze

  def setup
    Session.token = "simulated"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(NETWORKS.keys, true, true)
    Communicator::FixtureClient.connect(@hub)
    @box = @hub.inbox
    @screen = InboxWidget.new(View.new(@host), @host)
    @context = Context.new({})
    @flags = @box.chats.transform_values { |chat| { unread: chat.unread.positive? } }
    @filter = nil
  end

  def step(random, key, list)
    chat = @box.chats.fetch(key)
    state = @flags.fetch(key)
    case random.rand(14)
    when 0 then @box.pin(key, state[:pinned] = !state[:pinned])
    when 1 then @box.hide(key, state[:hidden] = !state[:hidden])
    when 2 then @box.bookmark(key, "1", state[:bookmarks] = !state[:bookmarks])
    when 3 then @box.change_list(:favourites, [key], state[:favourites] = !state[:favourites])
    when 4
      state[:drafts] = !state[:drafts]
      @hub.save_draft(key, state[:drafts] ? "Żółć 👋\n" : "")
    when 5
      @hub.mark_read(chat, @hub.history(chat).items.last.id)
      state[:unread] = state[:reminder] = false
    when 6
      return if chat.account.network == "messenger"
      @hub.mark_unread(chat)
      state[:unread] = state[:reminder] = true
    when 7
      @hub.send_text(chat, "Próba\n🙂", reply_to: "1")
      @hub.refresh
      state[:drafts] = false
      state[:unread] = !!state[:reminder]
    when 8
      list.index = random.rand(list.keys.size)
      list.trigger(:move)
    when 9 then @hub.refresh
    when 10 then @box.search = ["", "ola", "Klub", "brak wyniku", ""].sample(random: random)
    else @box.filter = @filter = FILTERS.sample(random: random)
    end
  end

  def expected_keys
    visible = @box.chats.values.select do |chat|
      next false if @flags.fetch(chat.key)[:hidden]
      next false unless chat.title.downcase.include?(@box.search.downcase)
      case @filter
      when nil then true
      when String then @filter == chat.account.network
      when :groups then chat.group
      when :private then !chat.group
      when :muted then chat.muted
      else @flags.fetch(chat.key)[@filter]
      end
    end
    visible.sort_by { |chat| [@flags.fetch(chat.key)[:pinned] ? 0 : 1, -chat.time.to_f, chat.key] }.map(&:key)
  end

  Integer(ENV.fetch("EGK_SIMULATION_SEEDS", "24")).times do |seed|
    define_method("test_widget_and_inbox_seed_#{seed}") do
      random = Random.new(seed)
      list = @context.current_control = @screen.control(@context)
      120.times do |index|
        step(random, @flags.keys.sample(random: random), list)
        previous = list.keys[list.index]
        list = @context.current_control = @screen.control(@context)
        position = "seed #{seed}, step #{index}"
        assert_equal expected_keys, list.keys.grep(Array), position
        assert_equal @screen.entries.values, list.options, position
        assert_includes 0...list.keys.size, list.index, position
        assert_equal previous, list.keys[list.index], position if list.keys.include?(previous)
        assert_equal list.keys[list.index], @box.selection, position
        assert_equal @flags.select { |_, v| v[:drafts] }.keys.sort, @hub.drafts.keys.sort, position
        list.keys.each_with_index do |key, row|
          next unless @flags.key?(key)
          assert_match(/\d\d:\d\d\z/, list.options.fetch(row), position)
        end
      end
      assert_empty @host.notices
    end
  end
end
