module MenuSimulation
  class << self
    attr_accessor :steps, :screens, :pages
  end

  def self.navigate(form)
    list = form.fields.first
    return false unless list.header.match?(/\A(Elten Global Communicator|Historia zmian|O aplikacji\. Elten Global Communicator|Połączenie z Beeper Desktop)/)
    raise "Unexpected menu" if steps.empty?
    raise "Invalid focus" unless list.index.between?(0, list.options.size - 1)
    screens << [list.header, list.options, list.index]
    next_item = steps.shift
    if next_item.respond_to?(:call)
      next_item.call(form)
    elsif next_item == :escape
      form.cancel_button.press
    else
      list.index = list.options.index(next_item) || raise("Missing item #{next_item}")
      list.trigger(:select)
    end
    true
  end

  def display_text(text, header:, **)
    MenuSimulation.pages << [header, text]
  end
end

[Communicator::View, Communicator::ThreadView, Communicator::ModuleSettings, Communicator::About, Communicator::ReleaseHistory].each do |screen|
  screen.include(MenuSimulation)
end

class NavigationTest < Minitest::Test
  include Communicator

  def setup
    Session.token = "sample-session"
    @host = Host.new
    def @host.version = Communicator::VERSION
    def @host.author = "Ar-Anaviel"
    def @host.elten_api_version = "3.0.5"
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    Form.steps = []
    MenuSimulation.screens = []
    MenuSimulation.pages = []
    MenuSimulation.steps = []
  end

  def run_menu(*steps)
    MenuSimulation.steps = steps
    @view.run(nil)
    assert_empty MenuSimulation.steps
    assert_empty Form.steps
  end

  def test_main_menu_and_back_from_inbox
    Communicator::FixtureClient.connect(@hub)
    chat = @hub.inbox.visible[1]
    @hub.save_draft(chat.key, "TESTDRAFT")
    Form.steps = [
      proc do |form|
        list = form.fields.first
        assert_equal "Skrzynka odbiorcza", list.header
        assert_includes @view.chat_name(chat), chat.title
        @hub.refresh
        form.timer.call
        assert_includes list.options.join, chat.title
        list.index = 1
        list.trigger(:move)
        form.cancel_button.press
      end,
      proc do |form|
        category = form.fields.first
        assert_equal ["Ogólne", "Telegram", "WhatsApp", "Messenger", "Połączenia", "Urządzenia audio", "Transkrypcja", "Przechowywanie multimediów", "Diagnostyka połączenia", "Ustawienia dla programistów"], category.options
        category.index = category.options.index("Transkrypcja")
        category.trigger(:move)
        assert_equal "Lokalne rozpoznawanie mowy", form.fields[1].header
        assert_equal 0, form.fields[1].index
        assert_equal "Base", form.fields[2].options[form.fields[2].index]
        refute form.fields[4].checked
        assert form.fields[5].checked
        category.index = category.options.index("Diagnostyka połączenia")
        category.trigger(:move)
        assert_equal 7, form.fields[1...-3].size
        assert form.fields.any? { |field| field.header.include?("TDLib") }
        assert form.fields.any? { |field| field.header.include?("Messengera") }
        category.index = category.options.index("Ustawienia dla programistów")
        category.trigger(:move)
        assert_equal 2, form.fields[1...-3].size
        assert_match(/Zapisz źródła modułów/, form.fields[1].header)
        assert_match(/Pobierz .*źródła/, form.fields[2].header)
        form.cancel_button.press
      end,
      proc do |form|
        assert_equal 0, form.fields.first.index
        assert_equal @hub.inbox.visible.first.key, @hub.inbox.selection
        assert_includes form.fields.first.options[1], "Szkic"
        form.cancel_button.press
      end
    ]
    run_menu("Skrzynka odbiorcza", "Ustawienia",
      "Skrzynka odbiorcza", :escape)
    assert_equal ["Skrzynka odbiorcza", "Filtruj rozmowy", "Połączenia", "Zaplanowane wiadomości", "Ustawienia", "O aplikacji", "Historia zmian"], MenuSimulation.screens.first[1]
    assert_equal 4, MenuSimulation.screens[2][2]
    assert_equal "TESTDRAFT", @hub.drafts[chat.key]
  end

  def test_main_menu_filter_distinguishes_all_from_cancel
    Communicator::FixtureClient.connect(@hub)
    Form.steps = [
      proc do |form|
        list = form.fields.first
        list.index = list.options.index("Messenger")
        list.trigger(:select)
      end,
      proc do |form|
        list = form.fields.first
        assert_equal 0, list.index
        assert_includes list.header, "Messenger"
        assert_equal ["messenger"], list.keys.map(&:first).uniq
        form.cancel_button.press
      end
    ]
    run_menu("Filtruj rozmowy", :escape)
    Form.steps = [proc { |form| form.cancel_button.press }]
    run_menu("Filtruj rozmowy", :escape)
    assert_equal "messenger", @hub.inbox.filter
    Form.steps = [
      proc do |form|
        form.fields.first.index = 0
        form.fields.first.trigger(:select)
      end,
      proc do |form|
        assert_equal 4, form.fields.first.options.size
        form.cancel_button.press
      end
    ]
    run_menu("Filtruj rozmowy", :escape)
    assert_nil @hub.inbox.filter
    assert_empty Form.steps
  end

  def test_main_menu_keeps_the_selected_action_when_a_connection_appears_or_disappears
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    run_menu(proc do |form|
      list = form.fields.first
      assert_equal "Wróć do Eltena", form.cancel_button.label
      refute_includes list.keys, :filtered_inbox
      list.index = list.keys.index(:settings)
      @hub.connect(Beeper.new(FixtureAPI.new))
      form.timer.call
      assert_includes list.header, "Połączono"
      assert_includes list.keys, :filtered_inbox
      assert_equal :settings, list.keys.fetch(list.index)
      assert_nil list.announced
      list.index = list.keys.index(:filtered_inbox)
      @hub.disconnect
      form.timer.call
      refute_includes list.header, "Połączono"
      refute_includes list.keys, :filtered_inbox
      list.trigger(:select)
      assert_equal 1, list.announced.size
      form.cancel_button.press
    end)
  end

  def test_enter_on_each_settings_category_moves_once_then_submits_fields_without_nested_lists
    @hub.configure(NETWORKS.keys, false, true)
    Form.steps = [proc do |form|
      category = form.fields.first
      category.options.each_index do |i|
        form.index = category
        category.index = i
        category.trigger(:move)
        form.enter
        assert_equal 1, form.index
        form.fields.grep(ListBox).drop(1).each { |field| refute field.handles?(:select) }
      end
      form.index = category
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      form.enter
      types = form.fields.find { |field| field.header == "Typy powiadomień" }
      form.index = types
      form.enter
    end]
    ModuleSettings.new(@host, @view).run
    assert_empty Form.steps
  end

  def test_about_pages_and_focus_without_connection
    run_menu("O aplikacji", "Opis i autorstwo", "Odpowiedzialność i prywatność",
      "Biblioteki i usługi", "Licencje", "Dokumentacja i warunki usług", :escape, :escape)
    assert_equal 5, MenuSimulation.pages.length
    intro, privacy, services, licenses, sources = MenuSimulation.pages.map(&:last)
    assert_includes intro, @host.version
    assert_includes intro, @host.author
    assert_includes privacy, "na własną odpowiedzialność"
    assert_includes privacy, "autorka nie odpowiada"
    assert_match(/Meta może .*zablokować konto/, privacy)
    assert_includes services, @host.elten_api_version
    assert_includes services, "Beeper Desktop"
    assert_includes licenses, "GPL-3.0-only"
    assert_includes licenses, "licenses/egk-source.zip"
    assert_includes licenses, "AGPL 3.0"
    assert_includes licenses, "GNU General Public License"
    assert_includes sources, "https://rubygems.org/gems/json"
    assert_equal 4, MenuSimulation.screens.last[2]
    refute @hub.ready?
    assert_empty @host.state
  end

  def restart_app
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
  end

  def test_general_language_can_override_elten_and_survives_reload
    registration = InboxWidgetTest::Extension.new
    @host.define_singleton_method(:registration) { registration }
    Form.steps = [proc do |form|
      language = form.fields.find { |field| field.header == "Język aplikacji EGK" }
      assert_equal ["Zgodny z językiem Eltena", "English", "Polski"], language.options
      assert_equal 0, language.index
      language.index = 1
      form.fields[-3].press
    end, proc do |form|
      assert_equal "General", form.fields.first.options.first
      assert_equal 1, form.fields.find { |field| field.header == "EGK language" }.index
      form.cancel_button.press
    end]
    ModuleSettings.new(@host, @view).run
    assert_empty Form.steps
    assert_equal "en", @host.state.fetch("interface_language")
    restart_app
    run_menu(:escape)
    assert_includes MenuSimulation.screens.last[1], "Change log"
    assert_equal "pl-PL", Configuration.language
    Form.steps = [proc do |form|
      form.fields.find { |field| field.header == "EGK language" }.index = 2
      form.accept_button.press
    end]
    ModuleSettings.new(@host, @view).run
    assert_equal "pl", @host.state.fetch("interface_language")
    assert_equal 2, registration.refreshes
    restart_app
    assert_equal "Nowe funkcje", @hub.release_history.releases.fetch("0.6.52").first
    @host.state = { "interface_language" => "unknown" }
    restart_app
    assert_equal "auto", @hub.interface_language
  ensure
    Language.select("auto")
  end

  def test_history_is_available_on_fresh_install_and_returns_to_selected_version
    run_menu("Historia zmian", "0.6.33", :escape, :escape)
    assert_equal 1, MenuSimulation.pages.size
    assert_includes MenuSimulation.pages.first.first, "0.6.33"
    assert_includes MenuSimulation.pages.first.last, "odczytu"
    releases = MenuSimulation.screens[1][1]
    assert_equal VERSION, releases.first
    assert_equal releases.index("0.6.33"), MenuSimulation.screens[2][2]
    assert_equal "Historia zmian", MenuSimulation.screens.last[1][MenuSimulation.screens.last[2]]
    assert_equal({ "version" => VERSION }, @host.history_marker)
    assert_empty @host.state
  end

  def test_upgrade_from_settings_without_a_marker_shows_only_current_notes_once
    @host.state = { "enabled" => ["whatsapp"] }
    restart_app
    run_menu(:escape)
    run_menu(:escape)
    restart_app
    run_menu(:escape)
    assert_equal 1, MenuSimulation.pages.size
    title, notes = MenuSimulation.pages.first
    assert_equal "Historia zmian", title
    assert_includes notes, VERSION
    refute_includes notes, "0.6.34"
    assert_equal({ "enabled" => ["whatsapp"] }, @host.state)
  end

  def test_skip_versions_without_interrupting_a_direct_open_or_marking_a_downgrade
    @host.history_marker = { "version" => "0.6.32" }
    @view.define_singleton_method(:dispatch) { |intent| intent }
    assert_equal :calls, @view.run(:calls)
    assert_empty MenuSimulation.pages
    assert_equal "0.6.32", @host.history_marker["version"]
    run_menu(:escape)
    body = MenuSimulation.pages.fetch(0).last
    assert_match(/0\.6\.35.*0\.6\.34.*0\.6\.33/m, body)
    refute_includes body, "0.6.32"
    @host.history_marker = { "version" => "0.10.0" }
    restart_app
    run_menu(:escape)
    assert_equal 1, MenuSimulation.pages.size
    assert_equal "0.10.0", @host.history_marker["version"]
  end

  def test_upgrade_from_four_part_telegram_hotfix_skips_already_installed_changes
    @host.history_marker = { "version" => "0.6.34.1" }
    run_menu(:escape)
    body = MenuSimulation.pages.fetch(0).last
    assert_includes body, VERSION
    refute_includes body, "0.6.34.1"
    assert_equal VERSION, @host.history_marker["version"]
  end

  def change_message_order(current, selected, cancel: false)
    Form.steps = [proc do |form|
      field = form.fields.find { |control| control.header == "Kolejność wiadomości w rozmowie" }
      assert_equal ["Najnowsze na górze", "Najstarsze na górze"], field.options
      assert_equal current, field.index
      field.index = selected
      assert_equal current.zero?, @hub.newest_first?
      cancel ? form.cancel_button.press : form.accept_button.press
    end]
    settings = ModuleSettings.new(@host, @view)
    def settings.confirm(*) = true
    settings.run
  end

  def test_message_order_defaults_to_newest_first_and_only_confirmed_changes_persist
    assert @hub.newest_first?
    change_message_order(0, 1)
    refute @hub.newest_first?
    @hub.configure([], false, false, show_changes: false)
    restart_app
    refute @hub.newest_first?
    change_message_order(1, 0, cancel: true)
    refute @hub.newest_first?
    refute @host.state.fetch("newest_first")
    change_message_order(1, 0)
    restart_app
    assert @hub.newest_first?
    assert @host.state.fetch("newest_first")
    @host.state["newest_first"] = "false"
    restart_app
    assert @hub.newest_first?
  end

  def test_default_order_keeps_navigation_on_the_right_message
    check_thread_order(%w[latest middle oldest])
  end

  def test_oldest_first_keeps_navigation_on_the_right_message
    change_message_order(0, 1)
    restart_app
    check_thread_order(%w[oldest middle latest])
  end

  def check_thread_order(expected)
    Communicator::FixtureClient.connect(@hub)
    NETWORKS.each_key do |network|
      chat = @hub.inbox.visible.find { |item| item.account.network == network }
      first = @hub.history(chat).items.first
      messages = %w[oldest middle latest].map.with_index do |id, index|
        first.with(id: id, text: id, time: first.time + index, unread: index.positive?)
      end
      @hub.thread_source(chat.key).define_singleton_method(:history) { |*| Page.new(messages, nil) }
      screen = ThreadActionsTest::Screen.new(@hub, @view, chat)
      Form.steps = [proc do |form|
        list = form.fields.first
        assert_equal expected, list.keys, network
        assert_equal "latest", list.keys.fetch(list.index), network
        expected.each_with_index do |id, index|
          list.index = index
          list.trigger(:move)
          assert_equal id, screen.send(:selected_message).id, network
        end
        list.options_menu.shortcuts.fetch("u").call
        assert_equal "middle", list.keys.fetch(list.index), network
        list.options_menu.choose(/^Przejdź do najnowszej/)
        assert_equal "latest", list.keys.fetch(list.index), network
        form.cancel_button.press
      end]
      screen.run
      assert_empty Form.steps
    end
  end

  def test_general_settings_disable_automatic_history_but_keep_the_menu
    Form.steps = [proc do |form|
      option = form.fields.find { |field| field.header == "Pokazuj historię zmian po aktualizacji" }
      assert_instance_of CheckBox, option
      assert option.checked
      option.toggle
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    refute @host.state.fetch("show_changes")
    @host.history_marker = { "version" => "0.6.33" }
    restart_app
    run_menu("Historia zmian", VERSION, :escape, :escape)
    assert_equal 1, MenuSimulation.pages.size
    assert_equal VERSION, @host.history_marker["version"]
    refute @hub.show_changes?
  end

  def test_retired_media_consent_is_ignored_and_dropped_on_save_without_a_prompt
    @hub.configure([], false, false, voice_autoplay: "without_transcription",
      newest_first: true, previews: [], wa_typing: true)
    original = @host.state
    [true, false].each do |legacy|
      @host.state = { "full_media_text" => legacy }
      restart_app
      refute @hub.legacy_settings?
      stored = @host.state = original.merge("full_media_text" => legacy, "telegram_autoplay" => legacy).freeze
      restart_app
      assert_same stored, @host.state
      refute_respond_to @hub, :full_media_text?
      refute_respond_to @hub, :telegram_autoplay
      assert_equal "without_transcription", @hub.effective_voice_autoplay
      screen = ModuleSettings.new(@host, @view)
      prompts = []
      screen.define_singleton_method(:confirm) { |text| prompts << text; true }
      Form.steps = [proc do |form|
        headers = form.fields.map(&:header)
        assert_empty headers.grep(/Przekazuj pełną treść|rozpoznającym multimedia/)
        autoplay = headers.index { |text| text.start_with?("Automatycznie pobieraj") }
        assert_equal "Treść powiadomień ze wszystkich komunikatorów", headers.fetch(autoplay + 1)
        form.fields.fetch(headers.index("Pokazuj historię zmian po aktualizacji")).toggle
        form.accept_button.press
      end]
      screen.run
      assert_empty prompts
      assert_equal original.merge("show_changes" => false), @host.state
      refute_match(/full_media_text|reason=full_text|point=settings_confirm/, @hub.diagnostics.report)
    end
    assert_empty DiagnosticTrace.fields(setting: :full_media_text, reason: :full_text)
  end

  def test_bad_history_file_cannot_block_the_main_menu
    @host.history_marker = ["broken"]
    run_menu(:escape)
    assert_empty MenuSimulation.pages
    assert_equal VERSION, @host.history_marker["version"]
    restart_app
    def @host.write_json(*) = raise(IOError)
    @host.history_marker = { "version" => "0.6.34" }
    notices = []
    @hub.release_history.define_singleton_method(:alert) { |text| notices << text }
    run_menu(:escape)
    run_menu(:escape)
    assert_equal 1, notices.size
    assert_equal 1, MenuSimulation.pages.size
    assert_equal "0.6.34", @host.history_marker["version"]
  end

  def test_connection_warning_precedes_authorisation_and_names_only_relevant_services
    prompts = []
    @hub.configure(["telegram"], false, true, routes: { "telegram" => "direct" })
    login = TelegramLogin.new(@hub)
    login.define_singleton_method(:confirm) { |text| prompts << text; false }
    login.run
    assert_match(/TDLib.*na własną odpowiedzialność/, prompts.fetch(0))
    assert_match(/Telegram API.*pisaniu i odczycie/, prompts.first)
    assert_includes prompts.first, "https://my.telegram.org"
    refute_includes prompts.first, "Meta"
    @view.define_singleton_method(:choose_index) { |*, **| 1 }
    @view.define_singleton_method(:confirm) { |text| prompts << text; false }
    %w[telegram messenger].each do |network|
      @hub.configure([network], false, true, routes: { network => "beeper" })
      @view.send(:connect)
    end
    assert_equal 3, prompts.size
    refute_includes prompts[1], "Meta"
    assert_match(/Meta może .*zablokować konto/, prompts[2])
    prompts.drop(1).each { |text| assert_match(/na własną odpowiedzialność.*wszystkich kont/, text) }
    refute @hub.ready?
  end

  def test_empty_inbox_only_offers_settings
    Form.steps = [
      proc do |form|
        refute @hub.ready?
        assert_includes form.fields.first.options.first, "ustawienia"
        assert_equal [:settings], form.fields.first.keys
        form.cancel_button.press
      end
    ]
    run_menu("Skrzynka odbiorcza", :escape)
    assert_empty @host.state
  end

  def test_settings_offer_configuration_before_login
    Form.steps = [
      proc { |form| connection(form, /Połącz wybrane komunikatory/).press },
      proc do |form|
        assert_equal 1, form.fields.first.index
        assert_match(/Telegram/, form.fields[1].header)
        form.cancel_button.press
      end
    ]
    run_menu("Ustawienia", :escape)
    refute @hub.ready?
    assert_empty @host.state
  end

  def connection(form, pattern = /Sparuj WhatsApp/)
    list = form.fields.first
    list.index = list.options.index("Połączenia")
    list.trigger(:move)
    form.fields.find { |field| field.header.match?(pattern) }
  end

  def test_route_changes_inline_without_opening_a_second_list
    Form.steps = [
      proc do |form|
        assert_instance_of CheckBox, form.fields[1]
        assert_instance_of CheckBox, form.fields[2]
        category = form.fields.first
        category.index = 1
        category.trigger(:move)
        form.enter
        toggle = form.fields[form.index]
        assert_instance_of CheckBox, toggle
        assert_equal "Włącz Telegram", toggle.label
        assert_equal [toggle], form.fields[1...-3]
        toggle.toggle
        assert_same toggle, form.fields[form.index]
        assert_equal "Połącz Telegram przez TDLib", form.fields[3].header
        choice = form.fields[2]
        form.index = choice
        refute choice.handles?(:select)
        assert_equal 0, choice.index
        choice.index = 1
        choice.trigger(:move)
        assert_equal 1, choice.index
        assert_same choice, form.fields[form.index]
        assert_equal "Połącz Telegram przez Beeper Desktop", form.fields[3].header
        choice.index = 0
        choice.trigger(:move)
        toggle.toggle
        form.cancel_button.press
      end
    ]
    run_menu("Ustawienia", :escape)
    assert_empty @host.state
  end

end
