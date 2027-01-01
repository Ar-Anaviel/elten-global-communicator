require "tmpdir"

class DiagnosticReportTest < Minitest::Test
  include Communicator

  class HubDouble
    attr_reader :diagnostics
    attr_accessor :generation

    def initialize
      @diagnostics = Communicator::Diagnostics.new
      @generation = 1
    end

    def check_session = @generation
    def session_revision = @generation
    def configured = %w[telegram messenger whatsapp private-account]
    def direct?(key) = key != "whatsapp"
    def connected_network?(key) = key == "messenger"
  end

  class Report < Communicator::DiagnosticReport
    attr_reader :copies, :notices
    attr_accessor :choose

    def initialize(host)
      super
      @copies, @notices = [], []
    end

    def alert(text) = @notices << text
    def choose_directory = @choose.call
    def report_clipboard = self
    def text = @copies.last
    def text=(value)
      @copies << value
    end
  end

  def setup
    @hub = HubDouble.new
    host = Host.new
    host.hub = @hub
    def host.build_id = 123
    @screen = Report.new(host)
    @log = @hub.diagnostics
    Form.steps = []
  end

  def test_report_and_explicit_exports_share_one_filtered_snapshot
    @log.record("private-title", :private_password, attempt: "private-login", ms: "private-number", http: 900)
    @log.record(:wa_cache, :unread_missing, attempt: 9_876_543_210)
    @log.record(:wa_closing, :storage, ms: 56, http: 401)
    Dir.mktmpdir do |directory|
      original = File.join(directory, DiagnosticReport::FILE_NAME)
      File.binwrite(original, "untouched")
      @screen.choose = proc { directory }
      Form.steps << proc do |form|
        preview, save, copy = form.fields
        close = form.fields.last
        assert_equal EditBox::Flags::MultiLine | EditBox::Flags::ReadOnly, preview.type
        assert_same close, form.cancel_button
        assert_empty @screen.copies
        assert_empty @screen.notices
        assert_equal [DiagnosticReport::FILE_NAME], Dir.children(directory)
        text = preview.text
        assert_includes text, Communicator.binary_target
        assert_includes text, "Kompilacja EGK 123"
        assert_includes text, Communicator::VERSION
        assert_includes text, "Messenger. Messagix #{MessengerBuild::VERSION}. Połączono"
        assert_includes text, "WhatsApp. Beeper Desktop. Nie połączono"
        assert_includes text, "Telegram. TDLib #{TelegramBuild.version}"
        assert_includes text, "stage=wa_cache result=unread_missing"
        assert_includes text, "http=401 duration_ms=56"
        refute_match(/private|9876543210|HTTP 900/, text)
        refute_includes text, directory
        @log.record(:ms_resume, :account_suspended)
        copy.press
        assert_equal [text], @screen.copies
        save.press
        assert_equal "untouched", File.binread(original)
        bytes = File.binread(File.join(directory, "EGK-dziennik (1).txt"))
        refute bytes.start_with?("\xEF\xBB\xBF".b)
        assert_equal text.encode(Encoding::UTF_8).b, bytes
        refute_includes @screen.notices.join, directory
        close.press
      end
      @screen.run
    end
  end

  def test_cancel_or_changed_session_does_not_export
    Dir.mktmpdir do |directory|
      @screen.choose = proc { nil }
      Form.steps << proc do |form|
        save = form.fields[1]
        save.press
        assert_empty @screen.notices
        @screen.choose = proc { @hub.generation += 1; directory }
        save.press
        assert_empty Dir.children(directory)
        assert_match(/Sesja/, @screen.notices.last)
      end
      @screen.run
      Form.steps << proc do |form|
        @hub.generation += 1
        form.fields[2].press
      end
      @screen.run
      assert_empty @screen.copies
    end
  end

  def test_failed_save_does_not_expose_a_path
    @screen.choose = proc { "private-folder" }
    Form.steps << proc do |form|
      preview, save = form.fields
      save.press
      assert_match(/Nie udało się zapisać/, @screen.notices.last)
      refute_includes @screen.notices.last, "private-folder"
      assert_includes @log.report, "result=save_failed point=log_export destination=file"
      refute_includes @log.report, "private-folder"
      form.cancel_button.press
    end
    @screen.run
  end

  def test_repeated_refreshes_preserve_actions_and_distinct_failures_until_clear
    @log.level = "DEBUG"
    @log.record(:download, :media_network)
    @log.record(:download, :ok)
    @log.record(:wa_cache, :unread_missing)
    @log.record(:wa_closing, :storage)
    (Diagnostics::LIMIT + 1).times do
      @log.record(:poll, :start)
      @log.record(:poll, :offline)
      @log.record(:poll, :ok)
    end
    assert_equal Diagnostics::LIMIT, @log.entries.length
    text = @log.report
    assert_equal 1, text.scan(/stage=download result=media_network/).length
    assert_equal 1, text.scan(/stage=download result=ok/).length
    assert_equal 1, text.scan(/stage=wa_cache result=unread_missing/).length
    assert_equal 1, text.scan(/stage=wa_closing result=storage/).length
    assert_equal 3, text.scan(/stage=poll /).length
    @log.clear
    assert_empty @log.entries
    assert_equal [_("Brak zdarzeń.")], @log.report.lines.drop(1)
  end

  def local_logs
    before = Session.token
    Session.token = "local-fixture"
    Dir.mktmpdir("egk-log") do |dir|
      root = File.realpath(dir).tr("\\", "/")
      host = Host.new
      host.define_singleton_method(:data_path) { |name| File.join(root, name) }
      yield Diagnostics.new(host), host, root
    end
  ensure
    Session.token = before
  end

  def test_media_timing_retains_measured_zeroes_without_guessing_skipped_phases_or_logging_payloads
    trace = { "origin" => "upload", "prepare_ms" => 21, "upload_ms" => 701, "verify_ms" => 0,
      "send_ms" => 19, "ack_ms" => 143, "elapsed_ms" => 884, "http_ms" => 695, "http_attempts" => 2,
      "source" => "document.go:313", "file" => "private.mp4", "data" => "secret" }
    fields = TechnicalLog.media_fields(trace)
    %w[origin=upload go_prepare_ms=21 go_upload_ms=701 go_verify_ms=0 go_send_ms=19 go_ack_ms=143
      go_elapsed_ms=884 go_http_ms=695 go_http_attempts=2 go=document.go:313].each { |field| assert_includes fields, field }
    refute_match(/private|secret|download_ms|go_wait_ms/, fields.join(" "))
    assert_equal ["go_download_ms=200"], TechnicalLog.media_fields({ "download_ms" => 200,
      "ack_ms" => 8_000_000, "verify_ms" => -1, "prepare_ms" => "private", "http_attempts" => "secret",
      "source" => "profile/document.go:313" })
  end

  def test_profile_log_persists_rotates_and_rejects_private_content
    local_logs do |log, host, root|
      log.track(:voice, source: :autoplay, network: "whatsapp") do
        log.bridge(Diagnostics.current, "whatsapp", queue_ms: 13279, run_ms: 15000,
          trace: { "http" => 410, "origin" => "stored", "recovery" => "retry", "wait_ms" => 15000,
            "error_type" => "retry_timeout", "source" => "media_retry.go:96", "extra" => "private-number" })
      end
      details = log.report
      refute log.storage_failed
      assert_includes details, "source=autoplay"
      assert_includes details, "go_http=410"
      assert_includes details, "queue_ms=13279"
      assert_includes details, "go=media_retry.go:96"
      assert_includes details, "error_type=retry_timeout"
      refute_includes details, "private-number"
      id = details[/op=(\S+)/, 1]
      assert_equal 3, log.operation(id).size
      assert_empty TechnicalLog.media_fields({ "origin" => "private-key", "wait_ms" => -1, "source" => "secret/path.go:8" })
      assert_raises(RuntimeError) { log.track(:ms_login) { raise "private-password" } }
      error = log.report(network: "messenger")
      assert_match(/CRITICAL .*exception=RuntimeError backtrace=.*diagnostic_report.rb:\d+/, error)
      refute_includes error, root
      refute_includes error, "private-password"
      refute_includes error, "queue_ms="
      log.close
      log.record(:credentials, :expired)
      restarted = Diagnostics.new(host)
      restarted.record(:wa_bridge, :ok)
      refute_includes restarted.report, "retry_timeout"
      old = restarted.report(previous: true)
      assert_includes old, "retry_timeout"
      refute_includes old, "private-password"
      refute_includes old, "result=expired"
      assert_equal 3, restarted.operation(id).size
      folder = File.join(root, Dir.children(root).fetch(0))
      assert_equal %w[egk.log egk.old.log], Dir.children(folder).sort
      assert restarted.clear
      assert_empty Dir.children(folder)
    end
  end

  def test_log_level_and_clear_during_operation
    local_logs do |log, _, _|
      log.track(:poll) { true }
      refute_includes log.report, "stage=poll"
      log.level = "DEBUG"
      log.track(:poll) { true }
      assert_includes log.report, "DEBUG"
      assert_includes log.report, "stage=poll"
      log.track(:voice) do
        assert log.clear
        log.bridge(Diagnostics.current, "whatsapp", queue_ms: 23, run_ms: 10)
      end
      refute_includes log.report, "stage=voice"
    end
  end

  def test_last_problem_links_nested_tasks_and_modules_across_restart
    local_logs do |log, host, _|
      result = log.action(:read, surface: :inbox, trigger: :menu_or_shortcut) do |step|
        caller_context = Diagnostics.current
        worker_result = Thread.new do
          log.with_context(caller_context) do
            log.track(:history, network: :whatsapp) do
              log.bridge(Diagnostics.current, "whatsapp", queue_ms: 20, run_ms: 260, ipc_action: :history)
              log.detail(:history_page, :unread_missing, actual_unread: 2, rows: 0, reminder: false)
            end
          end
          Diagnostics.current
        end.value
        assert_nil worker_result
        assert_same caller_context, Diagnostics.current
        step.result = :no_boundary
        :blocked
      end
      assert_nil Diagnostics.current
      assert_equal :blocked, result
      log.close
      restarted = Diagnostics.new(host)
      restarted.record(:wa_bridge, :ok)
      rows = restarted.last_problem(network: "whatsapp")
      assert_equal 6, rows.size
      assert_match(/module=egk .*result=start action=read/, rows.first)
      assert_includes rows.first, "platform=#{Communicator.binary_target} ruby=#{RUBY_VERSION}"
      assert_includes rows.first, "tdlib=#{TelegramBuild.version}"
      assert_includes rows.first, "whatsmeow=#{WhatsAppBuild::WHATSMEOW}"
      assert_match(/result=no_boundary action=read/, rows.last)
      assert_equal (1..6).to_a, rows.map { |row| row[/ seq=(\d+)/, 1].to_i }
      assert_equal 1, rows.map { |row| row[/ trace=(\S+)/, 1] }.uniq.size
      child = rows.fetch(1)[/ op=(\S+)/, 1]
      assert_equal child, rows.fetch(3)[/ parent=(\S+)/, 1]
      assert_equal rows, restarted.operation(child)
      assert_empty restarted.last_problem(network: "telegram")
      @hub.instance_variable_set(:@diagnostics, restarted)
      Form.steps << proc do |form|
        form.fields[9].press
        assert_includes @screen.copies.fetch(0), "seq=4."
        assert_includes @screen.copies.fetch(0), "Moduł whatsapp. Etap history_page. Wynik unread_missing."
        assert_includes @screen.copies.fetch(0), "diagnostic_report.rb:"
        assert_equal rows, @screen.copies.fetch(0).lines(chomp: true).grep(/ op=/)
        assert restarted.clear
        form.fields[9].press
        assert_equal 1, @screen.copies.size
        assert_match(/brak błędów/i, @screen.notices.last)
        form.cancel_button.press
      end
      @screen.run
    end
  end

  def test_trace_accepts_only_known_data_and_does_not_log_messages
    assert_raises(RuntimeError) do
      @log.action(:video, network: "private-name", trigger: :space, surface: :messages, rows: 1 << 60,
        path: "private-path", group: "private-chat", ipc_action: "private-operation", retry: false) do
        @log.detail(:media_selection, kind: :private_type, state: "playing", size_bucket: :medium,
          expected_unread: -15, ready: true, td_code: 90000, history_rows: 12, wait_ms: 150_000)
        @log.detail(:private_message, :error, reason: :private_failure)
        begin
          raise IOError, "private-file"
        rescue IOError
          raise "private-password"
        end
      end
    end
    assert_nil Diagnostics.current
    rows = @log.last_problem
    assert_equal 3, rows.size
    assert_match(/exception=RuntimeError backtrace=.*diagnostic_report.rb:\d+/, rows.last)
    assert_match(/cause1=IOError@diagnostic_report.rb:\d+/, rows.last)
    assert_includes rows.first, "retry=false"
    assert_includes rows[1], "history_rows=12"
    assert_includes rows[1], "wait_ms=150000"
    refute_match(/private|td_code|state=|expected_unread|group=|kind=|ipc_action=| rows=/, rows.join)
  end

  def test_rotation_during_transfer_preserves_both_halves_and_legacy_lookup
    local_logs do |log, _, root|
      log.record(:session, :ready)
      directory = File.join(root, Dir.children(root).fetch(0))
      current = File.join(directory, "egk.log")
      previous = File.join(directory, "egk.old.log")
      old = "2026-01-02T03:04:05.123+0100 ERROR op=12345678-9 module=whatsapp egk=0.6.46 stage=download result=media_phone"
      File.binwrite(previous, old + "\n")
      assert_equal [old], log.last_problem
      assert_equal [old], log.operation("12345678-9")
      log.action(:video, network: :whatsapp, trigger: :space) do |step|
        File.open(current, "ab") { |file| file.truncate(TechnicalLog::MAX_BYTES) }
        log.detail(:media_download, :media_missing)
        step.result = :media_missing
      end
      lines = log.last_problem
      assert_equal 3, lines.size
      assert_includes lines.first, "result=start action=video"
      assert_includes lines.last, "result=media_missing action=video"
      assert_empty log.operation("12345678-9")
    end
  end

  def test_profile_read_default_does_not_hide_unreadable_file
    Dir.mktmpdir("egk-profile") do |dir|
      host = Host.new
      host.state = nil
      host.define_singleton_method(:data_path) { |name = ""| File.join(dir, name) }
      file = host.data_path(SessionFiles.settings_path)
      File.binwrite(file, "private-invalid-profile")
      hub = Hub.new(host)
      assert_match(/result=unconfirmed point=settings_profile phase=check reason=unreadable/, hub.diagnostics.report)
      refute_includes hub.diagnostics.report, "private-invalid-profile"
      File.delete(file)
      fresh = Hub.new(host)
      assert_match(/result=empty point=settings_profile phase=check reason=empty_profile/, fresh.diagnostics.report)
    end
  end

  def test_settings_trace_distinguishes_invalid_profile_failed_write_and_runtime_apply
    host = Host.new
    host.state = ["private-device"]
    hub = Hub.new(host)
    assert_match(/result=format point=settings_profile phase=check reason=wrong_type/, hub.diagnostics.report)
    host.define_singleton_method(:write_json) { |*, **| raise IOError, "private-device" }
    assert_raises(IOError) { hub.configure(["whatsapp"], true, true) }
    report = hub.diagnostics.report
    assert_match(/result=error point=settings_write .*exception=IOError/, report)
    refute_match(/private-device|point=settings_runtime/, report)
    assert_empty hub.configured
    host.singleton_class.remove_method(:write_json)
    hub.configure(["whatsapp"], true, true)
    assert_match(/result=ok point=settings_runtime applied=true/, hub.diagnostics.report)
    host.define_singleton_method(:write_json) { |*, **| false }
    hub.configure(["whatsapp"], false, true)
    assert_match(/result=storage point=settings_write/, hub.diagnostics.report)
    assert_match(/point=settings_runtime applied=true .*storage_error=true/, hub.diagnostics.report)
  end

  def test_observe_preserves_result_exception_and_cleared_context
    value = Object.new
    assert_same value, @log.observe(:send_result, network: :telegram) { value }
    assert_raises(Failure) do
      @log.observe(:send_result, network: :whatsapp) { raise Failure.new(:uncertain) }
    end
    assert_match(/result=uncertain point=send_result/, @log.report)
    @log.observe(:send_result) { assert @log.clear }
    refute_includes @log.report, "point=send_result"
    assert_nil Diagnostics.current
  end

  def test_interleaved_actions_and_cleared_workers_do_not_mix
    other = Diagnostics.new
    @log.action(:read, network: :whatsapp) do
      original = Diagnostics.current
      other.action(:open, network: :telegram) do
        other.detail(:inbox_check, :stale)
        @log.detail(:inbox_check, :error)
      end
      assert_same original, Diagnostics.current
      Thread.new { @log.action(:video, network: :whatsapp) { @log.detail(:media_download, :media_phone) } }.value
      @log.detail(:read_check, :no_boundary)
    end
    refute_match(/media_phone|telegram|result=error/, @log.last_problem.join)
    assert_includes @log.last_problem.join, "no_boundary"
    assert_includes other.last_problem.join, "result=stale"
    refute_includes other.report, "whatsapp"
    @log.action(:refresh) do
      stale = Diagnostics.current
      assert @log.clear
      Thread.new do
        @log.with_context(stale) do
          @log.detail(:read_queue, :error)
          @log.track(:ms_sync) { @log.record(:session, :error) }
          @log.action(:read) { true }
        end
      end.value
    end
    assert_empty @log.last_problem
    refute_includes @log.report, " op="
    @log.close
    @log.action(:open) { @log.detail(:read_queue, :error) }
    assert_empty @log.last_problem
  end

  def test_invalid_archive_cannot_disable_current_file_or_hide_its_error
    local_logs do |log, host, root|
      log.record(:wa_bridge, :ok)
      log.close
      log = Diagnostics.new(host)
      log.record(:ms_sync, :offline)
      directory = File.join(root, Dir.children(root).fetch(0))
      File.binwrite(File.join(directory, "egk.old.log"), "\xff".b)
      assert_includes log.last_problem.join, "result=offline"
      assert log.incomplete_read
      refute log.storage_failed
      log.record(:voice, :media_phone)
      assert_includes File.binread(File.join(directory, "egk.log")), "result=media_phone"
      @hub.instance_variable_set(:@diagnostics, log)
      Form.steps << proc do |form|
        form.fields[9].press
        assert_includes @screen.copies.first, "Nie udało się potwierdzić kompletności obu dzienników."
        assert_includes @screen.notices.last, "Nie udało się potwierdzić kompletności obu dzienników."
        assert_includes @screen.copies.first, "result=media_phone"
        form.cancel_button.press
      end
      @screen.run
    end
  end

  def test_context_isolated_from_mutated_network_and_foreign_session
    network = +"whatsapp"
    other = Diagnostics.new
    other.track(:history) do
      foreign = Diagnostics.current
      @log.track(:voice, network: network) do
        own = Diagnostics.current
        network.replace("private-id")
        @log.with_context(foreign) do
          assert_nil Diagnostics.current
          @log.detail(:history_page, :no_history, network: :telegram)
        end
        assert_same own, Diagnostics.current
      end
    end
    assert_equal 2, @log.report.scan(/module=whatsapp/).length
    assert_equal 1, @log.last_problem.length
    refute_match(/private|parent=/, @log.report)
  end

  def test_view_selects_latest_error_and_copies_only_its_operation
    @log.track(:ms_sync) { true }
    assert_raises(Failure) { @log.track(:voice, network: "whatsapp") { raise Failure.new(:media_phone) } }
    @log.record(:wa_sync, :ready)
    Form.steps << proc do |form|
      form.fields[4].press
      assert_equal 0, form.index
      form.fields[3].press
      assert_equal 1, @screen.copies.size
      text = @screen.copies.first
      assert_includes text, "result=start"
      assert_includes text, "result=media_phone"
      refute_includes text, "stage=ms_sync"
      refute_includes text, "stage=wa_sync"
      form.cancel_button.press
    end
    @screen.run
  end

  def test_filter_refresh_previous_and_level_picker
    @log.track(:voice, network: "whatsapp") { true }
    @log.track(:history, network: "telegram") { true }
    Form.steps = [
      proc do |form|
        preview = form.fields.first
        form.fields[7].press
        assert_includes preview.text, "module=whatsapp"
        refute_includes preview.text, "module=telegram"
        form.fields[6].press
        assert_includes preview.text, "Brak zdarzeń"
        assert_equal "Bieżący dziennik", form.fields[6].label
        form.fields[6].press
        @log.record(:wa_bridge, :binary)
        form.fields[5].press
        assert_includes preview.text, "result=binary"
        form.fields[8].press
        assert_equal "DEBUG", @log.level
        form.cancel_button.press
      end,
      proc { |form| form.fields.first.index = 1; form.enter },
      proc { |form| form.fields.first.index = 0; form.enter }
    ]
    @screen.run
  end

  def test_size_limit_and_hard_link_protection
    local_logs do |log, _, root|
      log.record(:wa_bridge, :ok)
      folder = File.join(root, Dir.children(root).fetch(0))
      path = File.join(folder, "egk.log")
      File.open(path, "ab") { |f| f.truncate(TechnicalLog::MAX_BYTES) }
      log.record(:ms_sync, :service)
      assert_equal TechnicalLog::MAX_BYTES, File.size(File.join(folder, "egk.old.log"))
      assert_operator File.size(path), :<, TechnicalLog::MAX_BYTES
      source = File.join(root, "unrelated.txt")
      File.binwrite(source, "unchanged")
      File.unlink(path)
      File.link(source, path)
      log.record(:wa_bridge, :ok)
      assert log.storage_failed
      assert_equal "unchanged", File.binread(source)
      refute log.clear
      assert File.identical?(path, source)
    end
  end
