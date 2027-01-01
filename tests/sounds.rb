module Configuration
  class << self
    attr_accessor :soundthemeactivation, :volume, :microphone, :showwindowonincomingcall, :incominggroupcalls, :autoplay
  end
  self.soundthemeactivation = true
  self.volume = 100
end

module EltenAPI
  module UI
    class << self
      attr_accessor :muted
      def notifications_muted? = muted == true
    end
  end
end

class SoundsTest < Minitest::Test
  include Communicator

  class Settings < Communicator::SoundSettings
    attr_reader :alerts, :played, :files
    attr_accessor :ring_level, :ring_device

    def initialize(*)
      super
      @alerts = []
      @played = []
    end

    def alert(message) = @alerts << message
    def play_sound(value) = @played << value
    def getsound(name) = "theme:#{name}"
    def readconfig(_, key, default) = (key == "RingtoneDevice" ? ring_device : ring_level) || default
  end

  Ring = Struct.new(:file, :stream, :device, :volume, :closed) do
    def opened? = true
    def close = self.closed = true
  end

  def setup
    @host = Host.new
    @sounds = Sounds.new(@host, {})
    @focused = 0
    @settings = Settings.new(@host, @sounds) { @focused += 1 }
    @old_devices, @old_queries = Sound.devices, Sound.queries
    @ring_device = AudioDevicesTest::Device.new("Ring", "synthetic", [:on])
    Sound.devices, Sound.queries = [@ring_device], 0
    Sound.define_singleton_method(:new) do |file, stream:, output_device: nil|
      Ring.new(file, stream, output_device)
    end
    played = @rings = []
    @host.define_singleton_method(:sound_pool) { self }
    @host.define_singleton_method(:play) { |sound| played << sound }
    @bytes = "OggS\xFF\x02".b.freeze
    @token = "custom-#{Digest::SHA256.hexdigest(@bytes)}.ogg"
    @saved = []
    @previews = []
    bytes, token, saved, previews = @bytes, @token, @saved, @previews
    @settings.files.define_singleton_method(:pick) { bytes }
    @settings.files.define_singleton_method(:preview) { |data| previews << data }
    @settings.files.define_singleton_method(:store) do |key, data|
      saved << [key, data]
      token
    end
    @settings.files.define_singleton_method(:path) do |key, value|
      "approved.ogg" if saved.any? { |network, _| network == key } && value == token
    end
  end

  def teardown
    Sound.singleton_class.remove_method(:new)
    Sound.devices, Sound.queries = @old_devices, @old_queries
    Configuration.soundthemeactivation = true
    Configuration.volume = 100
    EltenAPI::UI.muted = false
    EltenAPI::UI.calls_muted = false
    Form.steps = []
  end

  def test_defaults_are_distinct_and_unsafe_input_cannot_become_a_path
    assert_equal 3, @sounds.choices.values.uniq.size
    assert_equal NETWORKS.keys, @sounds.choices.keys
    @sounds.choices.each do |key, value|
      assert @sounds.events.key?(value)
      assert_equal value, @sounds.notification(key)
    end
    [nil, [], false, "text"].each { |input| assert_equal @sounds.choices, Sounds.new(@host, input).choices }
    [42, {}, false, "https://example.org/a.wav", "//remote/share/test.wav", "D:/a.wav", "custom-xyz.ogg", :file].each do |value|
      settings = { "whatsapp" => value, "extra" => "feed_update" }
      assert_equal @sounds.choices, Sounds.new(@host, settings).choices
    end
    assert_nil @sounds.notification("unknown")
  end

  def test_muted_and_queued_previews_are_reported_per_service_without_a_file_name
    @host.hub = Struct.new(:diagnostics).new(Diagnostics.new)
    settings = Settings.new(@host, @sounds)
    _, _, preview = settings.for_kind("telegram", "private")
    EltenAPI::UI.muted = true
    preview.press
    EltenAPI::UI.muted = false
    preview.press
    log = @host.hub.diagnostics.report
    assert_match(/module=telegram .*result=skipped point=sound_preview reason=muted/, log)
    assert_match(/module=telegram .*result=queued point=sound_preview/, log)
    refute_includes log, "notification_message"
    assert_nil Diagnostics.current
  end

  def test_silence_is_independent_of_global_mute_and_other_networks
    saved = Sounds.new(@host, { "telegram" => nil, "messenger" => "feed_mention" })
    assert_nil saved.notification("telegram")
    assert_equal "feed_mention", saved.notification("messenger")
    assert_equal @sounds.notification("whatsapp"), saved.notification("whatsapp")
    EltenAPI::UI.muted = true
    assert_nil saved.notification("messenger")
    EltenAPI::UI.muted = false
    Configuration.volume = 0
    assert_nil saved.notification("messenger")
    Configuration.volume = 20
    Configuration.soundthemeactivation = false
    assert_nil saved.notification("messenger")
    Configuration.soundthemeactivation = true
    assert_equal "feed_mention", saved.notification("messenger")
  end

  def test_custom_notification_uses_only_a_verified_local_path
    @host.hub = Struct.new(:diagnostics).new(Diagnostics.new)
    sounds = Sounds.new(@host, { "telegram" => @token })
    files = sounds.instance_variable_get(:@files)
    token = @token
    approved = "D:/data/approved.ogg"
    files.define_singleton_method(:path) { |key, id| approved if key == "telegram" && id == token }
    assert_equal approved, sounds.notification("telegram")
    EltenAPI::UI.muted = true
    assert_nil sounds.notification("telegram")
    EltenAPI::UI.muted = false
    approved = nil
    assert_equal @sounds.notification("telegram"), sounds.notification("telegram")
    log = @host.hub.diagnostics.report
    assert_equal 1, log.lines.grep(/module=telegram .*result=ok point=sound_fallback reason=missing_file notification=true/).size
    refute_includes log, @token
    refute_includes log, "approved.ogg"
  end

  def test_only_opted_in_local_files_bypass_disabled_theme_never_mute_or_missing_file
    Configuration.soundthemeactivation = false
    options = { "telegram" => @token, "telegram_ring" => @token }
    [false, true].each do |opted_in|
      sounds = Sounds.new(@host, options, custom_without_theme: opted_in)
      approved = "D:/data/approved.ogg"
      sounds.instance_variable_get(:@files).define_singleton_method(:path) { |*| approved }
      assert_equal opted_in, !!sounds.notification("telegram")
      assert_equal opted_in, sounds.audible?(sounds.ringtone("telegram"))
      assert_nil sounds.notification("whatsapp")
      EltenAPI::UI.muted = true
      assert_nil sounds.notification("telegram")
      EltenAPI::UI.muted = false
      approved = nil
      assert_nil sounds.notification("telegram")
      refute sounds.audible?(sounds.ringtone("telegram"))
    end
    _, pick, preview = @settings.for_kind("telegram", "private")
    pick.press
    preview.press
    assert_empty @previews
    @settings.custom_option.toggle
    preview.press
    assert_equal [@bytes], @previews
  end

  def test_ringtone_inherits_elten_and_is_independent_of_messages
    list, _, preview = @settings.for_kind("whatsapp", "ring")
    assert_equal "Dzwonek Eltena", list.options[list.index]
    assert_equal "ringing", @sounds.ringtone("whatsapp")
    refute @settings.save.key?("whatsapp_ring")
    EltenAPI::UI.muted = true
    preview.press
    assert_equal ["theme:ringing"], @rings.map(&:stream)
    assert_equal 0.5, @rings.first.volume
    assert_nil @rings.first.device
    EltenAPI::UI.calls_muted = true
    preview.press
    assert_equal 1, @rings.size
    assert_includes @settings.alerts.last, "Nie przeszkadzać"
    list.index = list.options.index("Bez dźwięku")
    saved = Sounds.new(@host, @settings.save)
    assert_nil saved.ringtone("whatsapp")
    assert_equal "ringing", saved.ringtone("messenger")
    assert_equal @sounds.choices.fetch("whatsapp"), saved.choices.fetch("whatsapp")
    list.index = list.options.index("Nowe zdarzenie")
    assert_equal "new", Sounds.new(@host, @settings.save).ringtone("whatsapp")
    assert_equal "ringing", Sounds.new(@host, {"whatsapp_ring" => "//remote/share"}).ringtone("whatsapp")
  end

  def test_custom_ringtone_is_stored_for_its_network_only
    @settings.ring_device = "Ring"
    @settings.ring_level = "10"
    Configuration.volume = 60
    _, pick, preview = @settings.for_kind("telegram", "ring")
    pick.press
    assert_empty @previews
    preview.press
    assert_equal @bytes, @rings.first.stream
    assert_nil @rings.first.file
    assert_empty @previews
    saved = @settings.save
    assert_equal @token, saved["telegram_ring"]
    assert_equal [["telegram", @bytes]], @saved
    assert_equal @sounds.choices, saved.except("telegram_ring")
    preview.press
    assert_equal "approved.ogg", @rings.last.file
    assert_nil @rings.last.stream
    assert_equal 2, @rings.size
    @rings.each do |ring|
      assert_equal @ring_device, ring.device
      assert_in_delta 0.03, ring.volume
    end
    assert_empty @settings.played
  end

  def test_inherited_call_ringtone_respects_mute_and_configured_output
    @settings.ring_device = "Ring"
    preview = @settings.for_kind("messenger", "ring").last
    @settings.ring_level = "0"
    preview.press
    assert_empty @rings
    @settings.ring_level = "10"
    Configuration.soundthemeactivation = false
    preview.press
    assert_empty @rings
    Configuration.soundthemeactivation = true
    preview.press
    assert_equal @ring_device, @rings.first.device
    assert_in_delta 0.05, @rings.first.volume
    Sound.devices = []
    preview.press
    assert_nil @rings.last.device
    assert_equal 2, @rings.size
    @host.define_singleton_method(:play) { |player| @failed_preview = player; raise IOError }
    preview.press
    assert @host.instance_variable_get(:@failed_preview).closed
    assert_match(/odtworzyć dzwonka/, @settings.alerts.last)
  end

  def test_theme_selection_and_preview_are_explicit
    list, _, preview = @settings.for_kind("whatsapp", "private")
    before = @settings.values
    refute list.handles?(:select)
    assert_equal before, @settings.values
    list.index = list.options.index("Bez dźwięku")
    assert_nil @settings.values["whatsapp"]
    assert_equal 0, @focused
    preview.press
    assert_empty @settings.played
    list.index = list.options.index("Nowe zdarzenie")
    assert_equal "new", @settings.values["whatsapp"]
    assert_empty @settings.played
    preview.press
    assert_equal ["new"], @settings.played
    EltenAPI::UI.muted = true
    preview.press
    assert_equal ["new"], @settings.played
    assert_equal before.merge("whatsapp" => "new"), @settings.save
    assert_equal before, @sounds.choices
  end

  def test_missing_file_stops_save_before_any_write
    @settings.for_kind("telegram", "private")[1].press
    list, _, preview = @settings.for_kind("messenger", "private")
    list.index = list.options.index("Własny plik")
    assert_equal :file, @settings.values["messenger"]
    preview.press
    assert_match(/Messenger.*Wybierz plik/, @settings.alerts.last)
    assert_nil @settings.save
    assert_empty @saved
    assert_empty @settings.played
    list.index = list.options.index("Bez dźwięku")
    assert_nil @settings.save["messenger"]
    assert_equal [["telegram", @bytes]], @saved
  end

  def test_file_bytes_never_reach_saved_settings_or_play_automatically
    list, pick, preview = @settings.for_kind("telegram", "private")
    pick.press
    assert_equal "Własny plik", list.options[list.index]
    assert_same @bytes, @settings.values["telegram"]
    assert_empty @previews
    assert_empty @saved
    EltenAPI::UI.muted = true
    preview.press
    assert_empty @previews
    EltenAPI::UI.muted = false
    preview.press
    assert_equal [@bytes], @previews
    saved = @settings.save
    assert_equal @token, saved["telegram"]
    assert_equal saved, @settings.values
    assert_equal saved, JSON.parse(JSON.generate(saved))
    assert_equal saved, @settings.save
    assert_equal [["telegram", @bytes]], @saved
    preview.press
    assert_equal ["approved.ogg"], @settings.played
    assert_equal [@bytes], @previews
  end

  def test_cancelled_and_unselected_files_are_not_saved
    list, pick, = @settings.for_kind("telegram", "private")
    original = list.index
    pick.press
    @settings.files.define_singleton_method(:pick) { nil }
    pick.press
    assert_same @bytes, @settings.values["telegram"]
    list.index = original
    assert_equal @sounds.choices, @settings.save
    assert_empty @saved
    assert_empty @previews
  end
end
