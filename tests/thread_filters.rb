class ThreadFiltersTest < Minitest::Test
  include Communicator

  class Screen < Communicator::ThreadView
    attr_reader :choices, :notice
    attr_accessor :answers

    def alert(text) = @notice = text

    def choose_index(options, header:, **)
      (@choices ||= []) << [header, options]
      answer = @answers.shift
      answer.respond_to?(:call) ? answer.call : answer
    end
  end

  def setup
    Session.token = "sample"
    host = Host.new(newest_first: false)
    @hub = host.hub = Hub.new(host)
    Communicator::FixtureClient.connect(@hub)
    @chat = @hub.inbox.visible.find { |item| item.account.network == "whatsapp" }
    @screen = Screen.new(@hub, View.new(host), @chat)
    base = @hub.history(@chat).items.first
    stamp = Time.local(2026, 1, 2, 10, 30)
    @items = [
      base.with(id: "a", text: "Stary https://example.org/a", time: Time.local(2025, 1, 2, 9, 0)),
      base.with(id: "b", text: "", time: stamp, voice_seconds: 0, attachment: true),
      base.with(id: "c", sender: "Ja", text: "Dokument", time: stamp + 60, attachment: true),
      base.with(id: "d", sender: "Ja", text: "Zobacz (WWW.example.org)", time: stamp + 120),
      base.with(id: "e", mine: true, sender: "", text: "a@www.example.org", time: stamp + 180, unread: false)
    ]
    page = Page.new(@items, nil)
    @hub.define_singleton_method(:history) { |*| page }
    %i[send_text voice visit_message].each do |method|
      @hub.define_singleton_method(method) { |*, **| raise "Unexpected #{method}" }
    end
  end

  def open_thread
    Form.steps = [proc do |form|
      @list, editor = form.fields
      yield editor
      form.cancel_button.press
    end]
    @screen.run
    assert_empty Form.steps
  end

  def filter(*answers)
    @screen.answers = answers
    @list.options_menu.choose(/^Znajdź według/)
    assert_empty @screen.answers
    @screen.choices.last.last
  end

  def test_sender_labels_are_not_identities
    open_thread do
      matches = filter(0, 1, 0)
      header, names = @screen.choices[-2]
      assert_match(/Kilka osób/, header)
      assert_equal ["Moje wiadomości", "Nazwa „Ja”", "Nazwa „Marta”"], names
      assert_equal 2, matches.length
      assert_equal 3, @list.index
      assert_equal 1, filter(0, 0, 0).size
      assert_equal 4, @list.index
    end
  end

  def test_loaded_days_include_year_and_preserve_draft_reply_and_return
    open_thread do |editor|
      editor.set_text("Szkic")
      @list.options_menu.choose(/^Odpowiedz$/)
      matches = filter(1, 1, 0)
      assert_equal ["02.01.2026", "02.01.2025"], @screen.choices[-2].last
      assert_match(/02\.01\.2025, 09:00\z/, matches.fetch(0))
      assert_equal 0, @list.index
      assert_equal "Szkic", editor.text
      assert_match(/Odpowiadasz/, @list.options.last)
      @list.options_menu.choose(/^Wróć do poprzedniego/)
      assert_equal 4, @list.index
    end
    assert_equal "Szkic", @hub.drafts[@chat.key]
  end

  def test_links_voice_and_attachments_do_not_download_or_open_content
    open_thread do
      links = filter(2, 1)
      assert_equal 2, links.size
      assert_match(/WWW\.example/, links.first)
      assert_equal 0, @list.index
      assert_match(/Wiadomość głosowa/, filter(3, 0).fetch(0))
      assert_equal 1, @list.index
      assert_equal 1, filter(4, 0).size
      assert_equal 2, @list.index
    end
  end

  def test_cancel_empty_and_deleted_target
    @items.delete_at(1)
    open_thread do
      filter(-1)
      filter(0, -1)
      filter(1, 0, -1)
      filter(3)
      assert_match(/Nie znaleziono/, @screen.notice)
      assert_equal 3, @list.index
      filter(2, proc do
        @screen.send(:update_history, Page.new(@items.drop(1), nil))
        1
      end)
      assert_equal 2, @list.index
      assert_match(/a@www/, @list.options[@list.index])
    end
  end
end
