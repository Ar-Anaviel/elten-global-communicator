# frozen_string_literal: true

module Communicator
  # A single EditBox command may call both edelete and einsert. Observe the
  # outer command once. Never retain arguments, clipboard data or positions.
  module ComposerEdits
    Edit = Struct.new(:operation, :inserted, :deleted, :issue, :error, :after_delete)
    BATCH_LIMIT = 64

    def einsert(value, *args)
      return super unless @draft_log
      observe_edit(:insert) do |edit|
        before = text_len
        empty = value.respond_to?(:empty?) && value.empty?
        begin
          super
        ensure
          # A selection may have been removed before a length check failed.
          previous = edit.after_delete || before
          edit.inserted = text_len > previous
          if empty
            edit.issue ||= :empty_input
          elsif !edit.inserted && max_length && max_length >= 0 && value.is_a?(String) && previous + value.length > max_length
            edit.issue ||= :limit
          end
        end
      end
    end

    def edelete(*args)
      return super unless @draft_log
      observe_edit(:delete) do |edit|
        before = text_len
        begin
          super
        ensure
          edit.after_delete = text_len
          edit.deleted = edit.after_delete < before
        end
      end
    end

    # Elten 3.0.6 RC 1 catches this exception in edelete and still sends
    # :delete and :change. Preserve the failure before that conversion.
    def text_replace!(...)
      super
    rescue StandardError => e
      @current_edit.error = e if @current_edit
      raise
    end

    def copy = observe_edit(:copy) { super }
    def paste = observe_edit(:paste) { super }
    def cut = observe_edit(:cut) { super }
    def eundo = observe_edit(:undo) { super }
    def eredo = observe_edit(:redo) { super }

    def flush_edits
      counts, @edit_counts = @edit_counts, nil
      return unless counts
      edit_detail(:ok, :batch, **counts)
    end

    private

    def observe_edit(operation)
      return yield @current_edit if !@draft_log || @current_edit
      if @draft_context && @draft_context.epoch != @draft_log.epoch
        @edit_counts = @draft_context = nil
        @draft_changed = false
        @draft_empty = text_len.zero?
        draft_event(:ready, reason: :reset)
      end
      flush_edits unless operation == :insert || operation == :delete
      edit = @current_edit = Edit.new(operation, false, false)
      edit.issue = :no_selection if operation == :cut && index == check
      edit.issue = :history_empty if (operation == :undo && @undo&.empty?) || (operation == :redo && @redo&.empty?)
      begin
        yield edit
      rescue StandardError => e
        edit.error ||= e
        raise
      ensure
        @current_edit = nil
        report_edit(edit)
      end
    end

    def report_edit(edit)
      operation = edit.operation
      operation = :replace if operation == :insert && edit.deleted
      applied = edit.inserted || edit.deleted
      if edit.error
        result = @draft_log.trace_error(edit.error)
        edit.issue = :exception
      elsif operation == :copy || (operation == :cut && edit.issue == :no_selection)
        # Native EditBox also copies the whole draft without a selection.
        # Completion here describes the command, not the clipboard contents.
        result = :completed
      elsif edit.deleted && !edit.inserted && %i[replace paste emoji].include?(operation)
        result = :partial
        edit.issue ||= :no_effect
      elsif !applied
        result = :skipped
        edit.issue ||= :no_effect
      elsif %i[insert delete replace].include?(operation)
        counts = @edit_counts ||= { inserts: 0, deletions: 0, replacements: 0, total: 0 }
        counts[:total] += 1
        counts[:inserts] += 1 if operation == :insert
        counts[:deletions] += 1 if operation == :delete
        counts[:replacements] += 1 if operation == :replace
        flush_edits if counts[:total] >= BATCH_LIMIT
        return
      else
        result = :ok
      end
      flush_edits
      edit_detail(result, operation, edit_issue: edit.issue, error: edit.error, inserted: edit.inserted,
        deleted: edit.deleted, changed: applied)
    end

    def edit_detail(result, operation, **fields)
      @draft_log.detail(:composer_edit, result, context: @draft_context, **@draft_fields, edit_op: operation, **fields)
    end
  end
end
