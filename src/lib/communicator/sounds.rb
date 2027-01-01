module Communicator
  class Sounds
    DEFAULTS = {
      "telegram" => "notification_message",
      "whatsapp" => "notification_groupmessage",
      "messenger" => "conference_message"
    }.freeze

    attr_reader :choices, :events, :custom_without_theme

    def self.key(network, kind)
      kind == "private" ? network : "#{network}_#{kind}"
    end

    def self.mute_status
      if EltenAPI::UI.calls_muted?
        return Language.text("Do not disturb. Notifications and calls are muted.") if EltenAPI::UI.notifications_muted?
        Language.text("Do not disturb. Calls are muted.")
      elsif EltenAPI::UI.notifications_muted?
        Language.text("Do not disturb. Message notifications are muted.")
      end
    end

    def initialize(host, settings, custom_without_theme: false)
      @host = host
      @files = SoundFile.new(host)
      @custom_without_theme = custom_without_theme == true
      @events = {
        "notification_message" => Language.text("Private message"),
        "notification_groupmessage" => Language.text("Group message"),
        "conference_message" => Language.text("Conference chat message"),
        "messages_update" => Language.text("Message update"),
        "feed_update" => Language.text("New post"),
        "feed_mention" => Language.text("Mention in a post"),
        "new" => Language.text("New event")
      }.freeze
      settings = {} unless settings.is_a?(Hash)
      @choices = DEFAULTS.dup
      DEFAULTS.each_key do |network|
        NotificationPreferences.all(network).each do |kind|
          key = Sounds.key(network, kind)
          next unless settings.key?(key)
          choice = settings[key]
          next unless choice.nil? || @events.key?(choice) || @files.valid_token?(choice)
          @choices[key] = choice&.dup&.freeze
        end
      end
      @choices.freeze
    end

    def audible?(choice, custom_without_theme: @custom_without_theme)
      return false unless choice && Configuration.volume.to_f.positive?
      Configuration.soundthemeactivation == true || (custom_without_theme && choice != "ringing" && !@events.key?(choice))
    end

    def ringtone(network)
      return unless DEFAULTS.key?(network)
      choice = @choices.fetch("#{network}_ring", "ringing")
      return unless choice
      return choice if choice == "ringing" || @events.key?(choice)
      @files.path(network, choice) || fallback(network, "ringing", notification: false)
    end

    def notification(network, group: false, kind: nil)
      return unless DEFAULTS.key?(network)
      choice = group ? @choices.fetch("#{network}_group", @choices[network]) : @choices[network]
      choice = nil if kind == "typing"
      choice = @choices.fetch(Sounds.key(network, kind), choice) if kind
      return if EltenAPI::UI.notifications_muted? || !audible?(choice)
      return choice if @events.key?(choice)
      path = @files.path(network, choice)
      return path if path
      replacement = if kind
        notification(network, group: group)
      elsif group && choice != @choices[network]
        notification(network)
      elsif Configuration.soundthemeactivation
        DEFAULTS[network]
      end
      fallback(network, replacement, notification: true, grouped: group, retry: !!kind || (group && choice != @choices[network]))
    end

    private

    def fallback(network, replacement, **fields)
      log = @host.hub&.diagnostics if @host.respond_to?(:hub)
      log&.detail(:sound_fallback, replacement ? :ok : :no_media, network: network,
        reason: :missing_file, **fields)
      replacement
    end
  end

  class SoundSettings
    include RingtonePlayback

    attr_reader :custom_option

    def initialize(host, sounds, context: nil, &restore_focus)
      @host = host
      @log, @context = host.hub&.diagnostics, context
      @files = SoundFile.new(host)
      @sounds = sounds
      @custom_option = CheckBox.new(Language.text("Play custom notification sounds and ringtones when the sound theme is disabled"),
        checked: sounds.custom_without_theme)
      @restore_focus = restore_focus
      @options = sounds.events.merge(:file => Language.text("Custom file"), nil => Language.text("Silent"))
      @group_options = { inherit: Language.text("Same as for private conversations") }.merge(@options)
      @ring_options = { inherit: Language.text("Elten ringtone") }.merge(@options)
      @event_options = { inherit: Language.text("Same as for messages in this conversation") }.merge(@options)
      @custom = sounds.choices.select { |_, value| @files.valid_token?(value) }
      @fields = {}
      @menus = {}
    end

    def for_kind(network, kind)
      key = Sounds.key(network, kind)
      return @fields[key] if @fields.key?(key)
      options = case kind
      when "private", "typing" then @options
      when "group" then @group_options
      when "ring" then @ring_options
      else @event_options
      end
      name = NotificationPreferences.label(kind, network: network)
      header = kind == "ring" ? Language.text("Ringtone. %{name}") : Language.text("Sound. %{name}")
      @menus[key] = options
      @fields[key] = build_fields(key, options, header % { name: name })
    end

    def values
      choices = @sounds.choices.dup
      @fields.each_key do |key|
        choice = selected(key)
        if choice == :inherit || (choice.nil? && key.end_with?("_typing") && !@sounds.choices.key?(key))
          choices.delete(key)
        else
          choices[key] = choice
        end
      end
      choices
    end

    def save(active = nil)
      choices = values
      choices.each do |key, choice|
        next unless choice == :file || (@files.valid_token?(choice) && !@files.path(network_for(key), choice))
        if active && !active.include?(key)
          @log&.detail(:sound_store, :skipped, network: network_for(key), active: false, reason: :missing_file)
          @sounds.choices.key?(key) ? choices[key] = @sounds.choices[key] : choices.delete(key)
        else
          @log&.detail(:sound_store, :missing, network: network_for(key), active: true, reason: :missing_file)
          missing_file(key)
          return nil
        end
      end
      choices.each do |key, choice|
        next if choice.nil? || @sounds.events.key?(choice) || @files.valid_token?(choice)
        choices[key] = @files.store(network_for(key), choice)
      end
      @custom.merge!(choices.select { |_, choice| @files.valid_token?(choice) })
      choices
    end

    private

    def network_for(key)
      key.partition("_").first
    end

    def selected(key)
      options = @menus.fetch(key)
      choice = options.keys.fetch(@fields.fetch(key).first.index)
      choice == :file ? @custom.fetch(key, :file) : choice
    end

    def build_fields(key, options, header)
      fallback = options.key?(:inherit) ? :inherit : nil
      choice = @custom.key?(key) ? :file : @sounds.choices.fetch(key, fallback)
      list = ListBox.new(options.values, header: header, index: options.keys.index(choice), quiet: true)
      network = network_for(key)
      list.on(:move) { @log&.detail(:settings_change, :changed, context: @context, network: network, setting: :sounds) }
      pick = Button.new(pick_label(key))
      pick.on(:press) do
        sound_action(network, :sound_select) do
          bytes = @files.pick
          if bytes
            @custom[key] = bytes
            list.index = options.keys.index(:file)
          end
          @log&.detail(:sound_select, bytes ? :ok : :cancelled)
        end
        @restore_focus&.call
      end
      preview = Button.new(key.end_with?("_ring") ? Language.text("Preview ringtone") : Language.text("Preview sound"))
      preview.on(:press) { sound_action(network, :sound_preview) { preview_choice(key) } }
      [list, pick, preview]
    end

    def sound_action(network, point, &block)
      return yield unless @log
      current = @context
      @log.detail(point, :start, context: @context, network: network) { |context| current = context }
      @log.with_context(current, &block)
    rescue StandardError => e
      @log.detail(point, @log.trace_error(e), context: @context, network: network, error: e)
      raise
    end

    def preview_choice(key)
      network = network_for(key)
      ring = key.end_with?("_ring")
      choice = selected(key)
      choice = "ringing" if ring && choice == :inherit
      if choice == :inherit
        @log&.detail(:sound_preview, :pending, phase: :retry)
        base = key.end_with?("_group_reaction") ? "group" : "private"
        for_kind(network, base)
        return preview_choice(Sounds.key(network, base))
      end
      return skip_preview(:disabled, Language.text("Silent notifications selected.")) if choice.nil?
      return missing_preview(key) if choice == :file
      return skip_preview(:muted, Sounds.mute_status) if ring ? EltenAPI::UI.calls_muted? : EltenAPI::UI.notifications_muted?
      unless @sounds.audible?(choice, custom_without_theme: @custom_option.checked)
        return skip_preview(:no_volume, Language.text("Notification sounds are muted in Elten.")) unless Configuration.volume.to_f.positive?
        return skip_preview(:theme_disabled, Language.text("Elten's sound theme is disabled."))
      end
      return preview_ringtone(key, choice) if ring
      if choice == "ringing" || @sounds.events.key?(choice)
        play_sound(choice)
      elsif @files.valid_token?(choice)
        path = @files.path(network, choice)
        return missing_preview(key) unless path
        play_sound(path)
      elsif !@files.preview(choice)
        return alert(Language.text("Could not play the sound."))
      end
      @log&.detail(:sound_preview, :queued, notification: true)
    end

    def skip_preview(reason, message)
      @log&.detail(:sound_preview, :skipped, reason: reason)
      alert(message)
    end

    def missing_preview(key)
      @log&.detail(:sound_preview, :missing, reason: :missing_file)
      missing_file(key)
    end

    def preview_ringtone(key, choice)
      volume = ringtone_level
      return skip_preview(:no_volume, Language.text("The ringtone is muted in Elten.")) unless volume.positive?
      if @files.valid_token?(choice)
        choice = @files.path(network_for(key), choice)
        return missing_preview(key) unless choice
      elsif choice != "ringing" && !@sounds.events.key?(choice)
        # A newly picked, validated clip has not been stored yet.
        stream = choice
      end
      sound = ringtone_player(choice, @sounds, preview: true, stream: stream)
      raise Failure.new(:unavailable) unless sound.opened?
      sound.volume = volume
      @host.sound_pool.play(sound)
      sound = nil
      @log&.detail(:sound_preview, :queued, notification: false)
    rescue StandardError => e
      @log&.detail(:sound_preview, :open_failed, notification: false, error: e)
      alert(Language.text("Could not play the ringtone."))
    ensure
      sound&.close
    end

    def pick_label(key)
      return Language.text("Select a ringtone file") if key.end_with?("_ring")
      return Language.text("Select a sound file for groups") if key.end_with?("_group")
      Language.text("Select a sound file")
    end

    def missing_file(key)
      network, _, kind = key.partition("_")
      type = NotificationPreferences.label(kind.empty? ? "private" : kind, network: network)
      alert(Language.text("%{name}. %{type}. Sound file missing. Use the “%{button}” button or change the notification sound.") %
        { name: NETWORKS.fetch(network), type: type, button: pick_label(key) })
    end
  end
end
