# frozen_string_literal: true

require "uri"

module Communicator
  module MessageLinks
    # Match the entire address before inspecting its host. A URL embedded
    # in another link's query is not a second destination.
    LINK_START = %r{(?:https?://|www\.|(?:(?:m\.|music\.)?youtube(?:-nocookie)?\.com|youtu\.be)/)}i
    WEB_LINK = /(?<![\p{L}\d_.\/@=?-])\*?#{LINK_START}[^[:space:]<>"“”„«»]+/

    private

    def same_content?(before, current)
      current && before.deleted == current.deleted && before.id == current.id && before.mine == current.mine && before.time == current.time &&
        before.text == current.text && before.attachment == current.attachment &&
        before.media_revision == current.media_revision
    end

    def message_links(text)
      return [] if text.nil? || !text.valid_encoding?
      links = []
      text.scan(WEB_LINK) do
        raw = Regexp.last_match[0]
        raw = raw[1..].delete_suffix("*") if raw.start_with?("*")
        # Two pasted links may be separated only by punctuation. Do not
        # split a redirect URL or a parameter inside the query or fragment.
        path, tail = raw.split(/(?=[?#])/, 2)
        parts = path.split(/[,;](?=#{LINK_START})/)
        parts.last << tail if tail
        parts.each do |part|
          url = web_link(part)
          links << url if url
        end
      end
      links.uniq
    end

    def web_link(raw)
      return if raw.match?(/[\\\p{Cc}\p{Cf}]/)
      url = raw.sub(/[.,;:!?'’…]+\z/, "")
      # Keep balanced parentheses in paths such as Wikipedia article names.
      { ")" => "(", "]" => "[" }.each do |closer, opener|
        next unless url.end_with?(closer)
        excess = url.count(closer) - url.count(opener)
        url = url[0...-excess] if excess.positive? && url.end_with?(closer * excess)
      end
      url = "https://#{url}" unless url.match?(%r{\Ahttps?://}i)
      uri = web_uri(url)
      return unless uri.is_a?(URI::HTTP) && uri.host && !uri.userinfo && uri.port.between?(1, 65_535)
      return if uri.host.start_with?(".") || uri.host.include?("..")
      return if raw.match?(/\Awww\./i) && uri.host.count(".") < 2
      url
    rescue URI::Error, ArgumentError
      nil
    end

    # Ruby URI parses ASCII. Keep the original spelling for speech and
    # the browser, including non-ASCII text, query strings and fragments.
    def web_uri(url)
      URI.parse(url.gsub(/[^\x00-\x7f]+/) { |part| URI.encode_uri_component(part) })
    end

    def media_registry
      ::MediaFinders if defined?(::MediaFinders)
    end

    def update_linked_media(item, source:, index:, fallback: 0)
      return if @link_item.equal?(item) || (@link_item && same_content?(@link_item, item))
      close_link_check
      @link_item, @link_source = item, source
      @media_index, @media_fallback = index, fallback
      @message_urls = item ? message_links(item.text) : []
      registry = media_registry
      @media_pending = copyable?(item) && registry.respond_to?(:button) &&
        (!registry.respond_to?(:list) || !registry.list.empty?)
      if @media_pending && !source.respond_to?(:copyable_message) && current_media_message?(item)
        show_message_media
      else
        replace_link_fields(nil, @message_urls)
      end
    end

    def close_link_check
      @media_pending = false
      @link_context = nil
      task, @link_check = @link_check, nil
      task&.cancel
      task&.close
    end

    def refresh_linked_media
      # Elten replaces its button with nil if the finder has no results.
      # Restore the original addresses without asking that finder again.
      if @media_slot && !@form.fields[@media_index]
        replace_link_fields(nil, @message_urls)
      end
      return unless @media_pending && current_media_message?(@link_item)
      return if @link_source.respond_to?(:copyable_message) && !media_copy_allowed?
      show_message_media
    end

    # Telegram and Beeper expose copy restrictions separately from history.
    # Wait for the next form tick before checking them, off the UI thread.
    def media_copy_allowed?
      item, source, chat = @link_item, @link_source, @chat
      log = @hub.diagnostics
      unless @link_check
        unless @link_context
          log.detail(:media_validate, :start, network: chat.account.network, surface: link_surface,
            context: nil, trigger: :automatic) { |context| @link_context = context }
        end
        @link_check = DiagnosticWorker.start(:media_permissions, context: @link_context, timeout: 20) do |token|
          source.copyable_message(chat, item.id, token, forwarding: false)
        end
      end
      return unless @link_check&.done?
      task, @link_check = @link_check, nil
      begin
        result = task.take
      ensure
        task.close
      end
      raise result.error if result&.error
      raise Failure.new(:unavailable) unless same_content?(item, result&.value) && current_media_message?(item)
      log.detail(:media_validate, :ok, context: @link_context, network: chat.account.network, surface: link_surface)
      true
    rescue EltenAPI::Tasks::Busy
      false
    rescue StandardError => error
      @media_pending = false
      log.detail(:media_validate, log.trace_error(error), network: chat.account.network,
        context: @link_context, surface: link_surface, error: error)
      false
    end

    def show_message_media
      @media_pending = false
      registry, item, form, urls = media_registry, @link_item, @form, @message_urls
      button = registry.button(item.text.dup, fallback: @media_fallback) { form }
      return unless item.equal?(@link_item)
      if button
        urls = urls.reject { |url| item.text == url || registry.possible_media?(url.dup) }
      end
      return unless item.equal?(@link_item)
      unless current_media_message?(item)
        @media_pending = true
        return replace_link_fields(nil, @message_urls)
      end
      replace_link_fields(button, urls)
      if button || !urls.empty?
        @hub.diagnostics.detail(:media_recognise, button ? :ok : :no_media, network: @chat.account.network,
          context: @link_context, surface: link_surface, trigger: :automatic, count: urls.size)
      end
    rescue StandardError, LoadError => error
      @hub.diagnostics.detail(:media_recognise, :error, network: @chat.account.network, error: error)
      replace_link_fields(nil, @message_urls) if item.equal?(@link_item)
    end

    def reading_link?
      (@link_list && @form.fields[@form.index].equal?(@link_list)) || (@media_slot && @form.index == @media_index)
    end

    def replace_link_fields(button, urls)
      return if !button && !@media_slot && !@link_list && urls.empty?
      # A completed permission check must not move the cursor on a plain link.
      keep_list = @link_list && @listed_item.equal?(@link_item) && urls.include?(@link_list.options[@link_list.index])
      @link_list.update_options(urls, keys: urls) if keep_list && @link_list.options != urls
      return if keep_list && !button && !@media_slot
      fields = @form.fields.dup
      restore = reading_link? && @media_fallback != 0 && !(keep_list && fields[@form.index].equal?(@link_list))
      @form.index = fields[@media_fallback] if restore
      fields.delete(@link_list) if @link_list
      # MediaFinders owns this slot even after it replaces the button.
      fields.delete_at(@media_index) if @media_slot
      @media_slot = !button.nil?
      @link_list = urls.empty? ? nil : message_link_list(@link_item, urls) unless keep_list
      @listed_item = @link_list && @link_item
      fields.insert(@media_index, *[button, @link_list].compact)
      @form.replace_fields(fields, fallback: :first)
      @form.focus if restore
    end

    def message_link_list(item, urls)
      list = ListBox.new(urls, header: Language.text("Links"), keys: urls, index: 0, quiet: true)
      list.extend(MessagePresentation)
      list.add_tip(Language.text("Enter opens the selected link in your default browser."))
      list.on(:select) do
        url = list.options[list.index] if list.index >= 0
        open_message_link(url, network: @chat.account.network, surface: link_surface) { verify_link(item, list) } if url
      end
      list.bind_context { |menu| link_menu(menu, list, item, list.options) if @link_list.equal?(list) }
      list
    end

    def open_message_link(url, network:, surface:)
      @hub.diagnostics.action(:message_link, network: network, surface: surface, trigger: :enter) do
        yield
        raise Failure.new(:unavailable) unless Communicator.foreground?
        raise Failure.new(:browser) unless platform_open_url(url)
      end
    rescue Failure => e
      alert(@view.error_text(e.reason)) if Communicator.foreground?
    rescue StandardError
      alert(Language.text("Could not open the link.")) if Communicator.foreground?
    end
  end
end
