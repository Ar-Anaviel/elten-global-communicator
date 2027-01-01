module Communicator
  class AudioDevices
    def self.output_key(value)
      value.dup.freeze if value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
    end

    def self.outputs
      # Device numbers change when a USB headset is unplugged.
      Sound.output_devices.select { |d| d.enabled? && !d.name.empty? && !(d.default? && d.driver.empty?) }
        .group_by { |d| Digest::SHA256.hexdigest([d.driver, d.name].join("\0")) }
        .filter_map { |key, matches| [key, matches.first] if matches.one? }.to_h
    rescue StandardError => e
      yield e if block_given?
      {}
    end

    def self.route(player, key)
      return unless key
      # Route before play. Never silently send private audio to other speakers.
      devices = outputs { |e| Diagnostics.current&.log&.detail(:audio_outputs, :unavailable, error: e) }
      player.sound.output_device = devices.fetch(key)
    rescue StandardError => e
      Diagnostics.current&.log&.detail(:playback_output, :voice_output, error: e)
      raise Failure.new(:voice_output), cause: nil
    end

    def initialize(hub, context: nil, &restore_focus)
      @hub = hub
      @log, @context = hub.diagnostics, context
      @original = hub.voice_output
      @restore_focus = restore_focus
    end

    def value
      @output ? @outputs.keys.fetch(@output.index) : @original
    end

    def call_preferences
      return @hub.call_preferences unless @microphone_mode
      CallPreferences.settings("microphone" => CallPreferences::MICROPHONES.fetch(@microphone_mode.index),
        "volume" => CallPreferences::VOLUMES.fetch(@volume.index))
    end

    def fields
      return @fields if @fields
      load_outputs(@original)
      @output = ListBox.new(@outputs.values, keys: @outputs.keys.map { |key| key || :default },
        header: Language.text("Speakers or headphones for voice messages and calls in EGK"),
        index: @outputs.keys.index(@original), quiet: true)
      @input = Button.new(microphone_label)
      @input.on(:press) { open_microphone_settings }
      refresh = Button.new(Language.text("Refresh devices"))
      refresh.on(:press) do
        load_outputs(value, trigger: :refresh)
        @output.update_options(@outputs.values, keys: @outputs.keys.map { |key| key || :default })
        @input.label = microphone_label
        @restore_focus.call
      end
      preferences = call_preferences
      @microphone_mode = ListBox.new([Language.text("Microphone on"), Language.text("Start muted"), Language.text("Same as in Elten conferences")],
        header: Language.text("Microphone during calls"), index: CallPreferences::MICROPHONES.index(preferences["microphone"]), quiet: true)
      levels = CallPreferences::VOLUMES.map { |level| level == "conference" ? Language.text("Same as in Elten conferences") : "#{level}%" }
      @volume = ListBox.new(levels, header: Language.text("Initial call volume"),
        index: CallPreferences::VOLUMES.index(preferences["volume"]), quiet: true)
      { voice_output: @output, microphone_mode: @microphone_mode, call_volume: @volume }.each do |setting, control|
        control.on(:move) { @log.detail(:settings_change, :changed, context: @context, section: :audio, setting: setting) }
      end
      @fields = [@output, @input, refresh, @microphone_mode, @volume]
    end

    def apply
      output = value
      changed = output != @original
      if output && changed
        devices = self.class.outputs { |e| @log.detail(:audio_outputs, :unavailable, phase: :check, error: e) }
        unless devices.key?(output)
          @log.detail(:audio_outputs, :voice_output, phase: :check, changed: true, count: devices.size)
          raise Failure.new(:voice_output)
        end
      end
      @log.detail(:audio_outputs, output && changed ? :ok : :skipped, phase: :check, changed: changed)
      yield output
      @original = output
    end

    private

    def microphone_label
      name = Configuration.microphone.to_s
      device = name.empty? ? Language.text("System default microphone") : Communicator.label(name)
      Language.text("Microphone for voice messages and calls in EGK. %{device}. To change it for all of Elten, go to Settings, %{category}, %{input}") %
        { device: device, category: p_("Settings", "Sound devices"), input: p_("Settings", "Input device") }
    end

    def open_microphone_settings
      reason = if $recording
        :recording
      elsif Conference.opened?
        :conference
      elsif @hub.live_call?
        :live_call
      end
      if reason
        @log.detail(:audio_input, :busy, context: @context, reason: reason)
        return alert(Language.text("Finish the recording, conference or call before changing the microphone."))
      end
      # Elten owns the shared recording device. Its settings scene has no category argument.
      @log.detail(:audio_input, :start, context: @context, trigger: :button)
      previous = @input.label
      insert_scene(Scene_Settings.new)
      @input.label = microphone_label
      @log.detail(:audio_input, :ok, context: @context, changed: previous != @input.label)
      @restore_focus.call
    rescue StandardError => e
      @log.detail(:audio_input, :error, context: @context, error: e)
      raise
    end

    def load_outputs(output, trigger: :open)
      @outputs = { nil => Language.text("Same as in Elten") }
      failure = nil
      devices = self.class.outputs { |e| failure = e }
      devices.each { |key, device| @outputs[key] = Communicator.label(device.name) }
      result = failure ? :unavailable : @outputs.key?(output) ? :ok : :missing
      @log.detail(:audio_outputs, result, context: @context, trigger: trigger, error: failure, count: devices.size,
        valid: @outputs.key?(output))
      @outputs[output] ||= Language.text("The selected output is unavailable")
    end

  end
end
