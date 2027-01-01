module EltenAPI::KeyboardScheme
  def self.current = Thread.current[:egk_keyboard_scheme] || :windows

  def self.modifier_name
    current == :macos ? "COMMAND" : "CTRL"
  end
end

class InboxToolsTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "local-tools"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    Communicator::FixtureClient.connect(@hub)
    @inbox = @hub.inbox
    @all = @inbox.visible
    MenuSimulation.pages = []
    Form.steps = []
  end

  def test_pin_and_unpin_visible_only
    @inbox.filter = "telegram"
    chats = @inbox.visible
    assert_equal 2, chats.size
    @inbox.selection = chats.last.key
    [:pin, :unpin].each do |op|
      Form.steps << proc do |form|
        list = form.fields.first
        assert_equal chats.map(&:key), list.keys
        assert_equal 1, list.index
        list.selected.fill(true)
        form.fields[op == :pin ? 1 : 2].press
      end
      @view.dispatch(:organise)
      assert_equal (op == :pin ? chats : []), @all.select { |c| @inbox.pinned?(c.key) }
    end
  end

  def test_pin_tracks_keys_after_reordering_and_cancels
    first, second = @all
    Form.steps << proc do |form|
      list = form.fields.first
      assert_equal ["Przypnij zaznaczone w Eltenie", "Odepnij zaznaczone w Eltenie", "Moje listy rozmów na czas sesji"],
        form.fields[1...-1].map(&:label)
      form.fields[1].press
      list.selected[0] = list.selected[1] = true
      @inbox.replace(Snapshot.new([first.with(time: Time.now - 7200), *@all.drop(1)], [], false))
      form.fields[1].press
    end
    @view.dispatch(:organise)
    assert_equal [first, second], @all.select { |chat| @inbox.pinned?(chat.key) }
    refute @inbox.visible.any?(&:muted)
    [false, true].each do |apply|
      Form.steps << proc do |form|
        form.fields.first.selected.fill(true)
        apply ? form.fields[2].press : form.cancel_button.press
      end
      @view.dispatch(:organise)
      assert_equal !apply, @inbox.pinned?(first.key)
      assert_equal !apply, @inbox.pinned?(second.key)
    end
  end

  def test_target_change_cancels_whole_selection_but_other_changes_are_allowed
    [1, 2].each do |changed|
      @inbox.replace(Snapshot.new(@all, [], false))
      Form.steps << proc do |form|
        selected = form.fields.first.selected
        selected[0] = selected[1] = true
        chats = @all.dup
        chats[changed] = chats[changed].with(title: "Nowa nazwa")
        @inbox.replace(Snapshot.new(chats, [], false))
        form.fields[1].press
      end
      @view.dispatch(:organise)
      assert_equal changed == 2, @inbox.pinned?(@all.first.key)
      assert_equal changed == 2, @inbox.pinned?(@all[1].key)
    end
  end

  def test_multiple_accounts_with_same_name_and_id_in_other_network
    first = @all.first
    extra = first.with(account: first.account.with(id: "z-account-private"))
    third = @all[1].with(account: @all[1].account.with(id: extra.account.id))
    @inbox.replace(Snapshot.new([first, extra, third], [], false))
    Form.steps << proc do |form|
      list = form.fields.first
      assert_equal ["Telegram, konto numer 1", "Telegram, konto numer 2"], list.options.last(2)
      refute_includes list.options.join, extra.account.id
      list.index = list.options.length - 1
      list.trigger(:select)
    end
    @view.dispatch(:filter)
    assert_equal [extra], @inbox.visible
    @inbox.search = "nieobecna"
    assert_empty @inbox.visible
    @view.dispatch(:clear_search)
    assert_equal [extra], @inbox.visible
    @inbox.enable(["whatsapp"])
    assert_nil @inbox.filter
  end

  def test_context_help_is_optional_and_available
    menu = TestMenu.new
    screen = InboxView.new(@view, @host)
    screen.context_menu(menu, @all.first.key) { |command| @view.dispatch(command) }
    assert menu.options.keys.any? { |title| title.start_with?("Zaznacz kilka") }
    menu.choose(/Skróty klawiaturowe/)
    assert_equal "Skróty klawiaturowe", MenuSimulation.pages.last.first
  end

  def test_help_uses_active_keyboard_profile_instead_of_operating_system
    previous = Thread.current[:egk_keyboard_scheme]
    @hub.define_singleton_method(:whatsapp_recovery) { "empty" }
    host = Data.define(:version, :author, :elten_api_version).new(Communicator::VERSION, "Test", "3.0.5")
    about = About.new(host)
    { windows: "CTRL", macos: "COMMAND" }.each do |profile, key|
      Thread.current[:egk_keyboard_scheme] = profile
      @view.dispatch(:shortcuts)
      help = MenuSimulation.pages.last.last
      %w[W E K Shift+K Enter I Shift+M].each { |suffix| assert_includes help, "#{key}+#{suffix} " }
      refute_includes help, "#{key}+L "
      assert_includes help, Communicator.voice_shortcuts
      assert_includes help, Communicator.add_file_tip
      assert_includes Communicator.add_file_tip, "#{key}+N"
      assert_includes help, "#{key}+Shift+T"
      option = profile == :macos ? "Option" : "Alt"
      assert_includes help, "#{option}+Shift+T"
      assert_includes help, "#{option}+Shift+N"
      assert_includes Communicator.voice_shortcuts, "#{key} ze strzałkami"

      intro = about.sections.fetch("Opis i autorstwo").join(" ")
      assert_includes intro, "#{key}+Shift+K"
      assert_includes intro, "rozmów głosowych w WhatsAppie, Messengerze i Telegramie"
      @view.dispatch(:wa_history_help)
      history = MenuSimulation.pages.last.last
      assert_includes history, "#{key}+N"
      refute_match(profile == :macos ? /ctrl\b/i : /command\b/i, [help, intro, history].join(" "))
    end
  ensure
    Thread.current[:egk_keyboard_scheme] = previous
  end
end