end

class MessageReadsTest
  def test_manual_read_compares_the_first_fresh_snapshot_only_once
    direct_whatsapp
    @pipe.define_singleton_method(:call) do |data, token, **options|
      next { "unread" => 0, "id" => "m1" } if data["op"] == "read"
      super(data, token, **options)
    end
    assert_equal "Oznaczono jako przeczytaną.", read_from_menu
    assert_equal 0, unread
    log = @hub.diagnostics
    action = log.report.lines.find { |row| row.include?("result=start action=read ") }
    @hub.send(:apply, Snapshot.new([@hub.inbox.chats.fetch(@chat.key)], [], false))
    refute_includes log.report, "point=read_sync"
    2.times { @hub.refresh }
    assert_equal 1, unread
    trace = log.operation(action[/ op=(\S+)/, 1]).join("\n")
    assert_equal 1, trace.scan("point=read_sync").size
    assert_includes trace, "result=unconfirmed point=read_sync reason=unread_again expected_unread=0 actual_unread=1"
    assert_includes trace, "boundary=true"
    refute_match(/trial-account|test-thread|Cześć|Próba/, trace)
  end

  def test_read_sync_does_not_blame_a_new_incoming_message_on_the_receipt
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.tick
    @pipe.preview = "a-later-private-message-id"
    @pipe.unread = 1
    @hub.refresh
    row = @hub.diagnostics.report.lines.find { |line| line.include?("point=read_sync") }
    assert_includes row, "result=changed point=read_sync reason=boundary_changed"
    assert_includes row, "boundary=false reminder=false incoming=true"
    refute_includes row, @pipe.preview
    assert_equal 1, unread
  end

  def test_read_sync_ignores_a_failed_poll_and_a_manual_override
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.tick
    @hub.send(:apply, Snapshot.new([], [["whatsapp", :timeout]], false), fresh: true)
    refute_includes @hub.diagnostics.report, "point=read_sync"
    @hub.refresh
    assert_includes @hub.diagnostics.report, "result=ok point=read_sync expected_unread=0 actual_unread=0"
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.tick
    @hub.send(:supersede_reads, @chat)
    @hub.refresh
    assert_includes @hub.diagnostics.report, "result=superseded point=read_sync reason=manual_override"
    assert_equal 2, @hub.diagnostics.report.scan("point=read_sync").size
  end

  def test_read_comparison_cannot_reappear_after_clearing_diagnostics
    message = direct_whatsapp
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.tick
    @hub.diagnostics.clear
    @pipe.unread = 1
    @hub.refresh
    assert_equal 1, unread
    refute_includes @hub.diagnostics.report, "point=read_sync"
  end

  def test_read_sync_waits_only_for_the_network_whose_rows_were_reused
    direct_whatsapp
    @hub.configure(%w[whatsapp messenger], false, false, routes: { "messenger" => "beeper" })
    @hub.connect(Beeper.new(FixtureAPI.new))
    chats = @hub.inbox.chats.values
    assert_equal %w[messenger whatsapp], chats.map { |chat| chat.account.network }.sort
    chats.each do |chat|
      @hub.diagnostics.detail(:read_apply, :ok, network: chat.account.network) do |context|
        @hub.send(:follow_read, chat, chat.unread, context)
      end
    end
    snapshot = Snapshot.new(chats, [], false)
    @hub.send(:apply, snapshot, held_beeper: true, fresh: true)
    rows = @hub.diagnostics.report.lines.grep(/point=read_sync/)
    assert_equal 1, rows.size
    assert_includes rows.first, "module=whatsapp"
    @hub.send(:apply, snapshot, fresh: true)
    rows = @hub.diagnostics.report.lines.grep(/point=read_sync/)
    assert_equal 2, rows.size
    assert_includes rows.first, "module=messenger"
  end

  def test_read_queue_tracks_wait_and_retry_once_in_the_same_operation
    message = direct_whatsapp
    clock = 0.0
    @hub.define_singleton_method(:monotonic) { clock }
    @hub.instance_variable_set(:@operation, Object.new)
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.instance_variable_set(:@operation, nil)
    tasks = EltenAPI::Tasks
    start = tasks.method(:start)
    begin
      tasks.define_singleton_method(:start) { |**| raise EltenAPI::Tasks::Busy }
      4.times { clock += 0.25; @hub.tick }
    ensure
      tasks.define_singleton_method(:start, start)
    end
    clock = 1.5
    @hub.tick
    clock = 2.0
    @hub.tick
    log = @hub.diagnostics
    first = log.report.lines.find { |line| line.include?("result=queued action=message_read") }
    trace = log.operation(first[/ op=(\S+)/, 1]).join("\n")
    assert_match(/point=read_queue .*queue_depth=1 .*reason=operation_busy/, trace)
    assert_equal 1, trace.scan("reason=worker_busy").size
    assert_match(/reason=worker_busy .*wait_ms=250/, trace)
    assert_match(/result=start point=read_queue .*wait_ms=1500 .*retry=true/, trace)
    assert_match(/result=ok point=read_apply .*applied=true .*elapsed_ms=2000/, trace)
    assert_equal 0, unread
  end

  def test_read_queue_logs_waiting_and_supersession_without_private_keys
    message = direct_whatsapp
    clock = 0.0
    @hub.define_singleton_method(:monotonic) { clock }
    @hub.visit_message(@chat, message) { flunk }
    second = message.with(id: "private-message-key", text: "private-message-text")
    clock = 0.25
    @hub.visit_message(@chat, second) { flunk }
    clock = 0.5
    @hub.send(:supersede_reads, @chat)
    @hub.tick
    trace = @hub.diagnostics.report
    assert_match(/point=read_queue .*queue_depth=2 .*reason=read_pending/, trace)
    assert_match(/reason=manual_override active=true elapsed_ms=500 applied=false/, trace)
    assert_match(/reason=manual_override active=false elapsed_ms=250 applied=false/, trace)
    refute_includes trace, "private-message"
  end

  def test_read_queue_explains_a_changed_count_and_skipped_checks
    message = direct_whatsapp
    @hub.visit_message(@chat, message.with(mine: true)) { flunk }
    @hub.visit_message(@chat, message.with(unread: false)) { flunk }
    @hub.visit_message(@chat, message) { |ok| assert ok }
    @hub.inbox.set_unread(@chat.key, 2)
    @hub.tick
    trace = @hub.diagnostics.report
    assert_includes trace, "reason=own_message"
    assert_includes trace, "reason=already_read"
    assert_match(/result=stale point=read_apply reason=target_changed expected_unread=1 actual_unread=2 remaining=0 applied=false/, trace)
    assert_equal 2, unread
  end
end
