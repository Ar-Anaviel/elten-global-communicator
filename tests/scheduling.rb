require "tmpdir"

class SchedulingTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sample-session"
    @dir = Dir.mktmpdir("egk-schedule")
    path = @dir
    @host = Host.new
    @host.define_singleton_method(:data_path) { |name| File.join(path, name) }
    @hub = @host.hub = Hub.new(@host)
    FixtureClient.connect(@hub)
    @chat = @hub.inbox.chats.values.find { |c| c.account.network == "telegram" }
    @client = @hub.thread_source(@chat.key)
    @client.define_singleton_method(:presence_available?) { |chat| !chat.group }
    @client.define_singleton_method(:contact_online?) { |*| true }
    @sent = []
    sent = @sent
    @client.define_singleton_method(:send_text) { |c, text, _| sent << [c.key, text] }
  end

  def teardown
    @hub.disconnect
    FileUtils.remove_entry_secure(@dir)
  end

  def tick
    @hub.instance_variable_set(:@next_schedule_check, nil)
    @hub.send(:tick_schedule)
  end

  def store = @hub.instance_variable_get(:@schedule_store)

  def timed(seconds = 0)
    item = @hub.schedule_message(@chat, "Text for later", Time.now.to_i + 3600)
    store.replace(item, item.with(due: Time.now.to_i + seconds))
  end

  def test_encrypted_reopen_and_integrity
    item = timed(600)
    file = Dir[File.join(@dir, "*.bin")].fetch(0)
    bytes = File.binread(file)
    refute_includes bytes, item.text
    refute_includes bytes, item.title
    assert_equal [item], ScheduleStore.new(@host, SessionFiles.settings_path).items
    other = ScheduleStore.new(@host, "different")
    assert_empty other.items
    bytes.setbyte(25, bytes.getbyte(25) ^ 1)
    File.binwrite(file, bytes)
    error = assert_raises(Failure) { ScheduleStore.new(@host, SessionFiles.settings_path).items }
    assert_equal :schedule_storage, error.reason
    assert_raises(Failure) { @hub.cancel_scheduled(item) }
    assert_equal bytes, File.binread(file)
  end

  def test_missed_and_future_entries_are_not_sent
    missed = timed(-180)
    future = timed(600)
    tick
    tick
    assert_equal "missed", @hub.schedules.find { |item| item.id == missed.id }.state
    assert_includes @hub.schedules, future
    assert_empty @sent
    assert_raises(Failure) { @hub.schedule_message(@chat, "too late", Time.now.to_i) }
  end

  def test_pending_delivery_is_not_replayed_after_a_restart
    item = timed
    @hub.save_draft(item.key, "other draft")
    tick
    assert_equal [[item.key, item.text]], @sent
    assert_equal "uncertain", ScheduleStore.new(@host, SessionFiles.settings_path).items.first.state
    assert_raises(Failure) { @hub.cancel_scheduled(@hub.schedules.first) }
    tick
    assert_empty @hub.schedules
    assert_equal "other draft", @hub.drafts[item.key]
    assert_equal 1, @sent.size
  end

  def test_stale_entry_cannot_overwrite_a_new_schedule
    item = timed(600)
    copy = ScheduleStore.new(@host, SessionFiles.settings_path)
    old = copy.items.first
    @hub.cancel_scheduled(item)
    assert_raises(Failure) { copy.replace(old, old.with(state: "missed")) }
    assert_empty @hub.schedules
  end

  def test_online_delivery_cancellation_and_privacy
    @hub.schedule_message(@chat, "later", nil)
    tick
    tick
    tick
    assert_equal [[@chat.key, "later"]], @sent
    assert_empty @hub.schedules
    item = @hub.schedule_message(@chat, "cancel", nil)
    tick
    @hub.cancel_scheduled(item)
    tick
    assert_equal 1, @sent.size
    @hub.instance_variable_set(:@previews, [])
    @hub.schedule_message(@chat, nil, nil)
    tick
    tick
    assert_empty @hub.schedules
    refute_includes @host.notices.last.body, @chat.title
    assert_equal 1, @sent.size
  end

  def test_hidden_and_stale_presence_do_not_trigger
    @client.define_singleton_method(:contact_online?) { |*| false }
    item = @hub.schedule_message(@chat, "wait", nil)
    tick
    tick
    assert_equal [item], @hub.schedules
    job = ScheduledMessages::ScheduleJob.new(nil, item, @client, @chat, :presence)
    result = Struct.new(:value, :error).new(Time.now.to_f - 15, nil)
    @hub.send(:finish_schedule_job, job, result)
    assert_empty @sent
    assert_equal [item], @hub.schedules
    assert_raises(Failure) { @hub.schedule_message(@chat.with(group: true), "group", nil) }
  end

  def test_wrong_account_route_and_title_do_not_match
    item = timed
    source = @hub.instance_variable_get(:@source)
    refute item.matches?(@chat.with(title: "someone else"), source)
    refute item.matches?(@chat.with(account: @chat.account.with(id: "else")), source)
    refute item.with(route: "beeper/Fixture").matches?(@chat, source)
    @hub.inbox.chats[@chat.key] = @chat.with(title: "different")
    tick
    assert_empty @sent
    assert_equal "waiting", @hub.schedules.first.state
  end

  def test_all_direct_services_and_beeper_have_isolated_timed_targets
    rows = @hub.inbox.chats.values.group_by { |chat| chat.account.network }.values.map(&:first)
    assert_equal %w[messenger telegram whatsapp], rows.map { |chat| chat.account.network }.sort
    rows.each do |chat|
      item = @hub.schedule_message(chat, "sample", Time.now.to_i + 3600)
      assert_equal "direct", item.route
      assert_equal chat, @hub.scheduled_chat(item)
      refute @hub.online_option?(chat) unless item.network == "telegram"
    end
    @hub.disconnect
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(FixtureAPI.new))
    chat = @hub.inbox.visible.first
    refute @hub.online_option?(chat)
    refute @hub.schedules.any? { |row| @hub.scheduled_chat(row) }
    item = @hub.schedule_message(chat, "beeper", Time.now.to_i + 60)
    assert_equal "beeper/" + chat.account.name, item.route
    assert_equal chat, @hub.scheduled_chat(item)
  end

  def test_busy_before_dispatch_can_be_retried
    item = timed
    tasks = EltenAPI::Tasks
    original = tasks.method(:start)
    begin
      tasks.define_singleton_method(:start) { |**| raise EltenAPI::Tasks::Busy }
      tick
      assert_empty @sent
      assert_equal "waiting", @hub.schedules.first.state
    ensure
      tasks.define_singleton_method(:start, original)
    end
    tick
    tick
    assert_equal [[item.key, item.text]], @sent
  end

  def test_switching_profile_cancels_the_pending_online_check
    @hub.schedule_message(@chat, "original profile", nil)
    tick
    Session.token = nil
    @hub.check_session
    tick
    assert_raises(Failure) { @hub.schedules }
    assert_empty @sent
  end

  def test_recipient_beyond_first_page_is_checked_before_sending
    item = timed
    @hub.inbox.chats.delete(item.key)
    seen = []
    @client.define_singleton_method(:verify_schedule_target) { |chat, token| seen << chat.key }
    tick
    tick
    assert_equal [item.key], seen
    assert_equal [[item.key, item.text]], @sent
    assert_empty @hub.schedules
  end
end
