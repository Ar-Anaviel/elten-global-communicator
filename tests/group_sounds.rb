class GroupSoundsTest < Minitest::Test
  include Communicator

  def setup
    @host = Host.new
    @previous_session = Session.token
    Session.token = "session1"
  end

  def teardown
    Session.token = @previous_session
    EltenAPI::UI.muted = false
    Form.steps = []
  end

  def test_inheritance_and_explicit_silence_on_every_network
    NETWORKS.each_key do |network|
      key = "#{network}_group"
      settings = { network => "feed_update" }
      assert_equal "feed_update", Sounds.new(@host, settings).notification(network, group: true)
      [false, :inherit, "https://example.org/a.ogg", "../a.wav", "unknown"].each do |bad|
        sounds = Sounds.new(@host, settings.merge(key => bad))
        refute sounds.choices.key?(key)
        assert_equal "feed_update", sounds.notification(network, group: true)
      end
      sounds = Sounds.new(@host, settings.merge(key => nil))
      assert_nil sounds.notification(network, group: true)
      assert_equal "feed_update", sounds.notification(network)
      assert_nil Sounds.new(@host, { network => nil }).notification(network, group: true)
      sounds = Sounds.new(@host, { network => nil, key => "new" })
      assert_equal "new", sounds.notification(network, group: true)
      assert_nil sounds.notification(network)
      assert_nil sounds.notification(key)
      EltenAPI::UI.muted = true
      assert_nil sounds.notification(network, group: true)
      EltenAPI::UI.muted = false
    end
  end

  def test_restore_inheritance_and_preview_unsaved_private_choice
    sounds = Sounds.new(@host, { "telegram_group" => nil, "messenger_group" => "feed_mention" })
    editor = SoundsTest::Settings.new(@host, sounds)
    direct, = editor.for_kind("telegram", "private")
    group, _, preview = editor.for_kind("telegram", "group")
    assert_equal "Bez dźwięku", group.options[group.index]
    direct.index = direct.options.index("Nowe zdarzenie")
    preview.press
    assert_empty editor.played
    refute group.handles?(:select)
    group.index = group.options.index("Tak jak w rozmowach prywatnych")
    assert_empty editor.played
    preview.press
    assert_equal ["new"], editor.played
    saved = editor.save
    refute saved.key?("telegram_group")
    assert_equal "feed_mention", saved["messenger_group"]
    assert_equal "new", Sounds.new(@host, saved).notification("telegram", group: true)
  end

  def test_group_file_is_local_and_saved_separately
    editor = SoundsTest::Settings.new(@host, Sounds.new(@host, { "whatsapp" => nil }))
    group, pick, preview = editor.for_kind("whatsapp", "group")
    group.index = group.options.index("Własny plik")
    assert_nil editor.save
    assert_match(/WhatsApp.*dla grup/, editor.alerts.last)
    bytes = "OggS".b.freeze
    token = "custom-#{Digest::SHA256.hexdigest(bytes)}.ogg"
    writes = []
    editor.files.define_singleton_method(:pick) { bytes }
    editor.files.define_singleton_method(:store) { |network, data| writes << [network, data]; token }
    pick.press
    assert_empty writes
    assert_empty editor.played
    saved = JSON.parse(JSON.generate(editor.save))
    assert_nil saved.fetch("whatsapp")
    assert_equal token, saved["whatsapp_group"]
    assert_equal [["whatsapp", bytes]], writes
    assert_equal saved, editor.values
    sounds = Sounds.new(@host, saved)
    approved = "approved.ogg"
    [editor.files, sounds.instance_variable_get(:@files)].each do |files|
      files.define_singleton_method(:path) { |network, id| approved if network == "whatsapp" && id == token }
    end
    preview.press
    assert_equal [approved], editor.played
    assert_equal approved, sounds.notification("whatsapp", group: true)
    approved = nil
    assert_nil sounds.notification("whatsapp", group: true)
  end

  def test_hub_routes_group_sound_without_affecting_private_notifications
    hub = @host.hub = Hub.new(@host)
    api = FixtureAPI.new
    row = api.data["chats?accountIDs=id&limit=40"]["items"].first
    row["type"] = "group"
    hub.configure(["messenger"], false, true, sounds: { "messenger" => nil, "messenger_group" => "new" }, routes: { "messenger" => "beeper" })
    hub.connect(Beeper.new(api))
    row["preview"]["id"] = "second"
    hub.refresh
    assert_equal "new", @host.notices.last.options[:sound]
    row["type"] = "single"
    row["preview"]["id"] = "third"
    hub.refresh
    assert_equal 2, @host.notices.size
    assert_nil @host.notices.last.options[:sound]
    hub.configure(["messenger"], false, true)
    assert_equal "new", Hub.new(@host).sounds.notification("messenger", group: true)
  ensure
    hub.disconnect
  end
end
