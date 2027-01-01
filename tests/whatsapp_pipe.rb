require "tmpdir"
require "fileutils"

class WhatsAppPipeTest < Minitest::Test
  include Communicator
  Cancelled = Class.new(StandardError)

  class Token
    def cancel = @cancelled = true

    def raise_if_cancelled!
      raise Cancelled if @cancelled
    end
  end

  class Bridge
    attr_accessor :handler, :write_error, :block_write, :advertised_size
    attr_reader :requests, :closed, :terminated, :writing

    def initialize
      @requests = Queue.new
      @closed = Queue.new
      @writing = Queue.new
      @release = Queue.new
      @buffer = +"".b
      @output = +"".b
      @error = +"sensitive stderr"
      @alive = true
      @handler = proc { |payload| reply("ok" => true, "operation" => payload["op"]) }
    end

    def write(bytes)
      raise IOError, "sensitive write error" if @write_error
      if @block_write
        @writing << true
        @release.pop
        return 0
      end
      part = bytes.byteslice(0, 3)
      @buffer << part
      if @buffer.end_with?("\n")
        payload = JSON.parse(@buffer)
        @buffer.clear
        @requests << payload
        @handler&.call(payload)
      end
      part.bytesize
    end

    def reply(result) = raw(JSON.generate(result) + "\n")
    def raw(line) = @output << line.b
    def running? = @alive
    def avail = @advertised_size || @output.bytesize
    def read(size) = @output.slice!(0, [size, 2].min)
    def avail_err = @error.bytesize
    def read_err(size) = @error.slice!(0, size)
    def close = @closed << true
    def exit = @alive = false

    def terminate
      @terminated = true
      @alive = false
      @release << true
    end
  end

  class Pipe < Communicator::WhatsAppPipe
    attr_reader :bridge, :starts, :path
    attr_accessor :digest

    def initialize(host)
      super
      @bridge = Bridge.new
      @starts = 0
    end

    def expected_sha256(_target) = @digest

    def start_process(path)
      @path = path
      @starts += 1
      @bridge
    end
  end

  class Assets
    attr_accessor :override

    def initialize(root)
      @root = root
    end

    def asset_path(name)
      return @root if name.empty?
      @override || File.join(@root, name)
    end

    def cache_path(name)
      File.join(File.dirname(@root), name)
    end
  end

  def run
    Dir.mktmpdir("egk-pipe-") do |tmp|
      @dir = File.join(tmp, "Aplikacja źródłowa")
      super
    end
  end

  def setup
    @assets = Assets.new(@dir)
    @file = @assets.asset_path("bin/windows-x64/egc-whatsapp.exe")
    FileUtils.mkdir_p(File.dirname(@file))
    File.binwrite(@file, "inert fixture")
    @pipe = Pipe.new(@assets)
    @pipe.digest = Digest::SHA256.hexdigest("inert fixture").upcase
    @bridge = @pipe.bridge
  end

  def teardown
    @pipe.close
    worker = @pipe.instance_variable_get(:@worker)
    assert worker.join(2) if worker
  end

  def request(op = "hello", token: nil, timeout: 1)
    @pipe.call({ "op" => op }, token, timeout: timeout)
  end

  def start_bridge_before_timeout
    # The short deadline must cover a pending request, not the initial file checks.
    assert_equal "hello", request("hello", timeout: 3).fetch("operation")
    assert_equal({ "op" => "hello" }, @bridge.requests.pop(timeout: 1))
  end

  def test_media_error_traces_are_correlated_and_redacted
    log = Diagnostics.new
    @bridge.handler = proc do
      @bridge.reply("ok" => false, "error" => "media_phone",
        "media_trace" => { "recovery" => "retry", "http" => 404, "error_type" => "retry_timeout",
          "secret" => "forbidden", "source" => "untrusted.rb:1" })
    end
    assert_raises(Failure) { log.track(:voice, network: "whatsapp") { request("voice", timeout: 5) } }
    report = log.report
    assert_includes report, "result=media_phone"
    assert_includes report, "queue_ms="
    assert_includes report, "go_http=404"
    refute_match(/forbidden|untrusted|sensitive stderr/, report)
    assert_equal 1, report.scan(/op=(\S+)/).uniq.size
  end

  def test_media_timing_is_attached_to_the_matching_bridge_request_and_not_the_application_reply
    log = Diagnostics.new
    @bridge.handler = proc do
      @bridge.reply("ok" => true, "id" => "hidden-id", "media_trace" =>
        { "origin" => "upload", "prepare_ms" => 12, "upload_ms" => 400, "send_ms" => 71, "ack_ms" => 63,
          "verify_ms" => 0, "http_attempts" => 1, "http_ms" => 390, "name" => "private.jpg" })
    end
    response = log.track(:document, network: "whatsapp") { request("document", timeout: 5) }
    refute response.key?("media_trace")
    line = log.report.lines.find { |row| row.include?("bridge=whatsapp") }
    %w[ipc_action=document origin=upload go_prepare_ms=12 go_upload_ms=400 go_send_ms=71 go_ack_ms=63
      go_verify_ms=0 go_http_attempts=1 go_http_ms=390].each { |field| assert_includes line.split, field }
    refute_match(/private\.jpg|hidden-id/, log.report)
  end

  def test_ipc_report_separates_launch_queue_and_partial_io_without_content
    log = Diagnostics.new
    @bridge.handler = proc { @bridge.reply("ok" => true, "retry" => true, "private" => "synthetic") }
    payload = { "op" => "download", "chat" => "hidden-chat", "id" => "hidden-id", "transfer" => "hidden-file" }
    result = log.track(:download, network: "whatsapp") { @pipe.call(payload, nil, timeout: 3610) }
    assert_equal "synthetic", result.fetch("private")
    assert_equal [:start, :ok], log.entries.map(&:result)
    line = log.report.lines.find { |row| row.include?("bridge=whatsapp") }
    %w[result=ok ipc_action=download ipc_stage=reply ipc_retry=true ipc_transfer=true ipc_timeout_ms=3610000
      ipc_depth=0 queue_ms= run_ms= ipc_launch_ms= ipc_write_ms= ipc_read_ms= ipc_first_ms=].each do |field|
      assert_includes line, field
    end
    %w[ipc_reads ipc_writes].each { |name| assert_operator line[/#{name}=(\d+)/, 1].to_i, :>, 1 }
    refute_includes line, "ipc_issue="
    refute_match(/synthetic|hidden-|sensitive/, log.report)
  end

  def test_ipc_logs_validation_cancellation_and_queue_refusal_before_io
    log = Diagnostics.new
    @pipe.define_singleton_method(:enqueue) { |_| raise Communicator::Failure.new(:busy) }
    failure(:format) { log.track(:reply) { @pipe.call({ op: "sensitive" }, nil) } }
    token = EltenAPI::Tasks::CancellationToken.new
    token.cancel
    assert_raises(EltenAPI::Tasks::Cancelled) { log.track(:reply) { request("send", token: token) } }
    failure(:busy) { log.track(:reply) { request("sensitive-command") } }
    rows = log.report.lines.grep(/bridge=whatsapp/)
    assert_equal 3, rows.size
    assert rows.any? { |row| row.include?("result=format") && row.include?("ipc_stage=encode") }
    assert_match(/bridge=whatsapp .*ipc_issue=request_format /, log.report)
    assert rows.any? { |row| row.include?("result=interrupted") && row.include?("ipc_action=send") }
    assert rows.any? { |row| row.include?("result=busy") && row.include?("ipc_stage=enqueue") && row.include?("ipc_action=other") }
    refute_match(/sensitive/, log.report)
    assert_equal 0, @pipe.starts
  end

  def test_ipc_read_actions_do_not_expose_the_message_or_read_token
    log = Diagnostics.new
    %w[read read_empty read_message unread].each do |op|
      log.track(:receipt) { @pipe.call({ "op" => op, "id" => "synthetic" }, nil) }
      assert_includes log.report, "ipc_action=#{op} "
    end
    refute_includes log.report, "synthetic"
  end

  def test_ipc_diagnostic_write_failure_does_not_change_send_or_repeat_it
    log = Diagnostics.new
    log.define_singleton_method(:bridge) { |*, **| raise IOError }
    assert log.track(:reply) { request("send") }["ok"]
    assert_equal 1, @bridge.requests.size
    assert_equal [:start, :ok], log.entries.map(&:result)
  end

  def test_ipc_timeout_distinguishes_queue_from_a_late_download
    start_bridge_before_timeout
    log = Diagnostics.new
    @bridge.handler = nil
    blocked = async { request("snapshot", timeout: 3) }
    assert @bridge.requests.pop(timeout: 1)
    failure(:timeout) { log.track(:history) { request("history", timeout: 0.1) } }
    assert_match(/bridge=whatsapp .*result=timeout .*ipc_stage=queued .*discarded=true/, log.report)
    @bridge.reply("ok" => true)
    assert blocked.value["ok"]
    @bridge.handler = proc { @bridge.raw('{"ok":true,') }
    failure(:timeout) { log.track(:download) { request("download", timeout: 0.15) } }
    assert_match(/bridge=whatsapp .*result=timeout .*ipc_stage=read .*discarded=true/, log.report)
    @bridge.handler = proc { @bridge.reply("ok" => true) }
    @bridge.raw('"data":"synthetic"}' + "\n")
    assert request("history")["ok"]
    assert_match(/bridge=whatsapp .*result=ok .*ipc_stage=drain .*discarded=true/, log.report)
    refute_includes log.report, "synthetic"
  end

  def test_ipc_late_refusal_records_the_reason_without_changing_the_timeout
    start_bridge_before_timeout
    log = Diagnostics.new
    @bridge.handler = nil
    failure(:timeout) { log.track(:download) { request("download", timeout: 0.15) } }
    @bridge.handler = proc { @bridge.reply("ok" => true) }
    @bridge.reply("ok" => false, "error" => "media_missing", "details" => "synthetic")
    assert request("history")["ok"]
    assert_equal [:start, :timeout], log.entries.map(&:result)
    assert_equal 1, log.report.lines.grep(/bridge=whatsapp .*result=media_missing .*ipc_stage=drain .*discarded=true/).size
    refute_includes log.report, "synthetic"
  end

  def test_ipc_voice_poll_suppresses_success_even_in_debug_but_preserves_refusal
    log = Diagnostics.new
    log.level = "DEBUG"
    payload = { "op" => "voice_call", "action" => "poll" }
    log.track(:calls) { 5.times { @pipe.call(payload, nil) } }
    refute_includes log.report, "bridge=whatsapp"
    @bridge.handler = proc { @bridge.reply("ok" => false, "error" => "denied") }
    failure(:denied) { log.track(:calls) { @pipe.call(payload, nil) } }
    assert_equal 1, log.report.lines.grep(/bridge=whatsapp .*result=denied .*ipc_action=voice_call/).size
  end

  def test_ipc_reports_process_exit_after_partial_frame
    log = Diagnostics.new
    @bridge.handler = proc do
      @bridge.raw('{"private":"synthetic"')
      @bridge.exit
    end
    failure(:offline) { log.track(:history) { request("history") } }
    assert_match(/bridge=whatsapp .*result=offline .*ipc_stage=exit .*ipc_first_ms=/, log.report)
    assert_includes log.report, "ipc_issue=partial_reply"
    refute_match(/synthetic|sensitive/, log.report)
  end

  def test_ipc_reports_uncertain_write_and_does_not_repeat_it
    log = Diagnostics.new
    @bridge.write_error = true
    failure(:uncertain) { log.track(:reply) { request("send") } }
    assert_match(/bridge=whatsapp .*result=uncertain .*ipc_stage=write .*exception=IOError/, log.report)
    assert_includes log.report, "ipc_issue=write_failed"
    assert_equal 1, @pipe.starts
    refute_match(/sensitive/, log.report)
  end

  def test_messenger_read_reasons_are_bounded_and_keep_uncertain_results
    @pipe = MessengerPipe.new(@assets)
    bridge = @bridge
    @pipe.define_singleton_method(:launch) { bridge }
    log = Diagnostics.new
    replies = [
      { "ok" => true, "unread" => 0, "read_reason" => "same_second" },
      { "ok" => false, "error" => "unavailable", "read_reason" => "newer_activity" },
      { "ok" => false, "error" => "unavailable", "read_reason" => "receipt_peer" },
      { "ok" => false, "error" => "uncertain", "read_reason" => "read_transport" },
      { "ok" => false, "error" => "unavailable", "read_reason" => "private-value" }
    ]
    @bridge.handler = proc { |_| @bridge.reply(replies.shift) }
    read = ->(single) { log.track(:receipt) { @pipe.call({ "op" => "read", "single" => single, "id" => "hidden-id" }, nil) } }
    assert_equal 0, read.call(false)["unread"]
    failure(:ms_read_activity) { read.call(false) }
    failure(:ms_read_sender) { read.call(true) }
    failure(:uncertain) { read.call(false) }
    failure(:unavailable) { read.call(true) }
    assert_match(/ipc_action=read .*read_reason=same_second/, log.report)
    assert_match(/ipc_action=read .*read_reason=newer_activity/, log.report)
    assert_match(/ipc_action=read_message .*read_reason=receipt_peer/, log.report)
    assert_match(/result=uncertain .*read_reason=read_transport/, log.report)
    refute_match(/private-value|hidden-id/, log.report)
  end

  def test_ipc_messenger_confirmation_and_mapped_history_refusal
    @pipe = MessengerPipe.new(@assets)
    bridge = @bridge
    @pipe.define_singleton_method(:launch) { bridge }
    log = Diagnostics.new
    @bridge.handler = proc do |payload|
      case payload["op"]
      when "send" then @bridge.reply("event" => "send_ready", "nonce" => "a" * 32)
      when "continue_send", "read" then @bridge.reply("ok" => true)
      else @bridge.reply("ok" => false, "error" => "history_pin", "attempts_remaining" => 0)
      end
    end
    assert log.track(:ms_text) { request("send") }["ok"]
    log.track(:receipt) { @pipe.call({ "op" => "read", "single" => true }, nil) }
    failure(:history_exhausted) { log.track(:ms_restore) { request("restore_history") } }
    assert_match(/bridge=messenger .*ipc_sending=true .*ipc_confirm=true/, log.report)
    assert_match(/bridge=messenger .*ipc_action=read_message/, log.report)
    assert_match(/bridge=messenger .*result=history_exhausted .*ipc_action=restore/, log.report)
    refute_match(/nonce|a{32}|attempts_remaining/, log.report)
  end

  def test_ipc_telegram_query_and_receive_error_without_polling_or_audio_noise
    @pipe = TelegramPipe.new(@assets)
    bridge = @bridge
    @pipe.define_singleton_method(:launch) { bridge }
    log = Diagnostics.new
    log.track(:history) do
      @pipe.call({ "op" => "send", "query" => { "@type" => "getChatHistory", "chat_id" => "synthetic" } }, nil)
      @pipe.call({ "op" => "send", "query" => { "@type" => "toggleChatIsMarkedAsUnread", "is_marked_as_unread" => true } }, nil)
      @pipe.call({ "op" => "send", "query" => { "@type" => "writeGeneratedFilePart" } }, nil)
      @pipe.call({ "op" => "live", "query" => { "action" => "audio" } }, nil)
      @pipe.call({ "op" => "live", "query" => { "action" => "poll" } }, nil)
      3.times { request("receive") }
    end
    @bridge.handler = proc { @bridge.reply("ok" => false, "error" => "unavailable") }
    failure(:unavailable) do
      log.track(:calls) { @pipe.call({ "op" => "live", "query" => { "action" => "poll" } }, nil) }
    end
    @bridge.handler = proc { @bridge.raw("sensitive broken JSON\n") }
    failure(:format) { log.track(:history) { request("receive") } }
    assert_equal 4, log.report.lines.grep(/bridge=telegram/).size
    assert_match(/bridge=telegram .*result=unavailable .*ipc_action=live/, log.report)
    assert_match(/bridge=telegram .*result=ok .*ipc_action=history/, log.report)
    assert_match(/bridge=telegram .*result=ok .*ipc_action=unread/, log.report)
    assert_match(/bridge=telegram .*result=format .*ipc_stage=decode/, log.report)
    assert_includes log.report, "ipc_issue=invalid_json"
    refute_match(/synthetic|sensitive|getChatHistory|writeGeneratedFilePart|chat_id/, log.report)
  end

  def assert_ipc_issue(issue, transport: WhatsAppPipe, operation: "history", reason: :format)
    bridge = Bridge.new
    def bridge.avail_err = 0
    pipe = transport.new(nil)
    pipe.define_singleton_method(:launch) { bridge }
    yield bridge
    log = Diagnostics.new
    failure(reason) { log.track(:history) { pipe.call({ "op" => operation }, nil) } }
    rows = log.report.lines.grep(/bridge=/)
    assert_equal 1, rows.length
    assert_includes rows.first, "ipc_issue=#{issue} "
    refute_match(/private|sensitive|nonce|a{32}|ipc_(?:size|bytes)|12582913/, log.report)
  ensure
    pipe&.close
    worker = pipe&.instance_variable_get(:@worker)
    assert worker.join(2) if worker
  end

  def test_ipc_distinguishes_invalid_and_out_of_phase_input
    { invalid_utf8: "private-\xff\n".b, invalid_json: "{private\n", invalid_frame: "[\"private\"]\n" }.each do |issue, line|
      assert_ipc_issue(issue) { |child| child.handler = proc { child.raw(line) } }
    end
    assert_ipc_issue(:unexpected_reply) { |child| child.reply("ok" => true, "data" => "private") }
    assert_ipc_issue(:response_limit) do |child|
      child.handler = proc { child.advertised_size = BridgePipe::RESPONSE_LIMIT + 1 }
    end
    assert_ipc_issue(:request_limit, operation: "private" * 10_000) { |_| }
    assert_empty DiagnosticTrace.fields(ipc_issue: "private")
    assert_empty DiagnosticTrace.fields(ipc_issue: :private)
  end

  def test_ipc_distinguishes_exit_empty_read_and_interrupted_write
    assert_ipc_issue(:process_exit, reason: :offline) { |child| child.handler = proc { child.exit } }
    assert_ipc_issue(:empty_read, reason: :offline) do |child|
      child.handler = proc { child.advertised_size = 1 }
    end
    assert_ipc_issue(:short_write, operation: "send", reason: :uncertain) do |child|
      attempts = 0
      child.define_singleton_method(:write) do |_|
        attempts += 1
        raise IOError, "private" if attempts > 1
        1
      end
    end
  end

  def test_ipc_messenger_distinguishes_invalid_and_unexpected_acknowledgements
    assert_ipc_issue(:invalid_confirmation, transport: MessengerPipe, operation: "send", reason: :uncertain) do |child|
      child.handler = proc { child.reply("event" => "send_ready", "nonce" => "private") }
    end
    assert_ipc_issue(:confirmation_phase, transport: MessengerPipe) do |child|
      child.handler = proc { child.reply("event" => "send_ready", "nonce" => "a" * 32) }
    end
    assert_ipc_issue(:confirmation_phase, transport: MessengerPipe, operation: "send", reason: :uncertain) do |child|
      child.handler = proc { child.reply("event" => "send_ready", "nonce" => "a" * 32) }
    end
  end

  def test_ipc_idle_decode_failure_reuses_worker_row
    log = Diagnostics.new
    log.track(:history) { request("history") }
    @bridge.raw("private\n")
    assert @bridge.closed.pop(timeout: 2)
    rows = log.report.lines.grep(/point=bridge_worker/)
    assert_equal 1, rows.size
    assert_match(/ipc_stage=idle .*ipc_issue=invalid_json /, rows.first)
    refute_match(/private|sensitive/, log.report)
  end

  def failure(reason, &block)
    error = assert_raises(Failure, &block)
    assert_equal reason, error.reason
    assert_nil error.cause
    refute_match(/sensitive/, error.message)
  end

  def async(&block)
    Thread.new do
      block.call
    rescue Failure => e
      e.reason
    rescue Cancelled
      :cancelled
    end
  end

  def test_credential_frames_are_scrubbed_if_queue_rejects_them
    captured = []
    @pipe.define_singleton_method(:enqueue) do |job|
      captured << [job.sensitive, job.line, job.inspect]
      raise Communicator::Failure.new(:busy)
    end
    [
      { "op" => "credentials", "password" => "synthetic" },
      { "op" => "restore_history", "pin" => "synthetic" },
      { "op" => "code", "code" => "synthetic" },
      { "op" => "pair", "phone" => "synthetic" },
      { "op" => "document", "data" => "synthetic" },
      { "op" => "send_voice", "data" => "synthetic" },
      { "op" => "download" },
      { "op" => "voice" },
      { "op" => "media" },
      { "op" => "send", "query" => { "@type" => "checkAuthenticationPassword", "password" => "synthetic" } },
      { "op" => "send", "query" => { "@type" => "setTdlibParameters", "api_hash" => "synthetic" } }
    ].each do |payload|
      failure(:busy) { @pipe.call(payload, nil) }
      sensitive, line, description = captured.last
      assert sensitive
      assert_empty line
      refute_includes description, "synthetic"
    end
  end

  def test_cancelled_media_replies_are_erased_on_either_side_of_queue_close
    [true, false].each do |early|
      token = Token.new
      frame = { "ok" => true, "data" => +"synthetic", "audio" => +"voice" }
      captured = nil
      @pipe.define_singleton_method(:enqueue) do |job|
        captured = job
        job.release_line
        deliver(job, frame) if early
        token.cancel
      end
      assert_raises(Cancelled) { request("download", token: token) }
      @pipe.send(:deliver, captured, frame) unless early
      assert_empty frame["data"]
      assert_empty frame["audio"]
    end
  end

  def test_partial_authentication_writes_release_all_buffers
    parts = []
    @bridge.define_singleton_method(:write) do |part|
      parts << part
      super(part)
    end
    assert @pipe.call({ "op" => "credentials", "password" => "synthetic" }, nil)["ok"]
    assert_equal "synthetic", @bridge.requests.pop(timeout: 1)["password"]
    assert_operator parts.size, :>, 1
    assert parts.all?(&:empty?)
  end

  def test_lazy_boot_partial_io_and_exact_single_json_line
    assert_equal 0, @pipe.starts
    payload = { "op" => "send", "text" => "Żółć\nDrugi wiersz \"cytat\" 😄" }
    @bridge.handler = proc { |data| @bridge.reply("ok" => true, "text" => data["text"]) }
    assert_equal payload["text"], @pipe.call(payload, nil)["text"]
    assert_equal payload, @bridge.requests.pop(timeout: 1)
    refute_equal File.realpath(@file).tr("\\", "/"), @pipe.path
    assert_equal File.binread(@file), File.binread(@pipe.path)
    refute File.identical?(@file, @pipe.path)
    assert_equal 0, @bridge.avail_err
    assert request["ok"]
    assert_equal 1, @pipe.starts
    refute_includes @pipe.inspect, "Żółć"
    @bridge.handler = proc { @bridge.reply("ok" => true); @bridge.exit }
    @pipe.shutdown
    assert @bridge.closed.pop(timeout: 1)
    refute @bridge.terminated
    failure(:offline) { request }
  end

  def test_different_binary_is_rejected
    File.binwrite(@file, "other fixture")
    failure(:binary) { request }
    assert_equal 0, @pipe.starts
  end

  def test_windows_helpers_keep_installation_replaceable_and_cleanup_independently
    second = Pipe.new(@assets)
    second.digest = @pipe.digest
    assert request["ok"]
    assert second.call({ "op" => "hello" }, nil)["ok"]
    refute_equal File.dirname(@pipe.path), File.dirname(second.path)
    FileUtils.mv(@dir, @dir + ".old")
    assert request["ok"]
    assert File.file?(@pipe.path)
    second.close
    assert second.instance_variable_get(:@worker).join(2)
    refute File.exist?(File.dirname(second.path))
    assert File.file?(@pipe.path)
  ensure
    second.close
  end

  def test_shutdown_reports_only_the_failure_code_and_releases_worker
    assert request["ok"]
    @bridge.handler = proc do
      @bridge.reply("ok" => false, "error" => "storage", "details" => "private")
      # The helper exits after replying to close, even on storage failure.
      @bridge.exit
    end
    log = Diagnostics.new
    client = WhatsApp.new(@pipe, log)
    2.times { client.close }
    assert @pipe.instance_variable_get(:@worker).join(3)
    assert_equal [[:wa_closing, :storage]], log.entries.map { |e| [e.stage, e.result] }
    refute_includes log.entries.inspect, "private"
    refute @bridge.terminated
  end

  def test_worker_idle_failure_preserves_origin_when_no_request_is_pending
    log = Diagnostics.new
    origin = nil
    log.action(:connect, network: "whatsapp") do
      origin = Diagnostics.current
      assert request["ok"]
    end
    @bridge.define_singleton_method(:avail) { raise IOError, "private idle data" }
    assert @pipe.instance_variable_get(:@worker).join(2)
    rows = log.operation(origin.operation).grep(/point=bridge_worker /)
    assert_equal 1, rows.size
    assert_match(/module=whatsapp .*result=offline .*ipc_stage=idle .*exception=IOError/, rows.first)
    refute_includes log.report, "private idle data"
  end

  def test_worker_shutdown_reports_release_failure_and_does_not_repeat_close
    assert request["ok"]
    @bridge.requests.pop
    @bridge.handler = proc { @bridge.reply("ok" => true); @bridge.exit }
    @bridge.define_singleton_method(:close) { raise IOError, "private close data" }
    log = Diagnostics.new
    context = nil
    log.action(:disconnect, network: "whatsapp") do
      context = Diagnostics.current
      2.times { @pipe.shutdown }
    end
    assert @pipe.instance_variable_get(:@worker).join(2)
    assert_equal "close", @bridge.requests.pop(timeout: 1)["op"]
    assert_empty @bridge.requests
    Timeout.timeout(2) { Thread.pass until log.report.include?("ipc_action=close") }
    rows = log.operation(context.operation)
    assert rows.any? { |line| line.include?("ipc_action=close") }
    assert rows.any? { |line| line.match?(/result=cleanup_failed point=bridge_worker ipc_stage=release .*exception=IOError/) }
    refute_includes log.report, "private close data"
  end

  def test_worker_never_creates_a_trace_without_a_current_log
    log = Diagnostics.new
    context = nil
    log.action(:disconnect) { context = Diagnostics.current }
    calls = []
    log.define_singleton_method(:detail) { |*, **| calls << true }
    @pipe.send(:worker_event, nil, :idle, :offline)
    assert_nil BridgePipe::PipeTrace.start(nil, "whatsapp", { "op" => "close" }, 5, 0)
    log.clear
    @pipe.send(:worker_event, context, :idle, :offline)
    log.action(:disconnect) { context = Diagnostics.current }
    log.close
    @pipe.send(:worker_event, context, :release, :cleanup_failed)
    assert_nil BridgePipe::PipeTrace.start(context, "whatsapp", { "op" => "close" }, 5, 0)
    assert_empty calls
  end

  def test_worker_idle_failure_after_log_clear_does_not_cross_profiles
    log = Diagnostics.new
    log.action(:connect, network: "whatsapp") { assert request["ok"] }
    log.clear
    @bridge.define_singleton_method(:avail) { raise IOError, "private idle data" }
    assert @pipe.instance_variable_get(:@worker).join(2)
    refute_match(/point=bridge_worker|private idle data/, log.report)
  end

  def test_worker_reports_shutdown_error_once_and_preserves_the_failure_callback
    assert request["ok"]
    @bridge.handler = proc do
      @bridge.reply("ok" => false, "error" => "storage", "details" => "private failure")
      @bridge.exit
    end
    log = Diagnostics.new
    failures = Queue.new
    log.action(:disconnect, network: "whatsapp") { @pipe.shutdown { |reason| failures << reason } }
    assert_equal :storage, failures.pop(timeout: 2)
    assert @pipe.instance_variable_get(:@worker).join(2)
    assert_empty failures
    assert_equal 1, log.report.lines.grep(/result=storage point=bridge_worker ipc_stage=shutdown/).size
    refute_includes log.report, "private failure"
  end

  def test_shutdown_terminates_a_helper_that_survives_the_grace_period
    assert request["ok"]
    waits = []
    @pipe.define_singleton_method(:wait_for_exit) { |child| waits << child.running? }
    log = Diagnostics.new
    log.action(:disconnect, network: "whatsapp") { @pipe.shutdown }
    assert @pipe.instance_variable_get(:@worker).join(3)
    assert_equal [true, false], waits
    assert @bridge.terminated
    assert_match(/result=cleanup_slow point=bridge_worker ipc_stage=terminate timeout_ms=1000/, log.report)
    refute File.exist?(File.dirname(@pipe.path))
  end

  def test_shutdown_is_idempotent_and_does_not_accept_more_work
    assert request["ok"]
    @bridge.requests.pop
    @bridge.handler = proc { @bridge.reply("ok" => true); @bridge.exit }
    2.times { @pipe.shutdown }
    failure(:offline) { request }
    assert @pipe.instance_variable_get(:@worker).join(2)
    assert_equal "close", @bridge.requests.pop(timeout: 1)["op"]
    assert_empty @bridge.requests
    refute File.exist?(File.dirname(@pipe.path))
  end

  def test_shutdown_preserves_inflight_request_and_reserves_close_on_full_queue
    @bridge.handler = nil
    offset = 0
    @pipe.define_singleton_method(:now) { super() + offset }
    active = async { request("status", timeout: 50) }
    assert @bridge.requests.pop(timeout: 2)
    queue = @pipe.instance_variable_get(:@jobs)
    waiting = 8.times.map { async { request("history", timeout: 50) } }
    200.times { break if queue.size == 8; sleep 0.005 }
    assert_equal 8, queue.size
    @pipe.shutdown
    200.times { break if queue.size == 9; sleep 0.005 }
    assert_equal 9, queue.size
    offset = 30
    @bridge.handler = proc { @bridge.reply("ok" => true); @bridge.exit }
    @bridge.reply("ok" => true)
    assert active.value["ok"]
    assert_equal [:offline] * 8, waiting.map(&:value)
    assert_equal "close", @bridge.requests.pop(timeout: 1)["op"]
    assert @pipe.instance_variable_get(:@worker).join(2)
    refute @bridge.terminated
  end

  def test_closing_an_unstarted_pipe_does_not_launch_it
    @pipe.shutdown
    failure(:offline) { request }
    assert_equal 0, @pipe.starts
  end

  def test_windows_cache_inside_installation_fails_closed
    @assets.define_singleton_method(:cache_path) { |_| @root }
    failure(:storage) { request }
    assert_equal 0, @pipe.starts
  end

  def test_cleanup_of_locked_abandoned_and_unrelated_runtime_files
    root = File.realpath(@assets.cache_path("")).tr("\\", "/")
    runtime = BridgeRuntime.new(root, @dir)
    manifest = { File.basename(@file) => @pipe.digest }
    path = runtime.prepare(@file, manifest)
    directory = File.dirname(path)
    BridgeRuntime.cleanup(directory)
    assert File.file?(path)
    runtime.instance_variable_get(:@lock).close
    other = File.join(directory, "unrelated.dat")
    File.binwrite(other, "keep")
    BridgeRuntime.cleanup(directory)
    assert_equal "keep", File.binread(other)
    File.delete(other)
    File.utime(Time.now, Time.now - 120, directory)
    next_run = BridgeRuntime.new(root, @dir)
    refute File.exist?(directory)
  ensure
    next_run&.release
    runtime&.release
  end

  def test_binary_changed_after_verification_cannot_start_or_leave_partial_files
    file = @file
    @pipe.define_singleton_method(:windows_files) do |path|
      File.binwrite(file, "different")
      super(path)
    end
    failure(:binary) { request }
    assert @pipe.instance_variable_get(:@worker).join(2)
    assert_empty Dir.children(@assets.cache_path("")).grep(BridgeRuntime::DIRECTORY)
    assert_equal 0, @pipe.starts
  end

  def test_unexpected_dll_is_rejected_and_never_deleted_as_a_known_image
    runtime = BridgeRuntime.new(@assets.cache_path(""), @dir)
    unexpected = File.join(runtime.instance_variable_get(:@directory), "unrelated.dll")
    File.binwrite(unexpected, "unrelated")
    failure(:binary) { runtime.prepare(@file, File.basename(@file) => @pipe.digest) }
    runtime.release
    assert_equal "unrelated", File.binread(unexpected)
  ensure
    runtime&.release
  end

  def test_mac_helper_selection_is_independent_of_windows_executable
    original = Programs.method(:platform_target)
    assert_equal %Q{"#{@file}"}, @pipe.send(:process_command, @file)
    Programs.define_singleton_method(:platform_target) { "osx-arm64" }
    checked = []
    @pipe.define_singleton_method(:verify_asset) { |relative, digest, executable: true| checked << [relative, digest, executable] }
    @pipe.send(:verified_path)
    assert_equal [["bin/osx-arm64/egc-whatsapp", @pipe.digest, true]], checked
    path = "/Users/Test/Library/Application Support/Elten/Łódź $1/egc-whatsapp"
    assert_equal [path, "--stdio"], @pipe.send(:process_command, path)
    assert LocalExport.send(:local_folder?, File.dirname(path))
    ["//host/folder", "folder", "https://example.invalid/path", "/tmp/bad\0file"].each do |bad|
      refute LocalExport.send(:local_folder?, bad)
    end
  ensure
    Programs.define_singleton_method(:platform_target, original)
  end

  def test_mac_declared_platform_and_mach_o_binary
    root = File.expand_path("../src", __dir__)
    metadata = File.read(File.join(root, "__app.rb"), encoding: "UTF-8").split("=end", 2).first.lines.drop(1).join
    assert_equal %w[windows-x64 osx-arm64 windows-arm64 linux-x64 linux-arm64], JSON.parse(metadata)["platforms"]
    path = File.join(root, "bin/osx-arm64/egc-whatsapp")
    assert_equal WhatsAppBuild::DIGESTS.fetch("osx-arm64"), Digest::SHA256.file(path).hexdigest
    magic, cpu, _, kind = File.binread(path, 16).unpack("V4")
    assert_equal [0xfeedfacf, 0x0100000c, 2], [magic, cpu, kind]
  end

  def test_missing_binary_is_rejected
    File.delete(@file)
    failure(:binary) { request }
    assert_equal 0, @pipe.starts
  end

  def test_other_path_with_matching_hash_is_rejected
    @assets.override = File.join(@dir, "other.txt")
    File.binwrite(@assets.override, "inert fixture")
    failure(:binary) { request }
    assert_equal 0, @pipe.starts
  end

  def test_remote_path_is_rejected_before_io
    refute @pipe.send(:local_path?, "//example.invalid/share/egc-whatsapp.exe")
    refute @pipe.send(:local_path?, "egc-whatsapp.exe")
    refute @pipe.send(:local_path?, "https://example.invalid/egc-whatsapp.exe")
  end

  def test_oversize_or_malformed_request_does_not_launch
    failure(:format) { @pipe.call({ "op" => "send", "text" => "a" * (7 * 65_536) }, nil) }
    failure(:format) { @pipe.call({ "op" => "hello", "text" => "a" * 65_536 }, nil) }
    failure(:format) { @pipe.call({ op: "hello" }, nil) }
    failure(:format) { @pipe.call({ "op" => "pair", "phone" => "sensitive\xff".b }, nil) }
    assert_equal 0, @pipe.starts
    assert request["ok"]
  end

  def test_error_allowlist_keeps_channel_and_does_not_echo_diagnostics
    @bridge.handler = proc { |data| @bridge.reply("ok" => false, "error" => data["op"]) }
    failure(:denied) { request("denied") }
    failure(:expired) { request("expired") }
    %i[media_host media_network media_response media_missing media_phone media_request media_mismatch mention_edit].each do |reason|
      failure(reason) { request(reason.to_s) }
    end
    failure(:service) { request("sensitive internal exception") }
    failure(:service) { request("binary") }
    assert_equal 1, @pipe.starts
  end

  def test_incoming_json_is_plain_data_and_nesting_is_bounded
    data = { "ok" => true, "data" => { "json_class" => "Object" } }
    assert_equal data, @pipe.send(:decode, JSON.generate(data))
    nested = 35.times.reduce(0) { |value, _| [value] }
    failure(:format) { @pipe.send(:decode, JSON.generate("ok" => true, "data" => nested)) }
  end

  def test_oversized_response_closes_channel
    @bridge.handler = proc { @bridge.advertised_size = WhatsAppPipe::RESPONSE_LIMIT + 1 }
    failure(:format) { request }
    failure(:offline) { request }
    assert_equal 1, @pipe.starts
  end

  def test_malformed_frame_does_not_leak_payload_or_restart
    @bridge.handler = proc { @bridge.raw("sensitive broken JSON\n") }
    failure(:format) { request }
    assert @bridge.closed.pop(timeout: 1)
    failure(:offline) { request }
    assert_equal 1, @pipe.starts
  end

  def test_invalid_utf8_is_rejected
    @bridge.handler = proc { @bridge.raw("{\"ok\":true,\"id\":\"\xFF\"}\n".b) }
    failure(:format) { request }
    failure(:offline) { request }
  end

  def test_last_response_can_be_read_after_normal_exit
    @bridge.handler = proc do
      @bridge.reply("ok" => true)
      @bridge.exit
    end
    assert request("logout")["ok"]
    failure(:offline) { request }
    assert_equal 1, @pipe.starts
  end

  def test_partial_frame_and_eof
    @bridge.handler = proc do
      @bridge.raw('{"ok"')
      @bridge.exit
    end
    failure(:offline) { request }
    failure(:offline) { request }
    assert_equal 1, @pipe.starts
  end

  def test_failed_write_does_not_retry_send
    @bridge.write_error = true
    failure(:uncertain) { request("send") }
    failure(:offline) { request("send") }
    assert_equal 1, @pipe.starts
  end

  def test_cancel_before_launch
    token = Token.new
    token.cancel
    assert_raises(Cancelled) { request(token: token) }
    assert_equal 0, @pipe.starts
  end

  def test_cancelled_poll_is_drained_before_the_next_request
    token = Token.new
    @bridge.handler = nil
    first = async { request("snapshot", token: token, timeout: 3) }
    assert_equal "snapshot", @bridge.requests.pop(timeout: 1)["op"]
    token.cancel
    assert_equal :cancelled, first.value
    next_call = async { request("history", timeout: 3) }
    assert_nil @bridge.requests.pop(timeout: 0.06)
    @bridge.reply("ok" => true, "result" => "old snapshot")
    assert_equal "history", @bridge.requests.pop(timeout: 1)["op"]
    @bridge.reply("ok" => true, "result" => "history")
    assert_equal "history", next_call.value.fetch("result")
    assert_equal 1, @pipe.starts
  end

  def test_queued_cancelled_or_expired_command_is_never_sent
    @bridge.handler = nil
    slow = async { request("snapshot", timeout: 3) }
    assert_equal "snapshot", @bridge.requests.pop(timeout: 1)["op"]
    token = Token.new
    queued = async { request("send", token: token) }
    failure(:timeout) { request("send", timeout: 0.05) }
    token.cancel
    assert_equal :cancelled, queued.value
    @bridge.reply("ok" => true)
    assert slow.value["ok"]
    @bridge.handler = proc { @bridge.reply("ok" => true) }
    assert request["ok"]
    assert_equal "hello", @bridge.requests.pop(timeout: 1)["op"]
    assert_empty @bridge.requests
  end

  def test_cancel_or_expiry_while_waiting_for_write_lock_never_starts_a_command
    start_bridge_before_timeout
    waiting = Queue.new
    @pipe.define_singleton_method(:write_line) do |job, &before|
      waiting << job if job.sending
      super(job, &before)
    end
    offset = 0
    @pipe.define_singleton_method(:now) { super() + offset }
    [:cancelled, :timeout].each do |reason|
      @pipe.instance_variable_get(:@write_lock).synchronize do
        token = Token.new
        action = async { request("delete", token: token, timeout: 3) }
        job = waiting.pop(timeout: 2)
        refute_nil job
        refute job.started
        reason == :cancelled ? token.cancel : offset += 4
        assert_equal reason, action.value
        assert job.reply.closed?
      end
      assert_equal "history", request("history").fetch("operation")
      assert_equal({ "op" => "history" }, @bridge.requests.pop(timeout: 1))
      assert_empty @bridge.requests
    end
    assert_equal 1, @pipe.starts
  end

  def test_cancel_during_partial_write_finishes_one_frame_and_drains_its_reply
    start_bridge_before_timeout
    written = Queue.new
    resume = Queue.new
    paused = false
    @bridge.define_singleton_method(:write) do |bytes|
      size = super(bytes)
      unless paused
        paused = true
        written << size
        resume.pop(timeout: 3)
      end
      size
    end
    token = Token.new
    action = async { request("send", token: token, timeout: 5) }
    assert_equal 3, written.pop(timeout: 2)
    token.cancel
    assert_equal :cancelled, action.value
    assert_empty @bridge.requests
    resume << true
    assert_equal "history", request("history", timeout: 3).fetch("operation")
    assert_equal ["send", "history"], 2.times.map { @bridge.requests.pop(timeout: 1)["op"] }
    assert_empty @bridge.requests
    assert_equal 1, @pipe.starts
  ensure
    resume&.push(true)
  end

  def test_cancel_after_full_write_does_not_repeat_or_retract_the_command
    @bridge.handler = nil
    token = Token.new
    action = async { request("delete", token: token, timeout: 5) }
    assert_equal "delete", @bridge.requests.pop(timeout: 2)["op"]
    token.cancel
    assert_equal :cancelled, action.value
    @bridge.handler = proc { |payload| @bridge.reply("ok" => true, "operation" => payload["op"]) }
    @bridge.reply("ok" => true, "operation" => "delete")
    assert_equal "history", request("history", timeout: 3).fetch("operation")
    assert_equal "history", @bridge.requests.pop(timeout: 1)["op"]
    assert_empty @bridge.requests
    assert_equal 1, @pipe.starts
  end

  def test_close_releases_inflight_and_pending_calls
    @bridge.handler = nil
    active = async { request("status", timeout: 3) }
    assert @bridge.requests.pop(timeout: 1)
    queued = async { request("history", timeout: 3) }
    @pipe.close
    @pipe.close
    assert @bridge.closed.pop(timeout: 1)
    assert_equal :offline, active.value
    assert_equal :offline, queued.value
    assert @bridge.terminated
  end

  def test_close_does_not_wait_for_blocked_io
    @bridge.block_write = true
    active = async { request("hello", timeout: 3) }
    assert @bridge.writing.pop(timeout: 1)
    log = Diagnostics.new
    log.action(:disconnect) { @pipe.close }
    assert @bridge.closed.pop(timeout: 2)
    assert @bridge.terminated
    assert_equal :offline, active.value
    rows = log.report.lines.grep(/result=cleanup_slow point=bridge_worker /)
    assert_equal 1, rows.size
    assert_match(/ipc_stage=join timeout_ms=250 .*worker_stack=.*whatsapp_pipe.rb:/, rows.first)
  end

  def test_timeout_prevents_reuse
    start_bridge_before_timeout
    @bridge.handler = nil
    failure(:timeout) { request(timeout: 0.15) }
    assert @bridge.closed.pop(timeout: 1)
    failure(:offline) { request }
    assert_equal 1, @pipe.starts
  end

  def test_late_download_is_drained_before_the_next_request
    start_bridge_before_timeout
    @bridge.handler = proc { @bridge.raw('{"ok":true,') }
    failure(:timeout) { request("download", timeout: 0.15) }
    assert_equal "download", @bridge.requests.pop(timeout: 1)["op"]
    @bridge.handler = proc { |data| @bridge.reply("ok" => true, "operation" => data["op"]) }
    next_call = async { request("history") }
    assert_nil @bridge.requests.pop(timeout: 0.06)
    @bridge.raw('"operation":"download"}' + "\n")
    assert_equal "history", next_call.value.fetch("operation")
    assert_equal 1, @pipe.starts
    refute @bridge.terminated
  end

  def test_late_voice_frame_cannot_disconnect_whatsapp_or_reach_another_chat
    start_bridge_before_timeout
    @bridge.handler = proc { @bridge.raw('{"ok":true,') }
    data = { "op" => "voice_call", "action" => "audio" }
    failure(:timeout) { @pipe.call(data, nil, timeout: 0.15) }
    assert_equal data, @bridge.requests.pop(timeout: 1)
    @bridge.handler = proc { |q| @bridge.reply("ok" => true, "operation" => q["op"]) }
    next_call = async { request("history") }
    assert_nil @bridge.requests.pop(timeout: 0.06)
    @bridge.raw('"audio":"AAAA"}' + "\n")
    assert_equal({ "ok" => true, "operation" => "history" }, next_call.value)
    assert_equal 1, @pipe.starts
    refute @bridge.terminated
  end

  def test_download_without_a_reply_still_closes_after_five_seconds_of_grace
    start_bridge_before_timeout
    offset = 0
    @pipe.define_singleton_method(:now) { super() + offset }
    @bridge.handler = nil
    failure(:timeout) { request("download", timeout: 0.15) }
    assert_nil @bridge.closed.pop(timeout: 0.06)
    offset = 5
    assert @bridge.closed.pop(timeout: 1)
    assert @bridge.terminated
    failure(:offline) { request }
  end

  def test_blocked_download_write_has_no_grace_period
    start_bridge_before_timeout
    @bridge.block_write = true
    failure(:timeout) { request("download", timeout: 0.15) }
    assert @bridge.closed.pop(timeout: 1)
    assert @bridge.terminated
  end

  def test_telegram_drains_late_pcm_and_preserves_a_late_update_for_the_next_receive
    @pipe = TelegramPipe.new(@assets)
    bridge = @bridge
    @pipe.define_singleton_method(:launch) { bridge }
    @bridge.handler = nil
    event = { "@type" => "updateConnectionState", "state" => { "@type" => "connectionStateReady" } }
    receive = { "op" => "receive", "timeout_ms" => 0 }
    audio = { "op" => "live", "query" => { "action" => "audio" } }
    failure(:timeout) { @pipe.call(receive, nil, timeout: 0.15) }
    assert_equal receive, @bridge.requests.pop(timeout: 1)
    @bridge.reply("ok" => true, "event" => event)
    failure(:timeout) { @pipe.call(audio, nil, timeout: 0.15) }
    assert_equal audio, @bridge.requests.pop(timeout: 1)
    @bridge.reply("ok" => true, "audio" => "old")
    assert_equal event, @pipe.call(receive, nil)["event"]
    assert_empty @bridge.requests
    @bridge.handler = proc { @bridge.reply("ok" => true, "audio" => "current") }
    assert_equal "current", @pipe.call(audio, nil, timeout: 1)["audio"]
    refute @bridge.terminated
  end

  def test_telegram_does_not_extend_download_deadlines
    @pipe = TelegramPipe.new(@assets)
    bridge = @bridge
    @pipe.define_singleton_method(:launch) { bridge }
    @bridge.handler = nil
    failure(:timeout) { request("download", timeout: 0.15) }
    assert @bridge.closed.pop(timeout: 1)
    assert @bridge.terminated
  end
end
