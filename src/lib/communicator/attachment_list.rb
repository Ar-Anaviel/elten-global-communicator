# frozen_string_literal: true

module Communicator
  # The tree owns navigation and previews. This form owns the pending items
  # and their optional caption, separately from the conversation draft.
  class AttachmentList
    attr_reader :queue, :warning

    def initialize(chat, kind, polls, hub)
      @kind, @hub = kind, hub
      @network = chat.account.network
      @queue = []
      @add_label = Language.text("Add a new file")
      @limit = kind == :document ? ThreadBatch::DOCUMENT_LIMIT : MediaAlbum::LIMITS[hub.direct_network(chat)]
      @list = ListBox.new([], header: Language.text("Ready to send"), index: 0, keys: [], empty_label: Language.text("No items"), quiet: true)
      @list.add_tip(Communicator.add_file_tip) if kind
      if kind && hub.caption_supported?(chat, kind)
        @caption = Composer.new(Language.text("Caption or message text"), type: EditBox::Flags::MultiLine,
          text: "", detect_text_links: false)
        @caption.trace_draft(hub.diagnostics, @network, action: :document_send)
      end
      @poll = Button.new(Language.text("Add a poll")) if polls
      @remove = Button.new(polls ? Language.text("Remove from queue") : Language.text("Remove file"))
      @send = Button.new(Language.text("Send"))
      @cancel = Button.new(Language.text("Cancel"))
      @form = Form.new([@list, @cancel], quiet: true)
      @form.cancel_button = @cancel
      refresh
      @form.index = @poll unless kind
    end

    def run(pick:, submit:)
      @list.on(:select) { add(@kind, pick, :select) if can_add_file? && @list.index.zero? }
      @list.bind_context do |menu|
        next unless can_add_file?
        menu.option(@add_label, nil, "n") do
          add(@kind, pick, :menu_or_shortcut) if can_add_file?
        end
      end
      @poll&.on(:press) { add(:poll, pick) if @form.fields.include?(@poll) }
      @remove.on(:press) { remove }
      @cancel.on(:press) { @form.resume unless @busy || @closed }
      @send.on(:press) { commit(submit) }
      @caption&.on(:select) { @send.press }
      @form.wait
      @sent
    ensure
      @closed = true
      @queue.clear
    end

    def caption
      text = @caption&.message_text
      text.freeze if text && !text.match?(/\A[[:space:]]*\z/)
    end

    def caption_sent(result)
      @warning = result if %i[caption_omitted caption_unconfirmed].include?(result)
      @caption.reset_after_send if @caption && !@caption.text.empty?
    end

    def focus_caption
      return unless @caption
      @form.index = @caption
      @form.focus
    end

    private

    def can_add_file?
      @add_row && !@closed && !@busy && @form.fields[@form.index].equal?(@list)
    end

    def refresh
      files = @queue.grep(Document)
      @add_row = @kind && (!@limit || files.size < @limit)
      labels = Document.selection_labels(files).each
      rows = @queue.map do |item|
        if item.is_a?(Document)
          labels.next
        else
          Language.text("Poll. %{question}") % { question: item.question }
        end
      end
      keys = @queue.map(&:object_id)
      if @add_row
        rows.unshift(@add_label)
        keys.unshift(:add)
      end
      @list.header = @queue.empty? ? Language.text("Ready to send") : Language.text("Ready to send. Number of items. %{count}.") % { count: @queue.size }
      @list.update_options(rows, keys: keys)
      fields = [@list, @caption].compact
      fields << @poll if @poll && @queue.grep(Poll).size < ThreadBatch::POLL_LIMIT
      fields.concat([@remove, @send]) unless @queue.empty?
      @form.replace_fields(fields << @cancel)
    end

    def focus_list(index)
      @list.index = index unless @list.options.empty?
      @form.index = @list
      @form.focus
    end

    def add(kind, pick, trigger = :button)
      return if @busy || @closed
      begin
        @busy = true
        item = pick.call(kind)
        return unless item
        @queue << item
        detail(:queued, kind, trigger)
        refresh
        focus_list(@add_row && kind != :poll ? 0 : @list.options.length - 1)
      ensure
        @busy = false
      end
    end

    def remove
      return if @busy || @closed || @queue.empty?
      index = @list.index - (@add_row ? 1 : 0)
      if index.negative?
        focus_list(1)
        return alert(Language.text("Select an item to remove."))
      end
      item = @queue.delete_at(index)
      return unless item
      detail(:cancelled, item.is_a?(Document) ? @kind : :poll)
      refresh
      focus_list([index + (@add_row ? 1 : 0), @list.options.length - 1].min)
    end

    def commit(submit)
      return if @busy || @closed
      return alert(Language.text("Add a file first.")) if @queue.empty?
      begin
        @busy = true
        size_before = @queue.size
        @sent = submit.call(self)
        if @sent || @queue.empty?
          @form.resume
        elsif @queue.size != size_before
          refresh
          focus_list(0)
        end
      ensure
        @busy = false
      end
    end

    def detail(result, kind, trigger = :button)
      @hub.diagnostics.detail(:file_selection, result, network: @network, queue_depth: @queue.size, kind: kind,
        trigger: trigger)
    end
  end
end
