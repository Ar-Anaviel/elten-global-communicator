module EltenAPI
  module Controls
    class FormBindings
      def timer(form, interval, repeat:, &block)
        if interval.zero?
          form.frame = block
          update = form.timer
          form.timer = proc { update&.call; block.call }
        else
          form.timer = block
        end
      end

      def close = nil
    end
  end
end

module Communicator
  class TestControl
    attr_accessor :header

    def initialize(header)
      @header = header
      @events = {}
    end

    def on(event, &block)
      @events[event] = block
    end

    def trigger(event, *args)
      @events.fetch(event).call
    end

    def handles?(event) = @events.key?(event)

    def bind_context(&block)
      @menu = block
    end

    def options_menu
      menu = TestMenu.new
      @menu.call(menu)
      menu
    end
  end

  class TestMenu
    attr_reader :options, :shortcuts

    def initialize
      @options = {}
      @shortcuts = {}
    end

    def option(name, _arg = nil, shortcut = "", &block)
      @shortcuts[shortcut] = block unless shortcut.empty?
      @options[name] = block
    end

    def choose(pattern)
      @options.fetch(@options.keys.grep(pattern).first).call
    end
  end

  class ListBox < TestControl
    module Flags
      MultiSelection = 1
    end
    attr_reader :selected
    attr_accessor :index, :limit, :empty_label
    attr_reader :options, :keys
    def self.item_status(sound, speech, braille) = [sound, speech, braille]
    def set_item_state(index, status, value)
      @states ||= {}
      @states[[index, status]] = value
    end
    def item_state?(index, status) = @states.fetch([index, status], false)
    def request_select = trigger(:select)
    attr_reader :announced
    def focus(announce_header: true)
      (@announced ||= []) << [announce_header, @options[@index]]
    end

    def initialize(options, header:, keys: nil, index:, flags: 0, empty_label: nil, **)
      @empty_label = empty_label
      @selected = Array.new(options.size, false) if flags == Flags::MultiSelection
      super(header)
      @index, @keys, @options = index, keys && validate_keys(keys, options), options
    end

    def update_options(options, keys:)
      @index = keys.index(@keys[@index]) || [[@index, keys.size - 1].min, 0].max
      @keys, @options = validate_keys(keys, options), options
    end

    def validate_keys(keys, options)
      raise ArgumentError unless keys.size == options.size && !keys.include?(nil) && keys.uniq.size == keys.size
      keys
    end

    def multiselections = @selected.each_index.select { |index| @selected[index] }

    def select_multiselection_indices(indices)
      indices.each { |index| @selected[index] = true }
      trigger(:multiselection_changed) if @events.key?(:multiselection_changed)
    end
  end

  class Static < TestControl
    alias label header
    alias label= header=
  end

  class Button < TestControl
    alias label header
    alias label= header=
    def press
      @pressed = true
      trigger(:press)
    end

    def pressed?
      pressed = @pressed
      @pressed = false
      pressed
    end
  end

  class EditBox < TestControl
    module Flags
      MultiLine = 1
      ReadOnly = 2
    end

    attr_reader :text, :type
    attr_accessor :index, :check, :flags, :max_length

    def key_pressed?(key) = key == :key_enter
    def main_shortcut_pressed?(key, first:) = key == :enter && (!first || @first) && @keys == [@main_modifier]
    def keyboard_binding_pressed?(binding, first:)
      binding == [:enter, :shift_optional] && (!first || @first) && (@keys.empty? || @keys == [0x10])
    end
    def tips = []
    def editupdate
      return unless @first && !flags.anybits?(Flags::ReadOnly)
      if flags.anybits?(Flags::MultiLine) && @keys != [@main_modifier]
        einsert("\n")
      else
        trigger(:select, index)
      end
    end
    def play_sound(*) = nil
    def einsert(value) = @text = @text + value
    def text_len = @text.length
    def get_check(only) = only ? @text[[@index, @check].min...[@index, @check].max] : @text

    def enter(*keys, first: true, main_modifier: 0x11)
      @keys, @first, @main_modifier = keys, first, main_modifier
      editupdate
    end

    def initialize(header, text:, type:, max_length: -1, **)
      @type = @flags = type
      @max_length = max_length
      super(header)
      set_text(text)
    end

    def set_text(text)
      @index = @check = 0
      @text = text
      trigger(:change) if @events.key?(:change)
    end
  end

  class CheckBox < TestControl
    attr_accessor :checked
    alias label header

    def toggle
      self.checked = !checked
      trigger(:change) if @events.key?(:change)
    end

    def initialize(header, checked:)
      super(header)
      @checked = checked
    end
  end

  class Form
    class << self
      attr_accessor :steps
    end
    attr_accessor :cancel_button, :accept_button, :timer, :frame
    attr_reader :fields, :index

    def initialize(fields, **)
      @fields = fields
      @index = 0
    end

    def index=(field)
      @index = @fields.index(field)
    end

    def wait
      self.class.steps.shift.call(self) unless MenuSimulation.navigate(self)
      raise "Form did not resume" unless @resumed
    end

    def resume
      @resumed = true
    end

    # Elten calls the focused control first, then its accept button for
    # Enter on a list or checkbox. Button presses only trigger once.
    def enter
      field = @fields.fetch(@index)
      return field.press if field.is_a?(Button)
      field.trigger(:key_enter) if field.respond_to?(:handles?) && field.handles?(:key_enter)
      field.trigger(:select) if field.is_a?(ListBox) && field.handles?(:select)
      @accept_button&.press
    end

    def replace_fields(controls, fallback: :nearest)
      current = @fields[@index]
      @fields.replace(controls)
      @index = @fields.index { |field| field.equal?(current) } ||
        (fallback == :first ? 0 : [@index, @fields.length - 1].min)
    end

    def focus = nil
  end

  class View
    attr_accessor :confirmation

    def confirm(_prompt) = @confirmation
    def alert(_text) = nil
  end

  class ModuleSettings
    def alert(_text) = nil
  end

  class ThreadView
    def alert(_text) = nil
    def notify(text) = alert(text)
    def play_sound(_sound) = nil
  end
