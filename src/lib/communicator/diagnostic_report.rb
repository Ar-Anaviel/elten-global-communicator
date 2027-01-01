module Communicator
  class DiagnosticReport
    FILE_NAME = "EGK-dziennik.txt".freeze
    TRIAL_NAME = "EGK-proba.txt".freeze

    # Form runs timers *after* the focused control handles keys, including
    # EditBox's own copy command. Check before dispatching that input.
    module SessionGuard
      attr_writer :check_log_session

      def update
        super if @check_log_session.call
      end
    end
    private_constant :SessionGuard

    def initialize(host)
      @host, @hub = host, host.hub
    end

    include FormChoices

    def run
      @version = @hub.session_revision
      @log = @hub.diagnostics
      @previous = false
      @network = nil
      @minimum = nil
      @overview = false
      @preview = EditBox.new(Language.text("EGK technical log"), type: EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly,
        text: snapshot.dup, detect_text_links: false)
      save = Button.new(Language.text("Save the visible log to a text file"))
      copy = Button.new(Language.text("Copy the visible log"))
      single = Button.new(Language.text("Copy the trace of the operation on the current line"))
      last = Button.new(Language.text("Go to the latest error"))
      refresh = Button.new(Language.text("Refresh"))
      switch = Button.new(Language.text("Previous log"))
      filter = Button.new(Language.text("Filter by messaging service"))
      level = Button.new(Language.text("Logging level for the rest of this session"))
      problem = Button.new(Language.text("Copy the trace of the latest error or warning from both logs"))
      mark = Button.new(Language.text("Mark the start of a test now"))
      fragment = Button.new(Language.text("Copy all entries from all modules since the start of the test"))
      minimum = Button.new(Language.text("Filter the view by level"))
      overview = Button.new(Language.text("Show a summary of errors and warnings"))
      save_trial = Button.new(Language.text("Save entries from all modules since the start of the test to a text file"))
      close = Button.new(Language.text("Close"))
      @form = Form.new([@preview, save, copy, single, last, refresh, switch, filter, level, problem,
        mark, fragment, minimum, overview, save_trial, close], quiet: true)
      @form.extend(SessionGuard).check_log_session = method(:current?)
      @form.cancel_button = close
      close.on(:press) { @form.resume }
      save.on(:press) { save_report(@text) if current? }
      copy.on(:press) { copy_report(@text) if current? }
      single.on(:press) { copy_operation if current? }
      mark.on(:press) do
        if current? && @log.mark_fragment
          alert(Language.text("Start of test marked. You can close the log, perform the action and return to the log entries during this session."))
        end
      end
      fragment.on(:press) { with_fragment { |text, warning| copy_report(text, warning) } if current? }
      save_trial.on(:press) { with_fragment { |text, warning| save_report(text, TRIAL_NAME, warning) } if current? }
      minimum.on(:press) do
        next unless current?
        choices = [nil, *TechnicalLog::LEVELS.drop(1)]
        labels = [Language.text("All recorded levels"), *choices.drop(1)]
        index = choose_index(labels, header: Language.text("Minimum level to display"), start_index: choices.index(@minimum))
        next if index < 0 || !current?
        @minimum = choices.fetch(index)
        refresh_view
      end
      overview.on(:press) do
        next unless current?
        @overview = !@overview
        overview.label = @overview ? Language.text("Return to full entries") : Language.text("Show a summary of errors and warnings")
        refresh_view
      end
      problem.on(:press) do
        next unless current?
        epoch = @snapshot_epoch
        rows = @log.last_problem(network: @network)
        next unless current?(epoch)
        if rows.empty? && partial?
          alert(Language.text("No errors or warnings match the selected filter in the available entries. Could not check both logs in full."))
        elsif rows.empty?
          alert(Language.text("No errors or warnings match the selected filter in either log."))
        else
          copy_trace(rows, epoch)
        end
      end
      last.on(:press) { last_error if current? }
      refresh.on(:press) { refresh_view(keep_position: true) if current? }
      switch.on(:press) do
        next unless current?
        @previous = !@previous
        switch.label = @previous ? Language.text("Current log") : Language.text("Previous log")
        refresh_view
      end
      filter.on(:press) do
        next unless current?
        keys = [nil, *TechnicalLog::NETWORKS]
        names = [Language.text("All"), "WhatsApp", "Messenger", "Telegram", "Beeper Desktop", "EGK"]
        index = choose_index(names, header: Language.text("Module"), start_index: keys.index(@network))
        next if index < 0 || !current?
        @network = keys.fetch(index)
        refresh_view
      end
      level.on(:press) do
        next unless current?
        options = TechnicalLog::LEVELS
        index = choose_index(options, header: Language.text("Minimum level for the rest of this session"), start_index: options.index(@log.level))
        next if index < 0 || !current?
        old = @log.level
        @log.level = options.fetch(index)
        if @log.level != old
          @log.detail(:log_level, :changed, context: nil, from_level: old.to_sym, to_level: @log.level.to_sym)
        end
        refresh_view
      end
      @form.wait if current?
    end

    private

    # A refresh after clearing the log must not authorise an export that
    # already holds rows from the previous epoch.
    def current?(epoch = nil)
      return false unless @text
      if @version == @hub.session_revision && @log.equal?(@hub.diagnostics)
        @preview.set_text(snapshot.dup) if @snapshot_epoch != @log.epoch
        return true if !epoch || epoch == @log.epoch
        alert(Language.text("The log has been cleared. Repeat the command."))
        return false
      end
      @text = nil
      @preview.set_text("")
      @form.resume
      alert(Language.text("The session has changed. Reopen the log."))
      false
    end

    def snapshot
      @snapshot_epoch = @log.epoch
      @text = build(@log).freeze
    end

    def refresh_view(keep_position: false)
      line, column = current_line if keep_position
      @preview.set_text(snapshot.dup)
      @preview.header = @previous ? Language.text("Previous EGK technical log") : Language.text("EGK technical log")
      # The newest entries are prepended. A raw offset would move the user
      # to a different operation whenever the report grew.
      offset = @preview.text.index(line) if line&.match?(/\A\d{4}-\d\d-\d\dT\S+ \w+ op=/)
      focus_preview(offset ? offset + column : 0)
    end

    def focus_preview(index)
      @preview.index = @preview.check = index
      @form.index = @preview
      @form.focus
    end

    def last_error
      offset = @preview.text.index(/^\d{4}-\d\d-\d\dT\S+ (?:ERROR|CRITICAL) /)
      return alert(Language.text("There are no errors in the available entries. This view may be incomplete.")) if !offset && @snapshot_warning
      return alert(Language.text("There are no errors in this view.")) unless offset
      focus_preview(offset)
    end

    def current_line
      text = @preview.text
      offset = @preview.index.to_i
      start = offset.zero? ? 0 : (text.rindex("\n", offset - 1) || -1) + 1
      [text[start...(text.index("\n", offset) || text.length)].delete_suffix("\r"), offset - start]
    end

    def copy_operation
      epoch = @snapshot_epoch
      line, = current_line
      id = line[/ op=([a-f0-9]+-\d+) /, 1]
      return alert(Language.text("Place the cursor on a line containing an operation.")) unless id
      rows = @log.operation(id)
      return unless current?(epoch)
      if rows.empty? && partial?
        return alert(Language.text("The operation was not found in the available entries. Could not check both logs in full."))
      end
      return alert(Language.text("This operation is no longer available in the logs.")) if rows.empty?
      copy_trace(rows, epoch)
    end

    def partial? = @log.incomplete_read || @log.storage_failed

    def with_fragment
      epoch = @snapshot_epoch
      fragment = @log.fragment
      return unless current?(epoch)
      return alert(Language.text("First mark the start of a test in the current session.")) unless fragment
      warnings = []
      if fragment.changes.positive?
        warnings << Language.text("Number of logging level changes during the test. %{count}. The final level was %{level}. The logging filter may have excluded some events.") %
          { count: fragment.changes, level: fragment.end_level }
      end
      if fragment.missing.positive?
        warnings << Language.text("Number of unavailable test entries. %{count}.") % { count: fragment.missing }
      end
      warnings << Language.text("Could not confirm that both logs are complete.") if partial?
      if fragment.rows.empty?
        notice = if fragment.missing.positive?
          Language.text("No entries from the test are available.")
        elsif fragment.changes.positive?
          Language.text("No entries have been recorded since the start of the test was marked.")
        else
          Language.text("No entries have been recorded since the start of the test was marked. The current logging level is %{level}.") %
            { level: fragment.end_level }
        end
        return alert([notice, *warnings].join(" "))
      end
      header = [Language.text("Test log from the marker. All modules, starting with the oldest available entry."),
        Language.text("From %{start} to %{finish}. Test duration in milliseconds. %{duration}.") %
          { start: fragment.start_time, finish: fragment.end_time, duration: fragment.elapsed_ms },
        Language.text("Logging level at the start of the test. %{level}.") % { level: fragment.threshold },
        *warnings, fragment.runtime, *@log.storage_notes]
      text = [*header, *fragment.rows].join(Communicator.posix? ? "\n" : "\r\n")
      yield text, warnings.join(" ") if current?(epoch)
    end

    def copy_trace(rows, epoch)
      header = Language.text("Action trace, starting with the oldest available entry. Platform %{target}.") % { target: Communicator.binary_target }
      warnings = []
      warnings << Language.text("Could not confirm that both logs are complete.") if partial?
      summary = [header, *@log.storage_notes]
      if rows.first.include?(" trace=")
        summary << Language.text("A shared trace links the action, tasks and responses. The seq field indicates the order, op identifies the operation, parent identifies the parent call and at indicates the location in the code.")
        if (issue = rows.find { |line| line.match?(/\A\S+ (?:WARNING|ERROR|CRITICAL) /) })
          summary << Language.text("The first available warning or error in this trace has seq=%{seq}.") % { seq: issue[/ seq=(\d+) /, 1] }
          summary << issue_summary(issue)
        end
        if rows.any? { |row| row.include?(" result=uncertain ") }
          summary << Language.text("The outcome of at least one operation is unconfirmed. Check its status in the messaging service before trying again.")
        end
        if rows.any? { |row| row.match?(/ result=(?:interrupted|timeout) point=task_result .*worker_result=completed\b/) }
          summary << Language.text("The background task finished even though the wait for its result was interrupted.")
        end
        warnings << Language.text("The start of the action may be unavailable.") if rows.first.include?(" parent=")
      end
      text = [*summary, *warnings, *rows].join(Communicator.posix? ? "\n" : "\r\n")
      copy_report(text, warnings.join(" ")) if current?(epoch)
    end

    def issue_summary(row)
      module_name = row[/ module=(\w+) /, 1]
      step = row[/ point=(\w+) /, 1] || row[/ action=(\w+) /, 1] || row[/ stage=(\w+) /, 1]
      result = row[/ result=(\w+)\b/, 1]
      site = row[/ backtrace=([a-z0-9_]+\.rb:\d+:\w+[?!=]?)/i, 1] || row[/ at=([a-z0-9_]+\.rb:\d+:\w+[?!=]?)/i, 1]
      summary = Language.text("Module %{service}. Stage %{step}. Result %{result}.") % { service: module_name, step: step, result: result }
      summary += " " + Language.text("The first available location in the code is %{site}.") % { site: site } if site
      summary
    end

    def build(log)
      target = Communicator.binary_target
      lines = [@previous ? Language.text("Previous log") : Language.text("Current log"), Language.text("Platform %{target}") % { target: target }]
      build = @host.build_id if @host.respond_to?(:build_id)
      lines << Language.text("EGK build %{number}") % { number: build } if !@previous && build.is_a?(Integer) && build.between?(1, 2_147_483_647)
      version = TechnicalLog.elten_version unless @previous
      lines << "Elten #{version}" if version
      lines.concat(module_status) unless @previous
      lines << Language.text("After restarting, check the previous log as well. Copying a trace includes related entries from all modules in both logs.")
      lines << Language.text("The most recent entries appear first.")
      lines << Language.text("Minimum level displayed. %{level}.") % { level: @minimum } if @minimum
      if @overview
        lines << Language.text("Summary of errors and warnings. Each line shows the latest occurrence, the number of similar entries (occurrences) and the time of the first one (first_at).")
      end
      text = log.report(previous: @previous, network: @network, minimum: @minimum, overview: @overview)
      @snapshot_warning = partial? ? Language.text("This view may be incomplete.") : nil
      lines << Language.text("Could not read the entire log. This view may be incomplete.") if log.incomplete_read
      lines << Language.text("The log files are inaccessible. Some events may be available only in memory.") if log.storage_failed
      lines.concat(log.storage_notes)
      lines << text
      lines.join("\r\n").gsub(/\r\n?|\n/, Communicator.posix? ? "\n" : "\r\n").encode(Encoding::UTF_8)
    end

    def module_status
      enabled = NETWORKS.keys & @hub.configured
      return [Language.text("All messaging services are disabled.")] if enabled.empty?
      enabled.map do |key|
        source = @hub.direct?(key) ? direct_module(key) : "Beeper Desktop"
        status = @hub.connected_network?(key) ? Language.text("Connected") : Language.text("Not connected")
        Language.text("%{name}. %{source}. %{status}") % { name: NETWORKS.fetch(key), source: source, status: status }
      end
    end

    def direct_module(key)
      case key
      when "messenger" then "Messagix #{MessengerBuild::VERSION}"
      when "whatsapp" then "whatsmeow #{WhatsAppBuild::WHATSMEOW}, Meowcaller #{WhatsAppBuild::MEOWCALLER}"
      when "telegram" then "TDLib #{TelegramBuild.version}"
      end
    end

    def choose_directory
      get_file(Language.text("Choose a folder for the EGK log"), path: EltenPath.with_separator(Dirs.documents), save: true)
    end

    def save_report(text, name = FILE_NAME, warning = @snapshot_warning)
      epoch = @snapshot_epoch
      directory = choose_directory
      return unless current?(epoch) && !directory.to_s.empty?
      path = DownloadedFile.new(name, text).save_in(directory)
    rescue Failure, IOError, SystemCallError, ArgumentError, EncodingError => error
      @log.detail(:log_export, :save_failed, destination: :file, error: error)
      alert(Language.text("Could not save the log. Choose another folder or copy the entries."))
    else
      alert([Language.text("Saved the file %{name}.") % { name: File.basename(path) }, warning].compact.join(" ").strip)
    end

    def report_clipboard = Clipboard

    def copy_report(text, warning = @snapshot_warning)
      message = copy_to_clipboard(text, @snapshot_epoch, warning)
      alert(message) if message
    end

    def copy_to_clipboard(text, epoch = nil, warning = nil)
      phase = :before
      clipboard = report_clipboard
      unavailable = clipboard.respond_to?(:available?) && !clipboard.available?
      return if epoch && !current?(epoch)
      if unavailable
        @log.detail(:log_export, :unavailable, destination: :clipboard, phase: phase)
        return Language.text("The clipboard is unavailable. You can save the log to a file.")
      end
      phase = :execute
      clipboard.text = text
      # Some host backends return the submitted text even when the OS
      # rejected it. Only verify the explicit report copy. Never retry a
      # mismatch, which could overwrite a later copy in another application.
      phase = :check
      if text == clipboard.text
        [Language.text("Entries copied."), warning].compact.join(" ").strip
      else
        @log.detail(:log_export, :unconfirmed, destination: :clipboard, phase: phase, reason: :clipboard_mismatch)
        Language.text("Could not confirm that the clipboard contains the entire report. You can save the log to a file.")
      end
    rescue ClipboardError, SystemCallError, IOError, EncodingError => error
      @log.detail(:log_export, :unavailable, destination: :clipboard, phase: phase, error: error)
      Language.text("Could not copy the entries. You can save the log to a file.")
    end
  end
end
