require "tmpdir"
require_relative "../src/lib/communicator/sound_file"

class SoundFileTest < Minitest::Test
  class Host
    attr_reader :played
    attr_accessor :fail_play, :fail_write

    def initialize(root)
      @root = root
      @played = []
    end

    def data_path(name) = File.join(@root, name)
    def sound_pool = self

    def write_binary(name, bytes)
      return false if fail_write
      File.binwrite(data_path(name), bytes)
    end

    def play(sound)
      raise "Playback failed" if fail_play
      @played << sound
    end
  end

  class Picker < Communicator::SoundFile
    Tree = Struct.new(:selected, :header, :closed) do
      def close_preview = self.closed = true
    end

    Audio = Struct.new(:opened, :length, :closed, :volume) do
      def opened? = opened
      def close = self.closed = true
    end

    attr_reader :alerts, :sounds, :file_tree
    attr_accessor :seconds, :opened

    def initialize(host)
      super
      @file_tree = Tree.new(nil, "Audio", false)
      @sounds = []
      @alerts = []
      @seconds = 1.25
      @opened = true
    end

    def alert(message) = @alerts << message
    def preview_volume = 0.25

    def open_sound(bytes)
      raise "Decoder failed" if bytes == "OggSerror"
      @sounds << Audio.new(opened, seconds, false, nil)
      @sounds.last
    end
  end

  def run
    Dir.mktmpdir("egk-audio-") do |directory|
      @directory = directory
      super
    end
  end

  def setup
    @host = Host.new(@directory)
    @picker = Picker.new(@host)
    @source = @host.data_path("Żółć i śnieg.OGG")
    @bytes = "OggS\xFF\x00\x02".b.freeze
    File.binwrite(@source, @bytes)
    @picker.file_tree.selected = @source
  end

  def teardown
    @host.played.each(&:close)
  end

  def pick(&action)
    Communicator::Form.steps = [action]
    @picker.pick
  end

  def test_selection_only_validates_and_does_not_play_or_store
    selected = pick { |form| form.accept_button.press }
    assert_equal @bytes, selected
    assert selected.frozen?
    assert_equal Encoding::BINARY, selected.encoding
    assert @picker.file_tree.closed
    assert @picker.sounds.first.closed
    assert_empty @host.played
    assert_empty @picker.alerts
    assert_equal [File.basename(@source)], Dir.children(@directory)
  end

  def test_sound_failures_are_distinguishable_without_logging_source_or_token
    hub = Struct.new(:diagnostics).new(Communicator::Diagnostics.new)
    @host.define_singleton_method(:hub) { hub }
    @picker.seconds = 12
    assert_nil pick { |form| form.accept_button.press; form.cancel_button.press }
    @picker.seconds = 1
    token = @picker.store("whatsapp", @bytes)
    @picker.store("whatsapp", @bytes)
    File.binwrite(@host.data_path("whatsapp-#{token}"), "OggSprivate")
    assert_nil @picker.path("whatsapp", token)
    log = hub.diagnostics.report
    assert_includes log, "result=open_failed point=sound_decode reason=duration"
    assert_includes log, "result=ok point=sound_store cached=true"
    assert_includes log, "result=missing point=sound_lookup reason=integrity"
    refute_includes log, token
    refute_match(/Żółć|OggSprivate|egk-audio-/, log)
  end

  def test_cancel_does_not_read_file
    assert_nil pick { |form| form.cancel_button.press }
    assert @picker.file_tree.closed
    assert_empty @picker.sounds
    assert_empty @picker.alerts
  end

  def test_invalid_selection_allows_retry_or_cancel
    hub = Struct.new(:diagnostics).new(Communicator::Diagnostics.new)
    @host.define_singleton_method(:hub) { hub }
    invalid = ["", "file.ogg", '//host/volume/signal.ogg', '\\\\host\share\x.ogg', "https://example.org/a.ogg",
      "C:/file.ogg:stream.ogg", @directory, @host.data_path("missing.ogg"), @host.data_path("invalid.txt")]
    File.binwrite(invalid.last, @bytes)
    selected = pick do |form|
      invalid.each do |file|
        @picker.file_tree.selected = file
        form.accept_button.press
      end
      assert_empty @picker.sounds
      assert_equal invalid.size, @picker.alerts.size
      @picker.file_tree.selected = @source
      form.accept_button.press
    end
    assert_equal @bytes, selected
    assert_empty @host.played
    report = hub.diagnostics.report
    assert_equal invalid.size, report.lines.grep(/point=sound_select phase=retry/).size
    assert_includes report, "phase=retry attempts=#{invalid.size + 1}"
    refute_includes report, @source
    refute_includes report, "example.org"
  end

  def test_oversized_unplayable_and_long_files_are_rejected
    limit = Communicator::SoundFile::MAX_BYTES
    [@bytes.ljust(limit + 1), "not audio", "OggSerror", ""].each do |data|
      File.binwrite(@source, data)
      result = pick do |form|
        form.accept_button.press
        form.cancel_button.press
      end
      assert_nil result
    end
    [0.0, -1.0, 10.1, Float::NAN, Float::INFINITY].each do |seconds|
      @picker.seconds = seconds
      assert_raises(IOError) { @picker.store("telegram", @bytes) }
      assert @picker.sounds.last.closed
    end
    @picker.opened = false
    @picker.seconds = 2
    refute @picker.preview(@bytes)
    assert @picker.sounds.last.closed
    assert_empty @host.played
  end

  def test_store_verifies_network_and_content_and_is_independent_of_source
    selected = pick { |form| form.accept_button.press }
    token = @picker.store("whatsapp", selected)
    assert_match(/\Acustom-[0-9a-f]{64}\.ogg\z/, token)
    assert @picker.valid_token?(token)
    assert @picker.sounds.last.closed
    File.delete(@source)
    file = @picker.path("whatsapp", token)
    assert_equal @directory.tr("\\", "/"), File.dirname(file).tr("\\", "/")
    assert_equal @bytes, File.binread(file)
    assert_nil @picker.path("telegram", token)
    assert_nil @picker.path("../telegram", token)
    assert_raises(IOError) { @picker.store("../telegram", selected) }
    File.binwrite(file, "OggSother")
    assert_nil @picker.path("whatsapp", token)
    File.delete(file)
    assert_nil @picker.path("whatsapp", token)
  end

  def test_token_is_never_an_arbitrary_path
    token = @picker.store("messenger", @bytes)
    [false, nil, [], "custom-a.ogg", "../#{token}", token + "\n", token + ".exe", @source, "https://example.org"].each do |value|
      refute @picker.valid_token?(value)
      assert_nil @picker.path("messenger", value)
    end
    @host.fail_write = true
    assert_raises(IOError) { @picker.store("telegram", @bytes) }
    assert @picker.sounds.last.closed
  end

  def test_preview_hands_off_to_host_pool_only_on_success
    assert @picker.preview(@bytes)
    assert_equal [@picker.sounds.first], @host.played
    refute @host.played.first.closed
    assert_equal 0.25, @host.played.first.volume
    @host.fail_play = true
    refute @picker.preview(@bytes)
    assert @picker.sounds.last.closed
    assert_equal 1, @host.played.size
  end
end
