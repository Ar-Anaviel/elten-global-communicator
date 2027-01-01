module Communicator
  module MediaStorageSettings
    LIMITS = [0, 100, 500, 1000, 2000, 5000, 10_000, 20_000].map { |mb| mb * 1_000_000 }.freeze
    DAYS = [1, 3, 7, 14, 30, 90].freeze

    def self.settings(raw)
      raw = {} unless raw.is_a?(Hash)
      limit, days = raw.values_at("limit_bytes", "days")
      { "limit_bytes" => LIMITS.include?(limit) && limit.is_a?(Integer) ? limit : 2_000_000_000,
        "days" => DAYS.include?(days) && days.is_a?(Integer) ? days : 7 }.freeze
    end

    private

    def media_storage_fields
      options = @hub.media_storage
      limits = LIMITS.map { |bytes| bytes.zero? ? Language.text("Do not store") : MediaSize.text(bytes) }
      @media_limit = choice(Language.text("Maximum storage for media"), LIMITS.index(options["limit_bytes"]), limits)
      @media_days = choice(Language.text("Keep unused media for"), DAYS.index(options["days"]),
        DAYS.map { |days| days == 1 ? Language.text("1 day") : Language.text("%{count} days") % { count: days } })
      @media_usage = EditBox.new(Language.text("Storage used"), text: "", type: EditBox::Flags::ReadOnly, detect_text_links: false)
      clear = Button.new(Language.text("Clear cache"))
      clear.on(:press) { clear_media_cache }
      [@media_limit, @media_days, @media_usage, clear]
    end

    def media_storage_values
      { "limit_bytes" => LIMITS.fetch(@media_limit.index), "days" => DAYS.fetch(@media_days.index) }
    end

    def close_usage_task
      @usage_task&.close
      @usage_task = nil
    end

    def refresh_media_usage
      close_usage_task
      return unless @form.fields.include?(@media_usage) && current?
      @media_usage.set_text(Language.text("Calculating…"))
      cache = @hub.media_cache
      @usage_task = DiagnosticWorker.start(:media_size, context: @form_trace, timeout: 30) { cache.size }
      update_media_usage
    rescue StandardError => e
      usage_error(e)
    end

    def update_media_usage
      return unless @usage_task&.done?
      outcome = @usage_task.take
      close_usage_task
      raise outcome.error if outcome&.error
      bytes = outcome&.value
      raise IOError unless bytes.is_a?(Integer) && bytes >= 0
      show_media_usage(MediaSize.text(bytes))
    rescue StandardError => e
      usage_error(e)
    end

    def usage_error(error)
      close_usage_task
      @log.detail(:settings_page, @log.trace_error(error), context: @form_trace, section: :media_storage,
        job: :media_size, error: error, handled: true)
      show_media_usage(Language.text("Could not calculate the storage used."))
    end

    def show_media_usage(text)
      @media_usage.set_text(text)
      @form.focus if @form.fields[@form.index].equal?(@media_usage)
    end

    def clear_media_cache
      return unless current?
      prompt = Language.text("Clear the media cache? This will leave your messages in each messaging service and any files you saved yourself intact.")
      return unless confirm_change(:media_clear, prompt) && current?
      close_usage_task
      cache = @hub.media_cache
      cleared = DiagnosticTask.run(:media_clear, context: @form_trace, title: Language.text("Clearing the cache"),
        cancellable: false, cancellation_token: EltenAPI::Tasks::CancellationToken.new) { cache.clear }
      return unless current?
      @log.detail(:settings_apply, cleared ? :ok : :storage, context: @form_trace, section: :media_storage,
        job: :media_clear, applied: !!cleared)
      refresh_media_usage
      alert(cleared ? Language.text("Cache cleared.") : Language.text("Could not remove all files from the cache."))
    rescue StandardError => e
      @log.detail(:settings_apply, @log.trace_error(e), context: @form_trace, section: :media_storage,
        job: :media_clear, error: e, handled: true)
      return unless current?
      refresh_media_usage
      alert(Language.text("Could not clear the cache."))
    end
  end
end