end

module EltenAPI::Controls
  class OpusRecordButton < Communicator::Button
    def initialize(label, _path, **)
      super(label)
    end

    def show = raise("Expected a recording fixture")
    def start_recording = raise("A test must never open the microphone")
  end
end

class Communicator::Hub
  alias recording_path_on_disk recording_path
  def recording_path
    return recording_path_on_disk if @host.respond_to?(:cache_path)
    "unused-test-voice.opus"
  end
end

class InboxUITest < Minitest::Test
  include Communicator

  def setup
    Session.token = "test-session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @view = View.new(@host)
    @screen = InboxView.new(@view, @host)
    MenuSimulation.pages = []
    Form.steps = []
    Communicator::FixtureClient.connect(@hub)
  end

  def test_inbox_is_only_chats_and_preserves_selection
    @view.confirmation = true
    Form.steps = [
      proc do |form|
        list = form.fields.first
        assert_equal 4, list.options.size
        assert list.options.all? { |label| label.match?(/\d\d:\d\d\z/) }
        refute_includes form.fields.map(&:header), "Moduły komunikatorów"
        assert_equal "Wróć do menu głównego", form.cancel_button.header
        list.index = 1
        list.trigger(:move)
        list.options_menu.shortcuts.fetch("w").call
      end,
      proc do |form|
        list = form.fields.first
        assert_equal 1, list.index
        refute_includes list.options[1], "Nieprzeczytane"
        refute list.options_menu.shortcuts.key?("w")
        list.options_menu.choose(/^Oznacz jako nieprzeczytaną/)
      end,
      proc do |form|
        assert_includes form.fields.first.options[1], "Oznaczona jako nieprzeczytana"
        form.cancel_button.press
      end
    ]
    @view.dispatch(:inbox)
    assert_empty Form.steps
  end

  def test_inbox_starts_at_top_but_keeps_focus_on_refresh_and_return_from_a_chat
    @hub.configure(NETWORKS.keys, true, true)
    tab = InboxWidget.new(@view, @host)
    context = Struct.new(:state, :current_control).new({}, nil)
    widget = context.current_control = tab.control(context)
    widget.index = 2
    widget.trigger(:move)
    selected = @hub.inbox.visible[1].key
    Form.steps = [
      proc do |form|
        list = form.fields.first
        assert_equal 0, list.index
        list.index = 1
        list.trigger(:move)
        @hub.inbox.pin(list.keys.last, true)
        form.timer.call
        assert_equal 2, list.index
        assert_equal selected, list.keys[list.index]
        list.trigger(:select)
      end,
      proc { |form| form.cancel_button.press },
      proc do |form|
        list = form.fields.first
        assert_equal selected, list.keys[list.index]
        form.cancel_button.press
      end,
      proc do |form|
        assert_equal 0, form.fields.first.index
        assert_equal @hub.inbox.visible.first.key, @hub.inbox.selection
        form.cancel_button.press
      end
    ]
    @screen.run
    @screen.run
    assert_empty Form.steps
    previous = widget.keys[widget.index]
    tab.control(context)
    assert_equal previous, widget.keys[widget.index]
  end

  def test_inbox_open_and_reply_link_only_the_initial_history_to_their_trace
    refresh = proc do |form|
      assert_nil Diagnostics.current
      form.index = form.fields.first
      form.fields.first.options_menu.shortcuts.fetch("r").call
      assert_nil Diagnostics.current
      form.cancel_button.press
    end
    Form.steps = [
      proc { |form| form.fields.first.trigger(:select) }, refresh,
      proc { |form| form.fields.first.options_menu.options.fetch("Otwórz rozmowę").call }, refresh,
      proc { |form| form.fields.first.options_menu.shortcuts.fetch("o").call }, refresh,
      proc { |form| form.cancel_button.press }
    ]
    @screen.run
    assert_empty Form.steps
    lines = @hub.diagnostics.report.lines.reverse
    traces = proc { |pattern| lines.grep(pattern).map { |line| line[/ trace=([a-f0-9]{8}-\d+) /, 1] } }
    opened = traces.call(/result=start action=(?:open|reply) surface=inbox /)
    refreshed = traces.call(/result=start action=refresh surface=messages /)
    assert_equal 3, opened.size
    assert_equal 3, refreshed.size
    assert_equal 6, (opened + refreshed).compact.uniq.size
    assert_equal opened, traces.call(/result=start action=message_history surface=messages trigger=open /)
    assert_equal refreshed, traces.call(/result=start action=message_history surface=messages trigger=refresh /)
    assert_equal opened.zip(refreshed).flatten, traces.call(/point=history_page /)
  end

  def test_right_opens_the_selected_chat_once_and_returns_to_it
    plain = false
    @screen.define_singleton_method(:keyboard_binding_pressed?) { |binding, first:| plain && first && binding == [:right] }
    key = @hub.inbox.visible.fetch(1).key
    Form.steps = [
      proc do |form|
        list = form.fields.first
        list.index = 1
        list.trigger(:move)
        list.trigger(:key_right)
        refute form.instance_variable_get(:@resumed)
        plain = true
        list.trigger(:key_right)
      end,
      proc do |form|
        assert_instance_of Composer, form.fields[1]
        assert_equal key, @hub.inbox.selection
        form.cancel_button.press
      end,
      proc do |form|
        list = form.fields.first
        assert_equal key, list.keys.fetch(list.index)
        form.cancel_button.press
      end
    ]
    @screen.run
    assert_empty Form.steps
  end

  def test_reply_opens_editor_and_history_time_is_last
    Form.steps = [
      proc do |form|
        menu = form.fields.first.options_menu
        assert_same menu.options.fetch("Odpowiedz"), menu.shortcuts.fetch("o")
        menu.shortcuts.fetch("o").call
      end,
      proc do |form|
        history = form.fields.first
        assert_equal 1, form.index
        assert_match(/Ola.*siedemnastej.*\r\n\r\n\d\d:\d\d\z/, history.options.last)
        refute_includes history.options_menu.options.keys, "Odczytaj całą wiadomość"
        assert_includes history.options_menu.options.keys, "Informacje o wiadomości"
        refute history.options_menu.options.keys.any? { |title| title.start_with?("Oznacz") }
        form.index = history
        history.trigger(:select)
        @hub.tick
        assert_equal 0, @hub.inbox.chats.fetch(history_key).unread
        form.fields[1].set_text("unfinished")
        form.cancel_button.press
        assert_same history, form.fields.first
        form.cancel_button.press
      end,
      proc do |form|
        assert_includes form.fields.first.options.first, "Szkic"
        form.cancel_button.press
      end
    ]
    @view.dispatch(:inbox)
    assert_equal "unfinished", @hub.drafts.fetch(history_key)
  end

  def history_key
    @hub.inbox.visible.first.key
  end

  def test_confirm_or_cancel_hiding_only_the_target
    chat = @hub.inbox.visible.first
    other = @hub.inbox.visible.find { |item| item.title == chat.title && item.key != chat.key }
    @hub.save_draft(chat.key, "draft")
    @hub.save_draft(other.key, "other")
    command = ChatCommand.new(:remove, chat, @hub.generation)
    @view.confirmation = false
    refute @view.chat_action(command)
    assert_equal 4, @hub.inbox.visible.size
    @view.confirmation = true
    assert @view.chat_action(command)
    @hub.refresh
    assert @hub.inbox.hidden?(chat.key)
    assert_equal "draft", @hub.drafts[chat.key]
    assert_equal "other", @hub.drafts[other.key]
    assert_equal 3, @hub.inbox.visible.size
    refute @hub.inbox.hidden?(other.key)
  end

  def test_hiding_last_chat_keeps_hidden_conversations_accessible
    @hub.inbox.visible.each { |chat| @hub.remove(chat) }
    assert_equal [:hidden_chats], @screen.entries.keys
    assert_equal [:new_chat, :filter, :search, :refresh, :hidden_chats], @screen.actions.keys
  end

  def test_stale_action_cannot_hide_a_chat_after_reconnection
    command = ChatCommand.new(:remove, @hub.inbox.visible.first, @hub.generation)
    @hub.disconnect
    Communicator::FixtureClient.connect(@hub)
    @view.confirmation = true
    assert_raises(Failure) { @view.chat_action(command) }
    assert_equal 4, @hub.inbox.visible.size
  end

  def test_widget_menu_and_inbox_menu_use_same_chat_commands
    @hub.configure(NETWORKS.keys, true, true)
    context = Struct.new(:state, :current_control).new({}, nil)
    widget = InboxWidget.new(@view, @host).control(context)
    widget_menu = widget.options_menu
    menu = TestMenu.new
    @screen.context_menu(menu, history_key) {}
    assert_equal menu.options.keys, widget_menu.options.keys - ["Otwórz skrzynkę odbiorczą", "Otwórz Elten Global Communicator"]
    assert_equal ["o", "w", "h", "W", "n", "F", "f", "r"], menu.shortcuts.keys
    assert_equal menu.shortcuts.keys, widget_menu.shortcuts.keys
    assert_includes menu.options.keys, "Ukryj rozmowę w EGK"
  end

  def test_hide_shortcut_available_in_both_lists
    @view.confirmation = true
    chat = @hub.inbox.visible.first
    @hub.save_draft(chat.key, "Szkic")
    Form.steps = [
      proc do |form|
        list = form.fields.first
        assert list.options_menu.shortcuts.key?("h")
        list.trigger(:select)
      end,
      proc do |form|
        menu = form.fields.first.options_menu
        assert_includes menu.options.keys, "Ukryj rozmowę w EGK"
        assert menu.shortcuts.key?("h")
        form.cancel_button.press
      end,
      proc { |form| form.cancel_button.press }
    ]
    @screen.run
    assert_empty Form.steps
    assert @hub.inbox.chats.key?(chat.key)
    assert_equal "Szkic", @hub.drafts[chat.key]
  end

  def test_hide_shortcut_and_help_follow_the_keyboard_scheme
    previous = Thread.current[:egk_keyboard_scheme]
    @hub.disconnect
    @hub.configure(["messenger"], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(FixtureAPI.new))
    chat = @hub.inbox.visible.first
    { windows: "CTRL", macos: "COMMAND" }.each do |profile, modifier|
      Thread.current[:egk_keyboard_scheme] = profile
      Form.steps = [proc do |form|
        list = form.fields.first
        menu = list.options_menu
        assert_same menu.options.fetch("Ukryj rozmowę w EGK"), menu.shortcuts.fetch("h")
        assert_includes list.instance_variable_get(:@tips).join(" "), "#{modifier}+H "
        menu.shortcuts.fetch("h").call
      end]
      assert_equal ChatCommand.new(:remove, chat, @hub.generation), @screen.send(:choose)
      @view.dispatch(:shortcuts)
      assert_includes MenuSimulation.pages.last.last, "#{modifier}+H "
      assert_includes MenuSimulation.pages.last.last, "Ukryte rozmowy"
    end
  ensure
    Thread.current[:egk_keyboard_scheme] = previous
  end

  def test_older_row_in_inbox_follows_previous_page_even_after_a_new_arrival
    inbox = @hub.inbox
    chats = inbox.visible
    inbox.replace(Snapshot.new(chats[1, 2], [], true))
    @hub.define_singleton_method(:refresh) { inbox.replace(Snapshot.new(chats, [], false)) }
    Form.steps = [
      proc do |form|
        list = form.fields.first
        assert_equal "Pokaż starsze", list.options.last
        refute_includes form.fields.map(&:header), "Pokaż starsze"
        list.index = list.keys.size - 1
        list.trigger(:select)
      end,
      proc do |form|
        list = form.fields.first
        assert_equal 80, inbox.limit
        refute_includes list.keys, :more
        assert_equal chats.last.key, list.keys.fetch(list.index)
        form.cancel_button.press
      end
    ]
    @screen.run
    assert_empty Form.steps
  end

  def test_failure_does_not_consume_a_page_or_mark_a_partial_inbox
    inbox = @hub.inbox
    inbox.replace(Snapshot.new(inbox.visible, [], true))
    @hub.define_singleton_method(:refresh) { raise Failure.new(:timeout) }
    @view.define_singleton_method(:confirm) { |_| raise "unexpected confirmation" }
    [:more, :read_all].each do |action|
      @view.dispatch(action)
      assert_equal 40, inbox.limit
      assert_equal :more, @screen.entries.keys.last
    end
  end

  def test_whole_inbox_shortcut_confirms_before_reading_beyond_search_and_filter
    inbox = @hub.inbox
    inbox.filter = "telegram"
    inbox.search = "Ola"
    questions, results = [], []
    @view.define_singleton_method(:confirm) { |question| questions << question; questions.size == 2 }
    @view.define_singleton_method(:alert) { |message| results << message }
    read_all = proc do |form|
      list = form.fields.first
      assert_equal 1, list.keys.size
      assert list.options_menu.shortcuts.key?("w")
      list.options_menu.shortcuts.fetch("W").call
    end
    Form.steps = [read_all, read_all, proc { |form| form.cancel_button.press }]
    @screen.run
    assert_equal 2, questions.size
    assert_includes questions.first, "Liczba rozmów. 2"
    assert_includes questions.first, "poza bieżącym filtrem"
    assert_equal 1, results.size
    assert_includes results.first, "przeczytane. 2"
    assert inbox.chats.values.all? { |chat| chat.unread.zero? }
    assert_equal "telegram", inbox.filter
    assert_equal "Ola", inbox.search
  end

  def test_whole_inbox_fetches_largest_page_before_prompt_and_preserves_hidden_chats
    inbox = @hub.inbox
    chats = inbox.visible
    inbox.hide(chats[0].key, true)
    inbox.replace(Snapshot.new([chats.first], [], true))
    @hub.define_singleton_method(:refresh) do
      inbox.replace(Snapshot.new(chats, [["messenger", :service]], true))
    end
    recorded, questions = [], []
    @view.define_singleton_method(:confirm) { |question| questions << [inbox.limit, question]; true }
    @hub.define_singleton_method(:mark_read) { |chat, id| recorded << [chat.key, id] }
    @view.dispatch(:read_all)
    assert_equal Inbox::MAX_LIMIT, questions.first.first
    assert_equal [[chats[1].key, chats[1].preview]], recorded
    prompt = questions.first.last
    assert_includes prompt, "Ukryte rozmowy"
    assert_includes prompt, "Limit to 200"
    assert_includes prompt, "Nie wszystkie konta"
    assert inbox.truncated?
    refute inbox.more?
    refute_includes @screen.entries.keys, :more
  end

  def test_whole_inbox_never_chases_newer_messages_or_missing_boundaries
    inbox = @hub.inbox
    first, second = inbox.visible
    second = second.with(preview: nil)
    inbox.replace(Snapshot.new([first, second], [], false))
    @view.define_singleton_method(:confirm) do |_|
      inbox.replace(Snapshot.new([first.with(preview: "new"), second], [], false))
      true
    end
    @hub.define_singleton_method(:history) { |*| raise "fetched history after confirmation" }
    @hub.define_singleton_method(:mark_read) { |*| raise "stale or absent message ID" }
    results = []
    @view.define_singleton_method(:alert) { |message| results << message }
    @view.dispatch(:read_all)
    assert_includes results.last, "bez potwierdzenia. 2"
  end

  def test_whole_inbox_reports_partial_failure_and_remaining_unread_counts
    inbox = @hub.inbox
    sent, results = [], []
    @view.confirmation = true
    @view.define_singleton_method(:alert) { |message| results << message }
    @hub.define_singleton_method(:mark_read) do |chat, id|
      sent << [chat.key, id]
      raise Failure.new(:unavailable) if sent.size == 1
      inbox.set_unread(chat.key, 1)
    end
    @view.dispatch(:read_all)
    assert_equal inbox.visible.first(2).map { |chat| [chat.key, chat.preview] }, sent
    assert_includes results.first, "przeczytane. 0"
    assert_includes results.first, "bez potwierdzenia. 2"
  end

  def test_whole_inbox_stops_on_cancel_and_session_change
    sent = []
    @view.confirmation = true
    @hub.define_singleton_method(:mark_read) do |chat, _|
      sent << chat.key
      raise Failure.new(:interrupted)
    end
    @view.dispatch(:read_all)
    assert_equal 1, sent.size
    hub = @hub
    @view.define_singleton_method(:confirm) { |_| hub.disconnect; Communicator::FixtureClient.connect(hub); true }
    @view.dispatch(:read_all)
    assert_equal 1, sent.size
  end

  def test_telegram_permission_errors_distinguish_voice_documents_and_polls
    assert_includes @view.error_text(:td_voice_denied), "prywatności odbiorcy"
    assert_includes @view.error_text(:td_document_denied), "plików"
    assert_includes @view.error_text(:td_poll_denied), "ankiet"
  end

  def test_reply_shortcut_is_unavailable_for_readonly_conversations
    chat = @hub.inbox.chats.fetch(history_key).with(readonly: true)
    @hub.inbox.replace(Snapshot.new([chat], [], false))
    menu = TestMenu.new
    @screen.context_menu(menu, chat.key) {}
    refute menu.shortcuts.key?("o")
    refute menu.options.key?("Odpowiedz")
    assert menu.shortcuts.key?("f")
  end

  def test_widget_filter_shortcut_returns_to_first_match_and_escape_preserves_focus
    @hub.configure(NETWORKS.keys, true, true)
    tab = InboxWidget.new(@view, @host)
    context = Struct.new(:state, :current_control).new({}, nil)
    list = context.current_control = tab.control(context)
    view = @view
    @host.define_singleton_method(:open) { |intent| view.run(intent) }
    list.index = 2
    list.trigger(:move)
    Form.steps = [proc { |form| form.cancel_button.press }]
    list.options_menu.shortcuts.fetch("F").call
    assert_equal 2, tab.control(context).index
    assert_nil @hub.inbox.filter
    Form.steps = [proc do |form|
      options = form.fields.first
      options.index = options.options.index("Messenger")
      options.trigger(:select)
    end]
    list.options_menu.shortcuts.fetch("F").call
    assert_same list, tab.control(context)
    assert_equal 0, list.index
    assert_equal "Rozmowy. Messenger", list.header
    assert_equal ["messenger"], list.keys.map(&:first).uniq
  end

  def test_call_settings_expand_only_for_enabled_direct_calls_and_save
    @hub.disconnect
    @hub.configure([], false, [])
    @view.define_singleton_method(:dispatch) { |_action| nil }
    EltenAPI::UI.calls_muted = true
    Form.steps = [proc do |form|
      category = form.fields.first
      assert_includes category.header, "Wyciszono połączenia"
      preview = form.fields.find { |field| field.header.start_with?("Treść powiadomień") }
      assert_equal 0, preview.index
      preview.index = 1
      EltenAPI::UI.calls_muted = false
      form.timer.call
      refute_includes category.header, "Wyciszono"
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      form.fields[1].toggle
      find = proc { |prefix| form.fields.find { |field| field.header.start_with?(prefix) } }
      calls = find.call("Włącz powiadomienia")
      assert_nil find.call("Typy powiadomień")
      calls.toggle
      types = find.call("Typy powiadomień")
      assert_equal "Wiadomości prywatne", types.options.first
      assert_equal "Dźwięk. Wiadomości prywatne", form.fields[form.fields.index(types) + 1].header
      assert_nil find.call("Podawaj nadawcę")
      assert_instance_of CheckBox, calls
      assert_nil find.call("Dzwonek.")
      types.index = types.keys.index("ring")
      types.trigger(:move)
      window = find.call("Przywracaj okno")
      assert_equal "Jak w Eltenie", window.options[window.index]
      window.index = window.options.index("Tak")
      groups = find.call("Połączenia grupowe")
      assert_equal "Jak w Eltenie", groups.options[groups.index]
      groups.index = groups.options.index("Tylko powiadomienie")
      ring = find.call("Dzwonek.")
      ring.index = ring.options.index("Bez dźwięku")
      calls.toggle
      assert_nil find.call("Przywracaj okno")
      assert_nil find.call("Połączenia grupowe")
      assert_nil find.call("Dzwonek.")
      calls.toggle
      assert_same window, find.call("Przywracaj okno")
      assert_same groups, find.call("Połączenia grupowe")
      assert_same ring, find.call("Dzwonek.")
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    saved = Hub.new(@host)
    assert saved.restore_window?("whatsapp")
    assert_equal "notification", saved.group_calls["whatsapp"]
    assert_empty saved.previews
    assert_nil saved.sounds.ringtone("whatsapp")
    assert_equal "ringing", saved.sounds.ringtone("messenger")
  ensure
    EltenAPI::UI.calls_muted = false
  end

  def test_telegram_has_no_typing_switch_on_either_route
    @hub.disconnect
    @hub.configure([], false, [])
    @view.define_singleton_method(:dispatch) { |_action| nil }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Telegram")
      category.trigger(:move)
      form.fields[1].toggle
      route = form.fields[2]
      find = proc { form.fields.find { |field| field.header.start_with?("Informuj rozmówców w Telegramie") } }
      assert_nil find.call
      route.index = 1
      route.trigger(:move)
      assert_nil find.call
      route.index = 0
      route.trigger(:move)
      assert_nil find.call
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    saved = Hub.new(@host)
    refute @host.state.key?("telegram_typing")
    refute_includes saved.notifying, "telegram"
  end

  def test_per_module_settings_survive_reopening
    @hub.disconnect
    @hub.configure([], false, [])
    refute @hub.visible?
    actions = []
    @view.define_singleton_method(:dispatch) { |action| actions << action }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      form.enter
      assert_equal 1, form.index
      real = form.fields[1]
      assert_equal "Włącz WhatsApp", real.label
      refute real.checked
      real.toggle
      assert_equal "Sparuj WhatsApp numerem telefonu", form.fields[3].header
      alerts = form.fields[4]
      alerts.toggle
      unread = form.fields.find { |field| field.header == "Wyświetlane rozmowy" }
      unread.index = 1
      category.index = category.options.index("Messenger")
      category.trigger(:move)
      refute form.fields[1].checked
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      assert_same real, form.fields[1]
      assert real.checked
      assert form.fields[4].checked
      assert_equal 1, unread.index
      form.fields[-3].press
    end, proc do |form|
      assert_equal 2, form.fields.first.index
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    assert_equal [:pair_whatsapp], actions
    assert_equal ["whatsapp"], @hub.configured
    assert_equal ["whatsapp"], @hub.notifying
    assert_equal ["whatsapp"], @hub.inbox.unread_networks
    assert_includes @hub.inbox.enabled, "whatsapp"
    @hub.disconnect
    assert_equal ["whatsapp"], @hub.inbox.enabled
    reloaded = Hub.new(@host)
    assert_equal ["whatsapp"], reloaded.configured
    assert_equal ["whatsapp"], reloaded.notifying
    assert_equal ["whatsapp"], reloaded.inbox.unread_networks
  end

  def test_module_filter_does_not_change_other_networks
    @hub.save_draft(history_key, "kept")
    @hub.configure(NETWORKS.keys, false, [], unread_only: ["telegram"])
    assert_equal %w[telegram whatsapp messenger], @hub.inbox.visible.map { |c| c.account.network }
    @hub.configure(NETWORKS.keys, false, [], unread_only: [])
    assert_equal 4, @hub.inbox.visible.size
    assert_equal "kept", @hub.drafts[history_key]
  end

  def test_hidden_chat_does_not_notify_or_change_mute_on_server
    @hub.disconnect
    api = FixtureAPI.new
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    chat = @hub.inbox.visible.first
    menu = TestMenu.new
    @screen.context_menu(menu, chat.key) { |key| @view.dispatch(key) }
    refute menu.options.keys.any? { |label| label.include?("Usuń") }
    assert_equal ["Wycisz rozmowę w Beeperze"], menu.options.keys.grep(/^Wycisz/)
    @view.confirmation = true
    @view.chat_action(ChatCommand.new(:remove, chat, @hub.generation))
    assert @hub.inbox.hidden?(chat.key)
    api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"]["id"] = "m2"
    @hub.refresh
    assert_empty @host.notices
    assert_empty @hub.inbox.visible
    assert_equal [:hidden_chats, :more], @screen.entries.keys
    @hub.inbox.hide(chat.key, false)
    assert_equal [chat.key], @hub.inbox.visible.map(&:key)
    assert_empty api.requests.filter_map(&:last)
    @hub.disconnect
    refute @hub.inbox.hidden?(chat.key)
  end

  def test_real_mark_unread_validates_provider_and_id
    @hub.disconnect
    api = FixtureAPI.new
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(api))
    chat = @hub.inbox.visible.first
    api.data["POST chats/%21r%2F1%3Ahost/unread"] = api.chat
    @hub.mark_unread(chat)
    assert_equal ["chats/%21r%2F1%3Ahost/unread", {}], api.requests.last
    refute @hub.inbox.chats.fetch(chat.key).reminder
    api.data["POST chats/%21r%2F1%3Ahost/unread"] = api.chat.merge("id" => "other")
    assert_raises(Failure) { @hub.mark_unread(chat) }
    api.data["accounts"].first["bridge"]["provider"] = "cloud"
    assert_raises(Failure) { @hub.mark_unread(chat) }
    assert_equal 2, api.requests.filter_map(&:last).size
  end
end
