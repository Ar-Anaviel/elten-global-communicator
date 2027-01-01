module Communicator
  # Resolve conference settings once for the call being confirmed. Never
  # persist the conference shortcut or write back an in-call adjustment.
  class CallPreferences < Data.define(:muted, :keys, :level)
    MICROPHONES = %w[open muted conference].map(&:freeze).freeze
    VOLUMES = (["conference".freeze] + 100.downto(0).to_a).freeze
    # Keys selectable in Scene_Conference#pushtotalk_setkeys. Reject the
    # entire chord if any stored code is invalid or belongs to the mouse.
    PTT_KEYS = [0x10..0x13, 0x20, 0x30..0x39, 0x41..0x5a, 0xa0..0xa5, 0xbc..0xbf].freeze

    def self.settings(value)
      value = {} unless value.is_a?(Hash)
      mode = value.fetch("microphone", "open")
      microphone = MICROPHONES.find { |name| name == mode } || "muted".freeze
      volume = value["volume"]
      volume = VOLUMES.first unless volume.is_a?(Integer) && volume.between?(0, 100)
      { "microphone" => microphone, "volume" => volume }.freeze
    end

    def self.resolve(settings, trace = {})
      mode, volume = self.settings(settings).values_at("microphone", "volume")
      keys = conference_keys(trace) if mode == "conference"
      muted = mode == "muted" || keys == []
      new(muted, keys, volume == "conference" ? conference_level(trace) : volume)
    end

    def self.preference_issue(trace, setting, phase, reason, error = nil)
      context = trace.fetch(:context, Diagnostics.current)
      log = trace[:diagnostics] || context&.log
      log&.detail(:call_audio, :unavailable, context: context, network: trace[:network],
        setting: setting, phase: phase, reason: reason, handled: true, error: error,
        location: caller_locations(1, 1).first)
    end
    private_class_method :preference_issue

    def self.conference_level(trace = {})
      level = EltenAPI::LocalConfig["ConferenceVolume", -1, type: :numeric]
      return level.round if level.between?(0, 100)
      # Elten uses -1 when no conference volume has been set.
      preference_issue(trace, :call_volume, :check, :format) unless level == -1
      100
    rescue StandardError => e
      preference_issue(trace, :call_volume, :before, :exception, e)
      100
    end

    # nil means a normally open microphone. An empty array keeps it
    # disabled if the PTT shortcut cannot be recovered in its entirety.
    def self.conference_keys(trace = {})
      phase = :before
      return unless EltenAPI::LocalConfig["ConferencePushToTalk", type: :bool_or_nil] == true
      phase = :check
      keys = EltenAPI::LocalConfig["ConferencePushToTalkKeys", [], type: :array_of_numerics]
      unless keys.is_a?(Array) && keys.size.between?(1, 10) &&
          keys.all? { |key| key.is_a?(Integer) && PTT_KEYS.any? { |allowed| allowed === key } }
        preference_issue(trace, :microphone_mode, phase, :format)
        return [].freeze
      end
      unless EltenAPI::Keyboard.respond_to?(:global_chord_held?)
        preference_issue(trace, :microphone_mode, phase, :unsupported)
        return [].freeze
      end
      keys.dup.freeze
    rescue StandardError => e
      preference_issue(trace, :microphone_mode, phase, :exception, e)
      [].freeze
    end

    # One immutable set of preferences belongs to one call and its sole
    # audio worker. Keep the diagnostic flag out of the value's members.
    def initialize(...)
      @reported = {}
      super
    end

    def held?
      EltenAPI::Keyboard.global_chord_held?(keys)
    rescue StandardError => e
      unless @reported[:check]
        @reported[:check] = true
        Diagnostics.current&.log&.detail(:call_audio, :unavailable, setting: :microphone_mode,
          phase: :execute, reason: :exception, handled: true, error: e)
      end
      nil
    end
  end
end
