class ComposerEmojiTest < Minitest::Test
  include Communicator

  class Menu
    attr_reader :options, :shortcuts, :groups

    def initialize
      @options = {}
      @shortcuts = {}
      @groups = {}
    end

    def submenu(label)
      yield @groups[label] = Menu.new
    end

    def option(label, value = nil, shortcut = "", &action)
      @options[label] = proc { action.call(value) }
      @shortcuts[shortcut] = label unless shortcut.empty?
    end
  end

  class Editor < Communicator::Composer
    attr_reader :calls, :alerts, :index

    def initialize(text, position, check = position, limit: -1, readonly: false)
      type = readonly ? Communicator::EditBox::Flags::ReadOnly : Communicator::EditBox::Flags::MultiLine
      super("Wiadomość", type: type, text: text.dup, max_length: limit)
      @index, @check, @max_length, @flags = position, check, limit, type
      @calls = []
      @alerts = []
    end

    def alert(message) = @alerts << message
    def text_len = @text.length
    def range = [@index, @check].min...[@index, @check].max

    def get_check(only)
      only ? @text[range] : @text
    end

    def einsert(value)
      @calls << value
      target = range
      @text[target] = value
      @check = @index = target.begin + value.length
    end
  end

  class DraftEditor < Communicator::Composer
    attr_accessor :index, :check

    def content = @restored || @text.delete("\r").sub(/\n+\z/, "")
    def text = content.gsub("\n", "\r\n")
    def text_len = content.length

    def text_replace!(from, to, value, exclusive)
      @restored = content.dup
      @restored[Range.new(from, to, exclusive)] = value
    end
  end

  def menu_for(editor)
    menu = Menu.new
    menu.submenu("Edycja") { |items| items.option("Wklej", nil, "v") {} }
    editor.instance_variable_get(:@menu).call(menu)
    menu
  end

  def insert(editor, label)
    menu_for(editor).groups.fetch("Wstaw emoji").options.fetch(label).call
  end

  def test_menu_has_names_and_preserves_edit_shortcuts
    editor = Editor.new("Mój szkic", 2)
    menu = menu_for(editor)
    assert_equal ["Edycja", "Wstaw emoji"], menu.groups.keys
    assert_equal({ "v" => "Wklej" }, menu.groups["Edycja"].shortcuts)
    assert_empty menu.groups["Wstaw emoji"].shortcuts
    assert menu.groups["Wstaw emoji"].options.keys.all? { |label| label.match?(/\p{L}/) }
    assert_empty editor.calls
    assert_equal "Mój szkic", editor.text
    assert_equal 2, editor.index
    assert_equal ["Edycja"], menu_for(Editor.new("Test", 0, readonly: true)).groups.keys
    assert_same editor.send(:emoji_names), editor.send(:emoji_names)
  end

  def test_restore_trailing_lines_and_place_caret_after_the_last_one
    ["\n", "\r\n\r\n", "Żółć👍\n\n", "Żółć\r\nDrugi\r\n"].each do |draft|
      editor = DraftEditor.new("Wiadomość", type: EditBox::Flags::MultiLine, text: draft.freeze)
      assert_equal draft.delete("\r").gsub("\n", "\r\n"), editor.text
      assert_equal draft.delete("\r").length, editor.index
      assert_equal editor.index, editor.check
    end
  end

  def test_only_successful_send_discards_previous_undo_and_redo
    old_session = Session.token
    Session.token = "sample"
    host = Host.new
    hub = host.hub = Hub.new(host)
    Communicator::FixtureClient.connect(hub)
    chat = hub.inbox.visible.first
    original_send = hub.method(:send_text)
    reject = true
    hub.define_singleton_method(:send_text) do |*args, **kwargs|
      raise Communicator::Failure.new(:unavailable) if reject
      original_send.call(*args, **kwargs)
    end
    Form.steps = [proc do |form|
      editor = form.fields[1]
      editor.set_text("Wyślij")
      editor.instance_variable_set(:@undo, [[2, 0, "usunięte"]])
      editor.instance_variable_set(:@redo, [[1, 0, "cofnięte"]])
      editor.instance_variable_set(:@check, 3)
      editor.enter(0x11)
      assert_equal "Wyślij", editor.text
      assert_equal [[2, 0, "usunięte"]], editor.instance_variable_get(:@undo)
      assert_equal [[1, 0, "cofnięte"]], editor.instance_variable_get(:@redo)
      assert_equal 3, editor.instance_variable_get(:@check)
      reject = false
      editor.enter(0x11)
      assert_empty editor.text
      assert_empty editor.instance_variable_get(:@undo)
      assert_empty editor.instance_variable_get(:@redo)
      assert_equal 0, editor.instance_variable_get(:@check)
      form.cancel_button.press
    end]
    ThreadView.new(hub, View.new(host), chat).run
  ensure
    Session.token = old_session
    Form.steps = []
  end

  def test_insertion_uses_native_cursor_and_advance
    editor = Editor.new("Żółć\n A", 5)
    insert(editor, "Czerwone serce")
    insert(editor, "Kciuk w górę")
    assert_equal ["❤️", "👍"], editor.calls
    assert_equal "Żółć\n❤️👍 A", editor.text
    assert_equal 8, editor.index
    assert_empty editor.alerts
  end

  def test_preflight_protects_selection_and_accepts_exact_fit
    editor = Editor.new("ABCD", 2, 1, limit: 4)
    insert(editor, "Czerwone serce")
    assert_equal "ABCD", editor.text
    assert_empty editor.calls
    assert_equal 1, editor.alerts.size
    insert(editor, "Uśmiech")
    assert_equal "A🙂CD", editor.text
    assert_equal ["🙂"], editor.calls
    insert(editor, "Uśmiech")
    assert_equal "A🙂CD", editor.text
    assert_equal 2, editor.alerts.size
  end

  def test_insertion_keeps_reply_and_does_not_send_on_menu_selection
    old_session = Session.token
    Session.token = "sample"
    host = Host.new
    hub = host.hub = Hub.new(host)
    Communicator::FixtureClient.connect(hub)
    chat = hub.inbox.visible.find { |entry| entry.account.network == "whatsapp" }
    hub.save_draft(chat.key, "Żółć")
    Form.steps = [proc do |form|
      list, editor = form.fields
      list.index = 0
      list.options_menu.choose(/^Odpowiedz$/)
      count = list.options.length
      insert(editor, "Kciuk w górę")
      assert_equal "Żółć👍", editor.text
      assert_equal count, list.options.length
      assert_match(/Odpowiadasz/, list.options.first)
      editor.enter(0x10)
      assert_equal "Żółć👍\n", editor.text
      editor.einsert("Tak")
      editor.enter(0x11)
      assert_empty editor.text
      form.cancel_button.press
    end]
    ThreadView.new(hub, View.new(host), chat).run
    sent = hub.history(chat).items.last
    assert_equal "2", sent.reply_to
    assert_equal "Żółć👍\nTak", sent.text
  ensure
    Session.token = old_session
    Form.steps = []
  end
end
