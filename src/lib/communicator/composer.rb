module Communicator
  class Composer < EditBox
    include ComposerEdits
    attr_writer :message_options

    def initialize(header = "", text: "", **options)
      super
      if text.end_with?("\n") && !self.text.end_with?("\n")
        text_replace!(0, text_len, text.delete("\r"), true)
        self.index = self.check = text_len
      end
      bind_context do |menu|
        @message_options&.call(menu)
        next if flags.anybits?(EditBox::Flags::ReadOnly)
        menu.submenu(Language.text("Insert emoji")) do |items|
          emoji_names.each do |emoji, name|
            items.option(name, emoji) { |symbol| insert_emoji(symbol) }
          end
        end
      end
    end

    # Keep one trace per draft. Focus and change are independent native events.
    def trace_draft(log, network, action: :message_send, surface: :composer, &changed)
      @draft_log = log
      @draft_fields = { network: network, action: action, surface: surface }
      @draft_empty = text_len.zero?
      @draft_changed = false
      draft_event(:ready, reason: :initial, restored: !@draft_empty && action == :message_send)
      on(:focus) { draft_focus(true) }
      on(:blur) { draft_focus(false) }
      on(:change) do
        empty = text_len.zero?
        if !@draft_reset && (empty != @draft_empty || !@draft_changed)
          @draft_empty = empty
          @draft_changed = true
          draft_event(:changed, reason: empty ? :cleared : nil)
        end
        changed&.call
      end
    end

    def with_draft_trace(&block)
      return yield unless @draft_log && @draft_context
      @draft_log.with_context(@draft_context, &block)
    end

    def reset_after_send(reason: :sent)
      flush_edits
      @draft_reset = true
      set_text("")
      @undo&.clear
      @redo&.clear
      @origtext = ""
      if @draft_log
        @draft_changed = false
        @draft_empty = true
        draft_event(:completed, reason: reason)
        @draft_context = nil
      end
    rescue StandardError => e
      edit_detail(@draft_log.trace_error(e), :reset, error: e, edit_issue: :exception) if @draft_log
      raise
    ensure
      @draft_reset = false
    end

    def message_text
      flush_edits
      text.gsub(/\r\n?/, "\n")
    end

    def tips
      return super if flags.anybits?(EditBox::Flags::ReadOnly)
      super + [Communicator.composer_shortcuts]
    end

    def editupdate
      return if key_pressed?(:key_enter) && !keyboard_binding_pressed?([:enter, :shift_optional], first: true) &&
        !main_shortcut_pressed?(:enter, first: true)
      super
    end

    private

    def draft_event(result, **fields)
      @draft_log.detail(:draft_state, result, context: Diagnostics.current || @draft_context,
        **@draft_fields, empty: @draft_empty, changed: @draft_changed, **fields) { |context| @draft_context ||= context }
    end

    def draft_focus(focused)
      flush_edits unless focused
      return if @draft_focused == focused
      @draft_focused = focused
      @draft_log.detail(:composer_focus, :ok, context: @draft_context, **@draft_fields,
        focused: focused, empty: text_len.zero?)
    end

    def emoji_names
      @emoji_names ||= {
        "🙂" => Language.text("Smile"), "😀" => Language.text("Grin"), "😉" => Language.text("Wink"),
        "😂" => Language.text("Tears of joy"), "😍" => Language.text("Heart eyes"), "😘" => Language.text("Kiss"),
        "🤗" => Language.text("Hug"), "🤔" => Language.text("Thinking"), "😮" => Language.text("Surprised"),
        "😢" => Language.text("Sad"), "😭" => Language.text("Crying"), "😡" => Language.text("Angry"),
        "❤️" => Language.text("Red heart"), "💔" => Language.text("Broken heart"), "👍" => Language.text("Thumbs up"),
        "👎" => Language.text("Thumbs down"), "👏" => Language.text("Clapping hands"), "👋" => Language.text("Waving hand"),
        "🙏" => Language.text("Folded hands"), "🎉" => Language.text("Confetti"), "🎂" => Language.text("Birthday cake")
      }.freeze
    end

    def insert_emoji(emoji)
      observe_edit(:emoji) do |edit|
        if max_length && max_length >= 0 && text_len - get_check(true).length + emoji.length > max_length
          edit.issue = :limit if edit
          next alert(Language.text("There is no room for this emoji. Shorten the message."))
        end
        einsert(emoji)
      end
    end

    def remember_last_edit(_edit)
      nil
    end
  end
end
