# These fakes have no access to the operating system's audio devices.
module EltenAPI
  module LocalConfig
    class << self
      attr_accessor :conference
      def [](name, default = nil, type:)
        (conference || {}).fetch(name, default)
      end
    end
  end

  module Keyboard
    class << self
      attr_accessor :test_chord
      def global_chord_held?(keys)
        raise IOError if test_chord == :lost
        keys == test_chord
      end
    end
  end
end

module Communicator
  module Sound
    class << self
      attr_accessor :devices, :queries
      def output_devices
        self.queries += 1
        devices
      end
    end
  end

  class Scene_Settings; end

  class AudioDevices
    def p_(context, text)
      raise unless context == "Settings"
      { "Sound devices" => "Urządzenia audio", "Input device" => "Mikrofon" }.fetch(text)
    end
  end

  module Conference
    class << self
      attr_accessor :active
      def opened? = active
    end
  end
end

class AudioDevicesTest < Minitest::Test
  include Communicator
  Device = Data.define(:name, :driver, :flags) do
    def enabled? = flags.include?(:on)
    def default? = flags.include?(:default)
  end

  def setup
    Session.token = "sample-session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @screen = ModuleSettings.new(@host, View.new(@host))
    @default = Device.new("Domyślne", "", [:on, :default])
    @headset = Device.new("Słuchawki", "private-headset", [:on])
    @off = Device.new("Wyłączone", "disabled", [])
    Sound.devices = [@default, @off, @headset]
    Sound.queries = 0
    Configuration.microphone = ""
    @hub.define_singleton_method(:live_call?) { false }
    @focused = 0
    @settings = AudioDevices.new(@hub) { @focused += 1 }
    scenes = @scenes = []
    alerts = @alerts = []
    @settings.define_singleton_method(:insert_scene) do |scene|
      scenes << scene
      Configuration.microphone = "Mikrofon USB"
    end
    @settings.define_singleton_method(:alert) { |message| alerts << message }
  end

  def teardown
    Form.steps = []
    Configuration.microphone = ""
    Conference.active = false
    $recording = false
    Sound.devices = []
    EltenAPI::LocalConfig.conference = nil
    EltenAPI::Keyboard.test_chord = nil
  end

  def test_conference_audio_is_read_once_per_call_and_never_written_back
    keys = [0x11, 0x20]
    profile = EltenAPI::LocalConfig.conference = {
      "ConferenceVolume" => 34, "ConferencePushToTalk" => true, "ConferencePushToTalkKeys" => keys
    }
    settings = { "microphone" => "conference" }
    first = CallPreferences.resolve(settings)
    assert_equal 34, first.level
    assert_equal keys, first.keys
    refute_same keys, first.keys
    assert first.keys.frozen?
    refute first.held?
    EltenAPI::Keyboard.test_chord = keys
    assert first.held?
    EltenAPI::Keyboard.test_chord = :lost
    refute first.held?
    profile["ConferenceVolume"] = 0
    profile["ConferencePushToTalk"] = false
    keys.clear
    assert_equal CallPreferences.new(false, nil, 0), CallPreferences.resolve(settings)
    assert_equal 34, first.level
    assert_equal [0x11, 0x20], first.keys
    profile["ConferencePushToTalk"] = true
    [[], [0x11, 0x01], [0x20, nil], [0x120], [0.2], nil].each do |bad|
      profile["ConferencePushToTalkKeys"] = bad
      assert_equal CallPreferences.new(true, [], 0), CallPreferences.resolve(settings)
    end
    assert_equal CallPreferences.new(true, nil, 54), CallPreferences.resolve("volume" => 54, "microphone" => "invalid")
    assert_equal 0, profile["ConferenceVolume"]
  end

  def test_conference_read_failures_are_distinct_and_keep_the_existing_fallbacks
    log = @hub.diagnostics
    settings = { "microphone" => "conference" }
    profile = EltenAPI::LocalConfig.conference = { "ConferencePushToTalk" => true }
    profile.define_singleton_method(:fetch) do |name, default|
      raise IOError, "private-device #{name}" if name == self[:broken]
      super(name, default)
    end
    profile[:broken] = "ConferencePushToTalk"
    log.action(:audio_call, network: "telegram") do
      assert_equal CallPreferences.new(true, [], 100), CallPreferences.resolve(settings)
      profile[:broken] = "ConferencePushToTalkKeys"
      assert_equal CallPreferences.new(true, [], 100), CallPreferences.resolve(settings)
      profile["ConferencePushToTalk"] = false
      profile[:broken] = "ConferenceVolume"
      assert_equal CallPreferences.new(false, nil, 100), CallPreferences.resolve(settings)
    end
    rows = log.report.lines.grep(/point=call_audio /)
    assert_equal 3, rows.size
    assert rows.all? { |row| row.include?("module=telegram") && row.include?("exception=IOError") }
    assert_match(/setting=microphone_mode phase=before reason=exception handled=true/, rows.join)
    assert_match(/setting=microphone_mode phase=check reason=exception handled=true/, rows.join)
    assert_match(/setting=call_volume phase=before reason=exception handled=true/, rows.join)
    refute_match(/private-device|ConferencePushToTalk|ConferenceVolume/, log.report)
  end

  def test_unset_conference_options_are_quiet_but_invalid_values_explain_the_fallback
    log = @hub.diagnostics
    settings = { "microphone" => "conference" }
    log.action(:audio_call) do
      assert_equal CallPreferences.new(false, nil, 100), CallPreferences.resolve(settings)
    end
    refute_includes log.report, "point=call_audio"
    EltenAPI::LocalConfig.conference = { "ConferenceVolume" => 821731918219,
      "ConferencePushToTalk" => true, "ConferencePushToTalkKeys" => [173281712391] }
    value = CallPreferences.resolve(settings, diagnostics: log, network: "messenger")
    assert_equal CallPreferences.new(true, [], 100), value
    rows = log.report.lines.grep(/point=call_audio /)
    assert_equal 2, rows.size
    assert rows.all? { |row| row.include?("module=messenger") && row.include?("phase=check reason=format") }
    refute_match(/821731918219|173281712391|ConferencePushToTalk|ConferenceVolume/, rows.join)
  end

  def test_shortcut_sampling_logs_only_the_first_error_per_call_and_no_keyboard_state
    log = @hub.diagnostics
    %w[telegram whatsapp].each do |network|
      preference = CallPreferences.new(false, [0x11, 0x20].freeze, 100)
      log.action(:audio_call, network: network) do
        EltenAPI::Keyboard.test_chord = nil
        refute preference.held?
        EltenAPI::Keyboard.test_chord = preference.keys
        assert preference.held?
        EltenAPI::Keyboard.test_chord = :lost
        assert 50.times.all? { preference.held?.nil? }
        EltenAPI::Keyboard.test_chord = nil
        assert_equal false, preference.held?
        EltenAPI::Keyboard.test_chord = :lost
        assert_nil preference.held?
      end
    end
    rows = log.report.lines.grep(/point=call_audio /)
    assert_equal 2, rows.size
    assert_equal %w[telegram whatsapp], rows.map { |row| row[/module=(\S+)/, 1] }.sort
    assert rows.all? { |row| row.include?("setting=microphone_mode phase=execute") && row.include?("exception=IOError") }
    refute_match(/\[17, 32\]|keys=|held=|talking=|pressed=/, log.report)
  end

  def test_audio_page_is_lazy_and_saves_output_only_for_egk
    Form.steps = [proc do |form|
      assert_equal 0, Sound.queries
      category = form.fields.first
      refute_includes category.options, "Wideo"
      category.index = category.options.index("Urządzenia audio")
      category.trigger(:move)
      form.enter
      assert_equal 1, form.index
      output, input, refresh = form.fields[1, 3]
      assert_instance_of Button, input
      assert_includes output.header, "wiadomości głosowych i rozmów w EGK"
      assert_includes input.label, "wiadomości głosowych i rozmów w EGK"
      assert_includes input.label, "całego Eltena"
      assert_includes input.label, "Domyślny mikrofon systemu"
      assert_includes input.label, "Urządzenia audio, Mikrofon"
      assert_equal ["Tak jak w Eltenie", @headset.name], output.options
      output.index = 1
      Sound.devices.unshift(Device.new("Inne", "other", [:on]))
      refresh.press
      assert_equal @headset.name, output.options.fetch(output.index)
      form.fields[-2].press
    end]
    @screen.run
    assert_equal "", Configuration.microphone
    assert_equal AudioDevices.outputs.key(@headset), @hub.voice_output
    assert_equal @hub.voice_output, Hub.new(@host).voice_output
    refute_match(/private-|Słuchawki|Mikrofon USB/, @host.state.inspect)
    @hub.configure(["telegram"], true, false)
    assert_equal @hub.voice_output, @host.state["voice_output"]
  end

  def test_settings_trace_distinguishes_unsaved_changes_decline_cancel_and_save
    answers = [false, true]
    @screen.define_singleton_method(:confirm) { |_| answers.shift }
    original = @hub.unread_sound?
    Form.steps = [proc do |form|
      form.fields[2].toggle
      2.times { form.cancel_button.press }
    end]
    @screen.run
    assert_equal original, @hub.unread_sound?
    log = @hub.diagnostics.report
    assert_match(/result=changed point=settings_change setting=unread_sound/, log)
    assert_match(/result=declined point=settings_confirm reason=discard/, log)
    assert_match(/result=cancelled point=settings_form changed=true/, log)
    refute_includes log, "point=settings_save"
    Form.steps = [proc do |form|
      form.fields[2].toggle
      form.fields[-3].press
      form.accept_button.press
    end]
    @screen.run
    assert_equal !original, @hub.unread_sound?
    log = @hub.diagnostics.report.lines
    save_line = log.find { |line| line.include?("result=ok point=settings_save applied=true") }
    trace = save_line[/trace=\S+/]
    assert log.any? { |line| line.include?(trace) && line.include?("result=start point=settings_form") }
    assert log.any? { |line| line.include?(trace) && line.include?("result=pending point=settings_change setting=unread_sound") }
    assert log.any? { |line| line.include?(trace) && line.include?("result=skipped point=settings_save applied=false") }
    assert_nil Diagnostics.current
  end

  def test_missing_device_and_failed_write_never_log_the_device_or_the_exception_message
    key = AudioDevices.outputs.key(@headset)
    @screen.define_singleton_method(:confirm) { |_| true }
    @host.define_singleton_method(:write_json) { |*| raise IOError, "private-write-path" }
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Urządzenia audio")
      category.trigger(:move)
      output = form.fields[1]
      output.index = 1
      output.trigger(:move)
      Sound.devices = []
      form.accept_button.press
      Sound.devices = [@headset]
      form.accept_button.press
      form.cancel_button.press
    end]
    @screen.run
    log = @hub.diagnostics.report
    assert_match(/point=settings_page .*section=audio/, log)
    assert_match(/result=voice_output point=audio_outputs phase=check/, log)
    assert_match(/action=settings .*exception=IOError/, log)
    refute_includes log, key
    refute_match(/Słuchawki|private-headset|private-write-path|sample-session/, log)
    assert_nil @hub.voice_output
  end

  def test_call_preferences_survive_reopening_the_settings_and_saving_a_different_module
    assert_equal({ "microphone" => "open", "volume" => "conference" }, @hub.call_preferences)
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("Urządzenia audio")
      category.trigger(:move)
      mode, level = form.fields[4, 2]
      assert_equal "Mikrofon otwarty", mode.options[mode.index]
      assert_equal "Jak w konferencjach Eltena", level.options[level.index]
      mode.index = mode.options.index("Zaczynaj wyciszony")
      level.index = level.options.index("27%")
      form.fields[-2].press
    end]
    @screen.run
    @hub.configure(["telegram"], true, false)
    restored = Hub.new(@host)
    assert_equal({ "microphone" => "muted", "volume" => 27 }, restored.call_preferences)
    audio = AudioDevices.new(restored)
    mode, level = audio.fields.last(2)
    assert_equal "Zaczynaj wyciszony", mode.options[mode.index]
    assert_equal "27%", level.options[level.index]
    mode.index = mode.options.index("Jak w konferencjach Eltena")
    level.index = level.options.index("0%")
    assert_equal({ "microphone" => "conference", "volume" => 0 }, audio.call_preferences)
    assert_equal "muted", restored.call_preferences["microphone"]
    assert_equal 27, restored.call_preferences["volume"]
  end

  def test_native_settings_refresh_the_microphone_without_saving_or_losing_local_changes
    output, input, refresh = @settings.fields
    output.index = 1
    input.press
    assert_instance_of Scene_Settings, @scenes.fetch(0)
    assert_equal 1, @focused
    assert_includes input.label, "Mikrofon USB"
    assert_same output, @settings.fields.first
    assert_equal AudioDevices.outputs.key(@headset), @settings.value
    assert_nil @hub.voice_output
    Configuration.microphone = ""
    refresh.press
    assert_includes input.label, "Domyślny mikrofon systemu"
    refute_includes input.label, "Mikrofon USB"
    assert_equal 1, @scenes.size
  end

  def test_opening_native_settings_keeps_the_egk_form_and_unapplied_choices
    before = @hub.unread_sound?
    Form.steps = [proc do |form|
      category, _, unread_sound = form.fields
      unread_sound.checked = !before
      category.index = category.options.index("Urządzenia audio")
      category.trigger(:move)
      output, input = form.fields[1, 2]
      output.index = 1
      form.index = input
      audio = @screen.instance_variable_get(:@audio)
      audio.define_singleton_method(:insert_scene) { |_scene| Configuration.microphone = "Mikrofon USB" }
      input.press
      assert_same input, form.fields[form.index]
      assert_includes input.label, "Mikrofon USB"
      assert_equal before, @hub.unread_sound?
      assert_nil @hub.voice_output
      category.index = 0
      category.trigger(:move)
      assert_equal !before, form.fields[2].checked
      form.fields[-2].press
    end]
    @screen.run
    assert_equal !before, @hub.unread_sound?
    assert_equal AudioDevices.outputs.key(@headset), @hub.voice_output
    refute_includes @host.state.inspect, "Mikrofon USB"
  end

  def test_native_microphone_changes_are_independent_of_egk_settings
    @settings.fields[1].press
    assert_nil @settings.value
    assert_raises(IOError) { @settings.apply { raise IOError } }
    assert_equal "Mikrofon USB", Configuration.microphone
    Configuration.microphone = "Inny mikrofon"
    @settings.apply { |key| assert_nil key }
    assert_equal "Inny mikrofon", Configuration.microphone
  end

  def test_active_recording_conference_or_call_blocks_only_the_microphone
    output, input, = @settings.fields
    Conference.active = true
    input.press
    Conference.active = false
    $recording = true
    input.press
    $recording = false
    @hub.define_singleton_method(:live_call?) { true }
    input.press
    assert_equal 3, @alerts.size
    assert_empty @scenes
    output.index = 1
    @settings.apply { |key| assert_equal @headset, AudioDevices.outputs[key] }
    @hub.define_singleton_method(:live_call?) { false }
    input.press
    assert_equal 1, @scenes.size
    log = @hub.diagnostics.report
    %w[conference recording live_call].each { |reason| assert_includes log, "result=busy point=audio_input reason=#{reason}" }
    assert_includes log, "result=ok point=audio_input changed=true"
    refute_includes log, "Mikrofon USB"
  end

  def test_missing_headphones_never_redirect_to_another_output
    @settings.fields.first.index = 1
    key = @settings.value
    Sound.devices = [@headset.with(driver: "different")]
    assert_equal :voice_output, assert_raises(Failure) { @settings.apply { flunk } }.reason
    player = Player.new(nil, stream: "sample", quiet: true, label: "", autoplay: false)
    controller = VoicePlayer.new
    controller.define_singleton_method(:open_player) { |_| player }
    bytes = "OggS".b + "\0".b * 22 + "\x01\x13OpusHead".b + "\0".b * 11
    assert_equal :voice_output, assert_raises(Failure) { controller.open(bytes, output: key) }.reason
    assert player.closed
    refute player.playing?
    Sound.devices << @headset
    stream = VoicePlayer.new.open(bytes, output: key)
    assert_equal @headset, stream.output_device
    refute stream.playing?
    stream.close
  end

  def test_native_preview_routes_before_play_and_closes_without_sending
    control = Object.new.extend(RecordingPreview)
    control.preview_output = AudioDevices.outputs.key(@headset)
    preview = nil
    Form.steps = [proc do |form|
      preview = form.fields.first
      assert preview.playing?
      assert_equal @headset, preview.output_device
      form.cancel_button.press
    end]
    @hub.diagnostics.action(:voice_record) { control.send(:player, "mock-preview.opus", label: "Podgląd") }
    report = @hub.diagnostics.report
    assert_includes report, "result=start point=recording_preview storage=disk custom_output=true"
    assert_includes report, "result=pending point=playback_request preview=true"
    assert_includes report, "result=ok point=recording_preview"
    refute_match(/mock-preview|private-headset|Podgląd/, report)
    assert preview.closed
    refute Object.private_method_defined?(:player)
  end
end
