# frozen_string_literal: true

class ComposerEditsTest < Minitest::Test
  include Communicator

  # Match EditBox's nested operations without reading the system clipboard,
  # invoking speech or relying on the host's internal text representation.
  class Editor < Communicator::Composer
    prepend Communicator::ComposerEdits
    attr_accessor :paste_value, :failure

    def initialize(log, surface: :composer, action: :message_send, network: :whatsapp, limit: -1)
      super("Editor", text: +"", type: Communicator::EditBox::Flags::MultiLine, max_length: limit)
      @undo, @redo = [], []
      trace_draft(log, network, surface: surface, action: action)
    end

    def einsert(value, position = index, remember = true)
      if remember && index != check
        position, last = [index, check].minmax
        edelete(position, last - 1)
      end
      return if max_length >= 0 && text_len + value.length > max_length
      @undo << [position, value] if remember
      @text.insert(position, value)
      @index = @check = position + value.length
      trigger(:change)
      :inserted
    end

    def edelete(first, last)
      begin
        text_replace!(first, last, "")
      rescue StandardError
        # Native Elten sends :change even after a failed text replacement.
      end
      @index = @check = first
      trigger(:change)
    end

    def text_replace!(first, last, value)
      raise failure if failure
      @text[first..last] = value
    end

    def copy
      raise failure if failure
      :copied
    end

    def cut
      first, last = [index, check].minmax
      edelete(first, last - 1) if first < last
    end

    def paste
      raise failure if failure
      einsert(paste_value)
    end

    def eundo
      return if @undo.empty?
      pos, value = @undo.pop
      edelete(pos, pos + value.length - 1)
      @redo << [pos, value]
    end

    def eredo
      return if @redo.empty?
      pos, value = @redo.pop
      einsert(value, pos, false)
      @undo << [pos, value]
    end
  end

  def setup
    @log = Diagnostics.new
    @editor = Editor.new(@log)
  end

  def edits
    @log.report.lines.grep(/point=composer_edit /).reverse
  end

  def test_composer_shortcuts_and_undo_do_not_expose_the_last_private_edit
    submissions = []
    @editor.on(:select) { submissions << @editor.message_text }
    @editor.einsert("Private draft")
    @editor.enter(0x10)
    assert_equal "Private draft\n", @editor.text
    @editor.eundo
    @editor.enter(0x12)
    @editor.enter(0x11)
    assert_equal ["Private draft"], submissions
    assert_nil @editor.send(:remember_last_edit, @editor)
    other = Editor.new(@log)
    other.eundo
    assert_empty other.text
    refute_includes @log.report, "Private draft"
  end

  def test_typing_is_batched_and_separate_from_typing_indicators
    63.times do
      assert_equal :inserted, @editor.einsert("a")
      @editor.with_draft_trace { nil }
    end
    assert_empty edits
    @editor.edelete(0, 0)
    assert_match(/edit_op=batch inserts=63 deletions=1 replacements=0 total=64/, edits.fetch(0))
    @editor.check = 2
    @editor.einsert("private-edit")
    @editor.trigger(:blur)
    @editor.flush_edits
    assert_equal 2, edits.size
    assert_includes edits.last, "replacements=1"
    refute_includes @log.report, "private-edit"
  end

  def test_nested_commands_preserve_results_and_never_report_clipboard_content
    @editor.paste_value = "unique-clipboard"
    assert_equal :inserted, @editor.paste
    @editor.eundo
    assert_empty @editor.text
    @editor.eredo
    assert_equal @editor.paste_value, @editor.text
    @editor.check = 0
    @editor.paste_value = "second-private-paste"
    @editor.paste
    @editor.check = 0
    @editor.cut
    assert_empty @editor.text
    assert_equal %w[paste undo redo paste cut], edits.map { |line| line[/edit_op=(\w+)/, 1] }
    assert_match(/inserted=true deleted=true/, edits.fetch(3))
    assert_equal 1, edits.map { |line| line[/trace=(\S+)/, 1] }.uniq.size
    refute_match(/unique-clipboard|second-private-paste/, @log.report)
  end

  def test_copy_reports_native_completion_or_failure_without_reading_the_clipboard
    @editor.einsert("private-selection")
    assert_equal :copied, @editor.copy
    assert_match(/result=completed point=composer_edit .*edit_op=copy .*changed=false/, edits.last)
    @editor.failure = IOError.new("private-host-error")
    assert_same @editor.failure, assert_raises(IOError) { @editor.copy }
    assert_match(/result=error .*edit_op=copy .*exception=IOError/, edits.last)
    refute_includes @log.report, "private-"
  end

  def test_empty_commands_and_partial_replacement_are_distinct
    @editor.eundo
    @editor.eredo
    @editor.cut
    @editor.paste_value = ""
    @editor.paste
    assert_equal %w[history_empty history_empty no_selection empty_input], edits.map { |s| s[/edit_issue=(\w+)/, 1] }
    editor = Editor.new(@log, limit: 3)
    editor.einsert("abc")
    editor.check = 0
    editor.paste_value = "a-private-value"
    editor.paste
    assert_match(/result=partial point=composer_edit .*edit_op=paste edit_issue=limit inserted=false deleted=true/, edits.last)
    refute_includes @log.report, editor.paste_value
  end

  def test_swallowed_delete_error_and_propagated_paste_exception
    @editor.einsert("private-original")
    @editor.failure = IOError.new("private-details")
    @editor.edelete(0, 2)
    assert_equal "private-original", @editor.text
    assert_match(/result=error .*edit_op=delete .*changed=false .*exception=IOError/, edits.last)
    assert_same @editor.failure, assert_raises(IOError) { @editor.paste }
    assert_match(/result=error .*edit_op=paste .*exception=IOError/, edits.last)
    refute_match(/private-original|private-details/, @log.report)
  end

  def test_drafts_do_not_share_edits_and_flush_on_submit
    another = Editor.new(@log, surface: :call, network: :messenger)
    first = Editor.new(@log, action: :new_chat, network: :telegram)
    another.einsert("call-text")
    first.einsert("first-text")
    @editor.einsert("regular-text")
    assert_equal "first-text", first.message_text
    another.reset_after_send
    @editor.trigger(:blur)
    assert_equal %w[telegram messenger whatsapp], edits.map { |s| s[/module=(\w+)/, 1] }
    assert_equal 3, edits.map { |s| s[/trace=(\S+)/, 1] }.uniq.size
    assert_includes edits.first, "action=new_chat"
    assert_includes edits.fetch(1), "surface=call"
    refute_match(/call-text|first-text|regular-text/, @log.report)
  end

  def test_real_composer_uses_shared_trace_and_clearing_drops_pending_batch
    editor = Composer.new("test", text: +"", type: EditBox::Flags::MultiLine)
    editor.trace_draft(@log, :messenger, action: :message_edit)
    editor.einsert("unchanged-behaviour")
    assert_equal "unchanged-behaviour", editor.message_text
    assert_match(/action=message_edit .*edit_op=batch inserts=1/, edits.first)
    editor.einsert("old")
    @log.clear
    editor.flush_edits
    assert_empty edits
    editor.einsert("new")
    editor.flush_edits
    assert_match(/edit_op=batch inserts=1/, edits.fetch(0))
    assert_includes @log.report, "reason=reset"
  end

  def test_clear_while_typing_forgets_the_batch_but_not_future_commands
    @editor.einsert("old")
    @log.clear
    @editor.einsert("new")
    @editor.paste_value = "-private-paste"
    @editor.paste
    assert_equal 2, edits.length
    assert_includes edits.first, "inserts=1"
    assert_includes edits.last, "edit_op=paste"
    assert_equal 1, edits.map { |line| line[/trace=(\S+)/, 1] }.uniq.size
  end
end
