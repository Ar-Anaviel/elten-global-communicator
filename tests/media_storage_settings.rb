class MediaStorageSettingsTest < Minitest::Test
  include Communicator

  class Cache
    attr_reader :reads, :clears
    attr_accessor :bytes, :complete

    def initialize
      @reads = @clears = 0
      @bytes = 125_500_000
      @complete = true
    end

    def size
      @reads += 1
      @bytes
    end

    def clear
      @clears += 1
      @bytes = @complete ? 0 : 3500
      @complete
    end
  end

  def setup
    Session.token = "sample-session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.diagnostics.level = "DEBUG"
    cache = @cache = Cache.new
    @hub.define_singleton_method(:media_cache) { cache }
    @screen = ModuleSettings.new(@host, View.new(@host))
    notices = @notices = []
    prompts = @prompts = []
    answers = @answers = []
    @screen.define_singleton_method(:alert) { |message| notices << message }
    @screen.define_singleton_method(:confirm) { |prompt| prompts << prompt; answers.shift }
  end

  def teardown
    Form.steps = []
    Session.token = "sample-session"
  end

  def open_page
    Form.steps = [proc do |form|
      assert_equal 0, @cache.reads
      category = form.fields.first
      category.index = category.options.index("Przechowywanie multimediów")
      category.trigger(:move)
      form.enter
      assert_equal 1, form.index
      yield form, *form.fields[1...-3]
    end]
    @screen.run
    assert_empty Form.steps
  end

  def test_defaults_apply_and_cancel_are_preserved_across_restarts
    open_page do |form, limit, days, usage, clear|
      assert_equal "Maksymalne miejsce na multimedia", limit.header
      assert_equal "2 GB", limit.options[limit.index]
      assert_equal "7 dni", days.options[days.index]
      assert_equal "Zajęte miejsce", usage.header
      assert_equal EditBox::Flags::ReadOnly, usage.flags
      assert_equal "125,5 MB", usage.text
      assert_equal "Wyczyść pamięć podręczną", clear.header
      limit.index = limit.options.index("500 MB")
      limit.trigger(:move)
      days.index = days.options.index("1 dzień")
      days.trigger(:move)
      @cache.bytes = 900
      form.fields[-3].press
      assert_equal "mniej niż 1 kB", usage.text
      assert_equal({ "limit_bytes" => 500_000_000, "days" => 1 }, @hub.media_storage)
      days.index = days.options.index("30 dni")
      @answers << true
      form.cancel_button.press
    end
    assert_equal 1, @prompts.size
    assert_equal 0, @cache.clears
    @hub.configure([], false, false, newest_first: true)
    assert_equal @hub.media_storage, @host.state.fetch("media_storage")
    assert_equal @hub.media_storage, Hub.new(@host).media_storage
    report = @hub.diagnostics.report
    assert_includes report, "section=media_storage"
    assert_includes report, "setting=media_limit"
    assert_includes report, "setting=media_days"
    assert_includes report, "setting=media_storage"
  end

  def test_disabled_storage_and_zero_usage
    @cache.bytes = 0
    open_page do |form, limit, _, usage|
      assert_equal "0 kB", usage.text
      limit.index = limit.options.index("Nie przechowuj")
      form.accept_button.press
    end
    assert_equal 0, Hub.new(@host).media_storage.fetch("limit_bytes")
  end

  def test_invalid_or_obsolete_values_fall_back_per_field
    defaults = { "limit_bytes" => 2_000_000_000, "days" => 7 }
    [nil, [], 0, { "limit_bytes" => -1, "days" => 3.0 }, { "limit_bytes" => "0", "days" => 0 }].each do |raw|
      assert_equal defaults, MediaStorageSettings.settings(raw)
    end
    @host.state = { "media_storage" => { "limit_bytes" => 20_000_000_000, "days" => -1 } }
    assert_equal defaults.merge("limit_bytes" => 20_000_000_000), Hub.new(@host).media_storage
    assert_equal defaults.merge("days" => 90), MediaStorageSettings.settings("limit_bytes" => nil, "days" => 90)
  end

  def test_clear_requires_confirmation_preserves_unsaved_fields_and_reflects_partial_failure
    @answers.concat([false, true, true])
    open_page do |form, limit, _, usage, clear|
      limit.index = limit.options.index("5 GB")
      form.index = clear
      form.enter
      assert_includes @prompts.last, "Wiadomości w komunikatorach i pliki zapisane samodzielnie pozostaną bez zmian."
      assert_equal 0, @cache.clears
      assert_equal "125,5 MB", usage.text
      @cache.complete = false
      clear.press
      assert_equal "3,5 kB", usage.text
      assert_includes @notices.last, "Nie udało się usunąć wszystkich"
      @cache.complete = true
      clear.press
      assert_equal "0 kB", usage.text
      assert_equal "Wyczyszczono pamięć podręczną.", @notices.last
      assert_equal 2, @cache.clears
      assert_same clear, form.fields[form.index]
      assert_equal "5 GB", limit.options[limit.index]
      assert_equal 2_000_000_000, @hub.media_storage["limit_bytes"]
      form.accept_button.press
    end
    assert_equal 5_000_000_000, Hub.new(@host).media_storage["limit_bytes"]
    assert_includes @hub.diagnostics.report, "reason=media_clear"
  end

  def test_changing_user_during_confirmation_aborts_the_operation
    @screen.define_singleton_method(:confirm) { |_| Session.token = "other-session"; true }
    open_page { |_, _, _, _, clear| clear.press }
    assert_equal 0, @cache.clears
    assert_includes @notices.last, "Sesja uległa zmianie"
  end

  def test_errors_are_reported_without_disclosing_paths
    def @cache.size = raise(IOError, "private-file")
    def @cache.clear = raise(IOError, "private-file")
    @answers << true
    open_page do |form, _, _, usage, clear|
      assert_includes usage.text, "Nie udało się obliczyć"
      clear.press
      assert_includes @notices.last, "Nie udało się wyczyścić"
      form.cancel_button.press
    end
    refute_includes @hub.diagnostics.report, "private-file"
  end

  def test_usage_updates_while_page_is_visible_and_pending_work_closes_on_navigation
    tasks = EltenAPI::Tasks
    original = tasks.method(:start)
    handle = Struct.new(:result, :closed) do
      def done? = !result.nil?
      def take = Struct.new(:value, :error).new(result, nil)
      def close = self.closed = true
    end
    jobs = []
    tasks.define_singleton_method(:start) { |**| jobs << handle.new; jobs.last }
    open_page do |form, _, _, usage|
      assert_equal "Obliczanie…", usage.text
      form.index = usage
      jobs.last.result = 1_500_000_000
      form.timer.call
      assert_equal "1,5 GB", usage.text
      assert_same usage, form.fields[form.index]
      assert jobs.last.closed
      category = form.fields.first
      form.index = category
      ["Ogólne", "Przechowywanie multimediów", "Ogólne"].each do |label|
        category.index = category.options.index(label)
        category.trigger(:move)
      end
      assert_equal 2, jobs.size
      assert jobs.last.closed
      jobs.last.result = 5000
      form.timer.call
      refute_includes form.fields, usage
      assert_equal "Obliczanie…", usage.text
      form.cancel_button.press
    end
  ensure
    tasks.define_singleton_method(:start, original)
  end
end
