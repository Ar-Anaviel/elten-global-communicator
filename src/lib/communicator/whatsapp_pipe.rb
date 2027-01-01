require "digest/sha2"
require "json"

module Communicator
  class BridgePipe
    include VoiceChannel
    REQUEST_LIMIT = 64 * 1024
    TEXT_OPERATIONS = %w[send edit start_chat forward group_change].freeze
    RESPONSE_LIMIT = 12 * 1024 * 1024
    CHUNK = 64 * 1024
    ERRORS = %i[offline timeout expired format busy unavailable readonly uncertain service unsupported denied storage
      media_host media_network media_response media_missing media_phone media_request media_mismatch media_storage group_unavailable]
      .to_h { |reason| [reason.to_s, reason] }.freeze
    AUTH_QUERIES = %w[setTdlibParameters setAuthenticationPhoneNumber setAuthenticationEmailAddress
      checkAuthenticationEmailCode checkAuthenticationCode checkAuthenticationPassword].freeze
    Request = Struct.new(:line, :deadline, :sending, :reply, :started, :token, :drain_until, :sensitive, :closing, :streaming,
      :diagnostic, :album_size, :receiving) do
      def inspect = "#<BridgePipe::Request>"

      def release_line
        sensitive ? Secrets.erase(line) : line&.clear
        self.line = nil
      end

      def draining?
        line.nil? && !drain_until.nil?
      end

      def abandoned?
        return true if reply.closed?
        token&.raise_if_cancelled!
        false
      rescue StandardError
        true
      end
    end

    # Keep only fixed categories and timings. In particular, do not keep the
    # request, query, nonce, identifiers or raw transport buffers in the trace.
    class PipeTrace
      OPERATIONS = DiagnosticTrace::ENUMS.fetch(:ipc_action).to_h { |name| [name.to_s, name] }.merge(
        "info" => :message_info, "credentials" => :login, "pair" => :login, "code" => :login,
        "method" => :login, "restore_history" => :restore, "start_chat" => :send, "probe_phone" => :contacts,
        "reject_call" => :call, "call_desktop" => :call, "call_thread" => :call, "receive" => :td_query,
        "resume" => :restore, "poll" => :status
      ).freeze
      QUERIES = { "sendMessage" => :send, "sendMessageAlbum" => :album, "editMessageText" => :edit, "forwardMessages" => :forward,
        "deleteMessages" => :delete_message,
        "addMessageReaction" => :react, "removeMessageReaction" => :react, "toggleChatIsPinned" => :pin,
        "downloadFile" => :download, "readFilePart" => :td_file, "writeGeneratedFilePart" => :td_file,
        "finishFileGeneration" => :td_file, "getChatHistory" => :history, "getMessage" => :message_info,
        "viewMessages" => :read_message, "toggleChatIsMarkedAsUnread" => :read, "sendChatAction" => :typing,
        "getChats" => :chats, "getMessages" => :history, "getMessageProperties" => :message_info,
        "getFile" => :td_file, "cancelDownloadFile" => :td_file, "deleteFile" => :td_file,
        "setChatNotificationSettings" => :mute, "getAuthorizationState" => :login }.freeze
      DURATIONS = { launch: :ipc_launch_ms, write: :ipc_write_ms, confirm: :ipc_write_ms, read: :ipc_read_ms }.freeze
      attr_accessor :queued_at, :started_at, :media, :worker_error
      attr_reader :fields, :context

      def self.start(context, network, payload, timeout, time)
        payload = {} unless payload.is_a?(Hash)
        op = payload["op"]
        query = payload["query"] if payload["query"].is_a?(Hash)
        action = op == "live" ? query&.fetch("action", nil) : payload["action"]
        voice = %w[voice_call live].include?(op)
        return if voice && action == "audio"
        return unless context&.log&.active_context?(context)
        kind = OPERATIONS.fetch(op, :other)
        quiet = %w[status receive poll typing recording presence].include?(op) || (voice && action == "poll") ||
          (context.background && op == "snapshot")
        if network == "telegram" && op == "send" && query
          type = query["@type"]
          kind = AUTH_QUERIES.include?(type) ? :login : QUERIES.fetch(type, :td_query)
          kind = :unread if type == "toggleChatIsMarkedAsUnread" && query["is_marked_as_unread"] == true
          quiet ||= %w[readFilePart writeGeneratedFilePart sendChatAction].include?(type)
        elsif network == "messenger" && op == "read" && payload["single"] == true
          kind = :read_message
        end
        trace = new(context, network, time, kind, quiet)
        trace.fields[:ipc_transfer] = true if payload.key?("transfer") || op == "album"
        if timeout.is_a?(Numeric) && timeout.finite? && timeout.between?(0, 7200)
          trace.fields[:ipc_timeout_ms] = (timeout * 1000).round
        end
        trace
      end

      def initialize(context, network, time, kind, quiet)
        @context, @network, @quiet = context, network, quiet
        @since = time
        @fields = { ipc_action: kind, ipc_stage: :encode, ipc_reads: 0, ipc_writes: 0 }
      end

      def inspect = "#<BridgePipe::PipeTrace>"

      def stage(name, time)
        duration(@fields, time)
        @fields[:ipc_stage] = name
        @since = time
      end

      def received(time)
        @fields[:ipc_first_ms] ||= elapsed(@since, time)
        @fields[:ipc_reads] += 1
      end

      def read_result(code)
        return unless @network == "messenger" && %i[read read_message].include?(@fields[:ipc_action])
        reason = DiagnosticTrace::ENUMS.fetch(:read_reason).find { |item| item.to_s == code }
        @fields[:read_reason] = reason if reason
      end

      def report(time, result = nil, error: nil, abandoned: false, late: false)
        result ||= error ? @context.log.trace_error(error) : :ok
        return if @quiet && result == :ok && !@fields[:ipc_retry] && !abandoned
        values = @fields.dup
        fault = @worker_error || error
        values[:ipc_issue] ||= fault.ipc_issue if fault.is_a?(Failure) && fault.ipc_issue
        duration(values, time)
        values[:ipc_stage] = :drain if late && !@worker_error
        started = @started_at || (@queued_at ? time : @since)
        @context.log.bridge(@context, @network, queue_ms: elapsed(@queued_at || started, started), run_ms: elapsed(started, time),
          trace: @media, abandoned: abandoned, error: @worker_error, result: result, **values)
      rescue EltenAPI::Tasks::Cancelled, EltenAPI::Tasks::TimedOut
        raise
      rescue StandardError
        # A diagnostic failure must not change delivery or retry a send.
        nil
      end

      private

      def elapsed(start, finish) = [((finish - start) * 1000).round, 0].max

      def duration(fields, time)
        key = DURATIONS[fields[:ipc_stage]]
        fields[key] = fields.fetch(key, 0) + elapsed(@since, time) if key
      end
    end

    def initialize(host)
      @host = host
      @jobs = SizedQueue.new(8)
      @lock = Mutex.new
      @write_lock = Mutex.new
      @voice_lock = Mutex.new
      @voice_buffer = +"".b
      @voice_sequence = 0
      @events = []
      @line = +"".b
    end

    def drain_calls
      @lock.synchronize do
        batch, @events = @events, []
        batch
      end
    end

    def inspect
      "#<#{self.class}>"
    end


    def call(payload, token, timeout: 12)
      context = Diagnostics.current
      trace = PipeTrace.start(context, bridge_network, payload, timeout, now) if context
      token&.raise_if_cancelled!
      raise Failure.new(:timeout) unless timeout.is_a?(Numeric) && timeout.finite? && timeout.positive?
      deadline = now + timeout
      line = encode(payload)
      sending = %w[edit react delete forward start_chat group_change pin document album send_voice send_poll].include?(payload["op"]) || (payload["op"] == "send" &&
        (!payload.key?("query") || %w[sendMessage sendMessageAlbum forwardMessages editMessageText deleteMessages addMessageReaction removeMessageReaction toggleChatIsPinned].include?(payload.dig("query", "@type"))))
      job = Request.new(line, deadline, sending, Queue.new, false, token)
      job.album_size = payload["items"].size if payload["op"] == "album" && payload["items"].is_a?(Array)
      job.diagnostic = trace
      trace.fields[:ipc_sending] = true if trace && sending
      job.closing = payload["op"] == "close"
      job.sensitive = sensitive?(payload)
      job.receiving = payload["op"] == "receive"
      job.streaming = (payload["op"] == "voice_call" && payload["action"] == "audio") ||
        (payload["op"] == "live" && payload["query"].is_a?(Hash) && payload["query"]["action"] == "audio")
      voice = payload["op"] == "voice_call"
      if voice && @voice_active && %w[audio poll end].include?(payload["action"])
        if trace
          trace.started_at = now
          trace.stage(:voice, trace.started_at)
        end
        return voice_exchange(payload, job)
      end
      pcm_update = timeout <= 1 && ((job.receiving && payload["timeout_ms"] == 0) ||
        (payload["op"] == "send" && payload["query"].is_a?(Hash) && payload["query"]["@type"] == "finishFileGeneration"))
      job.drain_until = deadline + 5 if voice || job.streaming || pcm_update ||
        (is_a?(WhatsAppPipe) && %w[download voice].include?(payload["op"]))
      if trace
        trace.queued_at = now
        trace.stage(:enqueue, trace.queued_at)
      end
      enqueue(job)
      queued = true
      result = nil
      loop do
        token&.raise_if_cancelled!
        remaining = deadline - now
        if remaining <= 0
          close if job.started && !job.draining?
          raise Failure.new(job.started && job.sending ? :uncertain : :timeout)
        end
        result = job.reply.pop(timeout: [remaining, 0.02].min)
        next unless result
        raise result if result.is_a?(Failure)
        raise Failure.new(result) if result.is_a?(Symbol)
        enable_voice_channel(payload, result) if voice && %w[dial dial_group join_group accept].include?(payload["action"])
        return result
      end
    rescue StandardError => e
      error = e
      raise
    ensure
      job&.release_line unless queued
      job&.reply&.close
      # Cancellation can race with the worker delivering an already decoded
      # reply. A closed queue will return immediately even if it is empty.
      Secrets.erase_media(job.reply.pop) if job&.sensitive
      trace&.report(now, error: error, abandoned: queued && !result)
    end

    def shutdown(&on_failure)
      context = Diagnostics.current
      timeout = @lock.synchronize do
        return if @stopping || @jobs.closed?
        @stopping = true
        unless @worker
          @jobs.close
          return
        end
        # Reserve one slot for close even if all eight ordinary slots are in use.
        # Allow the in-flight request its own deadline before timing out close.
        @shutdown_context = context
        @jobs.max += 1
        25 + [@active_deadline.to_f - now, 0].max
      end
      Thread.new do
        begin
          if context&.log&.active_context?(context)
            context.log.with_context(context) { call({ "op" => "close" }, nil, timeout: timeout) }
          else
            call({ "op" => "close" }, nil, timeout: timeout)
          end
        rescue Failure => e
          worker_event(context, :shutdown, e.reason, error: e)
          on_failure&.call(e.reason)
        rescue StandardError => e
          worker_event(context, :shutdown, :cleanup_failed, error: e)
          on_failure&.call(:error)
        ensure
          close
        end
      end
      nil
    end

    def close
      worker = @lock.synchronize do
        return if @jobs.closed?
        @shutdown_context ||= Diagnostics.current
        @jobs.close
        @worker
      end
      return unless worker
      Thread.new do
        stage = :join
        unless worker.join(0.25)
          worker_event(@shutdown_context, stage, :cleanup_slow, worker_stack: worker, timeout_ms: 250)
          stage = :terminate
          @lock.synchronize { @process&.terminate }
        end
      rescue StandardError => e
        worker_event(@shutdown_context, stage, :cleanup_failed, error: e)
      end
      nil
    end

    private

    def worker_event(context, stage, result, **fields)
      return unless context&.log&.active_context?(context)
      fields[:ipc_issue] = fields[:error].ipc_issue if fields[:error].is_a?(Failure)
      context.log.detail(:bridge_worker, result, context: context, network: bridge_network,
        ipc_stage: stage, location: caller_locations(1, 1).first, **fields)
    rescue StandardError
      # Reporting must not prevent release of the process or its runtime.
      nil
    end

    def bridge_network
      case self
      when WhatsAppPipe then "whatsapp"
      when MessengerPipe then "messenger"
      else "telegram"
      end
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def sensitive?(payload)
      %w[credentials code restore_history pair voice_call send_voice send_poll document album download voice media receive group_change].include?(payload["op"]) ||
        (TEXT_OPERATIONS.include?(payload["op"]) && payload.key?("text")) ||
        (payload["op"] == "send" && payload["query"].is_a?(Hash) && AUTH_QUERIES.include?(payload.dig("query", "@type")))
    end

    def encode(payload)
      unless payload.is_a?(Hash) && payload.keys.all?(String) && payload["op"].is_a?(String) && !payload["op"].empty?
        raise Failure.new(:format, ipc_issue: :request_format)
      end
      line = JSON.generate(payload).force_encoding(Encoding::BINARY) << "\n"
      limit = REQUEST_LIMIT
      # JSON control escapes occupy up to six bytes per unit. Keep the smaller
      # control-frame bound for every operation without a message body.
      if is_a?(WhatsAppPipe) || is_a?(MessengerPipe)
        limit += Document::MAX_BASE64_BYTES if %w[document send_voice].include?(payload["op"])
        if payload["text"].is_a?(String) && !payload["text"].empty?
          network = is_a?(WhatsAppPipe) ? "whatsapp" : "messenger"
          if %w[document album].include?(payload["op"])
            limit += 6 * MessageLimits::CAPTION_DEFAULTS.fetch(network)
          elsif TEXT_OPERATIONS.include?(payload["op"])
            limit += 6 * MessageLimits::DEFAULTS.fetch(network)
          end
        end
      elsif is_a?(TelegramPipe) && payload["op"] == "send" && payload["query"].is_a?(Hash) &&
          %w[sendMessage sendMessageAlbum editMessageText].include?(payload.dig("query", "@type"))
        limit += 6 * MessageLimits::TELEGRAM_BYTES
      end
      if line.bytesize > limit
        Secrets.erase(line) if sensitive?(payload)
        raise Failure.new(:format, ipc_issue: :request_limit)
      end
      line
    rescue JSON::JSONError, EncodingError, TypeError, ArgumentError
      raise Failure.new(:format, ipc_issue: :request_format), cause: nil
    end

    def enqueue(job)
      @lock.synchronize do
        job.diagnostic.fields[:ipc_depth] = @jobs.size if job.diagnostic
        if @jobs.closed? || (@stopping && !job.closing)
          job.diagnostic&.stage(:closed, now)
          raise Failure.new(:offline)
        end
        start_worker unless @worker
        job.diagnostic&.stage(:queued, now)
        @jobs.push(job, true)
      end
    rescue ClosedQueueError
      job.diagnostic&.stage(:closed, now)
      raise Failure.new(:offline), cause: nil
    rescue ThreadError
      job.diagnostic&.stage(:enqueue, now)
      raise Failure.new(:busy), cause: nil
    end

    def start_worker
      # Idle input belongs to the bridge lifetime, not the last user request.
      origin = Diagnostics.current
      @worker = Thread.new { serve(origin) }
    end

    def serve(origin = nil)
      current = nil
      loop do
        current = @process ? @jobs.pop(timeout: 0.1) : @jobs.pop
        unless current
          break if @jobs.closed?
          read_idle
          next
        end
        begin
          raise Failure.new(:offline) if @jobs.closed?
          exchange(current) unless current.abandoned?
        ensure
          @lock.synchronize { @active_deadline = nil }
          current.release_line
        end
        current = nil
      end
    rescue StandardError => e
      failed = e.is_a?(Failure) ? e.reason : :offline
      current.diagnostic.worker_error = e if current&.diagnostic
      worker_event(origin, :idle, failed, error: e) unless current || @jobs.closed?
    ensure
      @jobs.close
      Secrets.erase(@line)
      Secrets.erase_media(@late_update)
      @late_update = nil
      if current
        deliver(current, current.started && current.sending ? :uncertain : (failed || :offline))
      end
      while (waiting = @jobs.pop)
        waiting.release_line
        waiting.diagnostic&.stage(:closed, now)
        deliver(waiting, :offline)
      end
      failure_context = current ? current.diagnostic&.context : origin if failed && !@stopping
      release_process(failed, @shutdown_context || failure_context)
    end

    def deliver(job, value, late_reply: nil)
      job.reply.push(value)
    rescue ClosedQueueError
      Secrets.erase_media(value) if job.sensitive
      late_reply ||= value if job.started
      nil
    ensure
      if job.diagnostic && late_reply
        result = late_reply.is_a?(Failure) ? late_reply.reason : (late_reply.is_a?(Symbol) ? late_reply : :ok)
        job.diagnostic.report(now, result, abandoned: true, late: true)
      end
    end

    def exchange(job)
      trace = job.diagnostic
      trace.started_at = now if trace
      return deliver(job, :timeout) if now >= job.deadline
      @lock.synchronize do
        return deliver(job, :offline) if @stopping && !job.closing
        @active_deadline = job.drain_until || job.deadline
      end
      return deliver(job, :offline) if job.closing && !@process
      if job.receiving && @late_update
        return if job.abandoned?
        update, @late_update = @late_update, nil
        return deliver(job, update)
      end
      unless @process
        trace&.stage(:launch, now)
        @process = trace ? trace.context.log.with_context(trace.context) { launch } : launch
      end
      return deliver(job, :timeout) if now >= job.deadline
      if @jobs.closed? || !@process.running?
        trace&.stage(@jobs.closed? ? :closed : :exit, now)
        raise Failure.new(:offline, ipc_issue: @jobs.closed? ? nil : :process_exit)
      end
      trace&.stage(:idle, now)
      read_idle
      return if job.abandoned?
      trace&.stage(:write, now)
      write_line(job) do
        # Audio can own the pipe while a queued command is cancelled or
        # expires. Until the first write we can abandon it without a reply.
        return if job.abandoned?
        return deliver(job, :timeout) if now >= job.deadline
        return deliver(job, :offline) if @stopping && !job.closing
      end
      response = read_response(job)
      if response["event"] == "send_ready"
        trace&.stage(:confirm, now)
        confirm_pending_send(job, response)
        # This flags the Messenger handshake, not successful delivery.
        trace.fields[:ipc_confirm] = true if trace
        response = read_response(job)
        raise Failure.new(:format, ipc_issue: :confirmation_phase) unless response.key?("ok")
      end
      if trace
        trace.stage(:reply, now)
        trace.media = response.delete("media_trace")
        trace.read_result(response["read_reason"]) if response.key?("read_reason")
        trace.fields[:ipc_retry] = true if response["retry"] == true
      end
      if job.draining? && now >= job.deadline
        # A late audio frame is disposable, a TDLib update is still needed
        # by the next reader of this same connection.
        if job.receiving && response["ok"] && response["event"].is_a?(Hash)
          @late_update = response
        else
          Secrets.erase_media(response) if job.sensitive
        end
        # The caller timed out. Keep the actual outcome of the drained frame
        # in the trace only, even when the reply queue has already closed.
        late_reply = response["ok"] ? :ok : failure_reply(response) if trace
        return deliver(job, :timeout, late_reply: late_reply)
      end
      Secrets.erase_media(response) if job.sensitive && !response["ok"]
      confirmed = response["confirmed_count"]
      if !response["ok"] && job.album_size && confirmed.is_a?(Integer) && confirmed.between?(1, job.album_size - 1)
        deliver(job, AlbumFailure.new(confirmed, job.album_size))
      else
        deliver(job, response["ok"] ? response : failure_reply(response))
      end
    end

    def failure_reply(response)
      self.class::ERRORS.fetch(response["error"], :service)
    end

    def write_line(job)
      @write_lock.synchronize do
        if block_given?
          yield
        else
          # The voice channel runs directly on the caller's thread.
          job.token&.raise_if_cancelled!
        end
        write_frame(job)
      end
    end

    def write_frame(job)
      offset = 0
      while offset < job.line.bytesize
        # A partial line cannot be abandoned at its deadline. Finish it and
        # discard its late reply by sequence, or shut down the damaged pipe.
        check_connection(job) if offset.zero?
        raise Failure.new(:offline, ipc_issue: offset.positive? ? :short_write : nil) if @jobs.closed?
        # A normal authentication request fits in one write. Avoid a second
        # copy and scrub any remaining slices after a partial pipe write.
        part = offset.zero? && job.line.bytesize <= CHUNK ? job.line : job.line.byteslice(offset, CHUNK)
        begin
          job.started = true if offset.zero?
          written = @process.write(part)
          job.diagnostic.fields[:ipc_writes] += 1 if job.diagnostic
        ensure
          Secrets.erase(part) if job.sensitive && !part.equal?(job.line)
        end
        unless written.positive? && written <= job.line.bytesize - offset
          raise Failure.new(:offline, ipc_issue: offset.positive? ? :short_write : :write_failed)
        end
        offset += written
      end
      job.release_line
    rescue StandardError => e
      if job.diagnostic && !e.is_a?(Failure)
        job.diagnostic.fields[:ipc_issue] = offset.positive? ? :short_write : :write_failed
      end
      close if offset.positive?
      raise
    end

    def read_idle
      while @process.avail.positive?
        raise Failure.new(:offline) if @jobs.closed?
        read_chunk(false)
      end
    end

    # Even an idle pipe or a public command can carry a private event.
    # Only the parsed result is retained, never its raw transport buffers.
    def read_chunk(expect_response, trace = nil)
      size = @process.avail
      raise Failure.new(:format, ipc_issue: :response_limit) if size > RESPONSE_LIMIT
      chunk = @process.read([size, CHUNK].min).force_encoding(Encoding::BINARY)
      raise Failure.new(:offline, ipc_issue: @line.empty? ? :empty_read : :partial_reply) if chunk.empty?
      trace&.received(now)
      response = nil
      chunk.each_line do |part|
        @line << part
        raise Failure.new(:format, ipc_issue: :response_limit) if @line.bytesize > RESPONSE_LIMIT
        next unless part.end_with?("\n")
        frame = decode(@line)
        Secrets.erase(@line)
        @line = +"".b
        if frame["event"] == "call"
          @lock.synchronize do
            @events.shift if @events.size >= 64
            @events << frame
          end
        else
          raise Failure.new(:format, ipc_issue: :unexpected_reply) unless expect_response && !response
          response = frame
        end
      ensure
        Secrets.erase(part)
      end
      response
    rescue Failure => e
      trace&.stage(e.reason == :format ? :decode : :exit, now)
      raise
    ensure
      Secrets.erase(chunk)
    end

    def read_response(job)
      job.diagnostic&.stage(:read, now)
      loop do
        check_connection(job)
        discard_errors
        size = @process.avail
        if size.zero?
          break unless @process.running? || @process.avail.positive?
          sleep(job.streaming ? 0.002 : 0.01)
          next
        end
        response = read_chunk(true, job.diagnostic)
        return response if response
      end
      job.diagnostic&.stage(:exit, now)
      raise Failure.new(:offline, ipc_issue: @line.empty? ? :process_exit : :partial_reply)
    end

    def check_connection(job)
      raise Failure.new(:offline) if @jobs.closed?
      raise Failure.new(:timeout) if now >= (job.draining? ? job.drain_until : job.deadline)
    end

    def decode(line)
      line.force_encoding(Encoding::UTF_8)
      raise Failure.new(:format, ipc_issue: :invalid_utf8) unless line.valid_encoding?
      # JSON.parse returns plain data by default. JSON 3 removed create_additions.
      result = JSON.parse(line, max_nesting: 32)
      raise Failure.new(:format, ipc_issue: :invalid_frame) unless result.is_a?(Hash)
      if result.key?("ok")
        unless [true, false].include?(result["ok"]) && !%w[call send_ready].include?(result["event"])
          raise Failure.new(:format, ipc_issue: result["event"] == "send_ready" ? :invalid_confirmation : :invalid_frame)
        end
      elsif result["event"] == "send_ready"
        raise Failure.new(:format, ipc_issue: :confirmation_phase) unless is_a?(MessengerPipe)
        unless result.keys.sort == %w[event nonce] && result["nonce"].is_a?(String) && result["nonce"].match?(/\A[0-9a-f]{32}\z/)
          raise Failure.new(:format, ipc_issue: :invalid_confirmation)
        end
      else
        raise Failure.new(:format, ipc_issue: :invalid_frame) unless result["event"] == "call"
        raise Failure.new(:format, ipc_issue: :response_limit) if line.bytesize > 4096
      end
      result
    rescue JSON::JSONError
      raise Failure.new(:format, ipc_issue: :invalid_json), cause: nil
    end

    def launch
      path = verified_path
      raise Failure.new(:offline) if @jobs.closed?
      unless Communicator.posix?
        cache = runtime_cache
        raise Failure.new(:storage) unless local_path?(cache)
        @runtime = BridgeRuntime.new(cache, @host.asset_path(""))
        path = @runtime.prepare(path, windows_files(path))
      end
      raise Failure.new(:offline) if @jobs.closed? || @stopping
      start_process(path)
    end

    def windows_files(path)
      { File.basename(path) => expected_sha256(Communicator.binary_target) }
    end

    def runtime_cache
      @host.cache_path("")
    rescue StandardError
      raise Failure.new(:storage), cause: nil
    end

    def start_process(path)
      directory = process_directory
      raise Failure.new(:storage) if directory && !local_path?(directory)
      EltenAPI::ChildProc.new(process_command(path, directory), path: File.dirname(path), show_window: false)
    end

    def process_directory
      service = case self
      when WhatsAppPipe then "WhatsApp"
      when MessengerPipe then "Messenger"
      end
      if service && Session.logged? && !Session.name.to_s.empty?
        profile = service == "WhatsApp" ? WhatsApp.profile : Messenger.profile
        SessionFiles.new(@host, service, profile).prepare
      end
    end

    def process_command(path, directory = nil)
      if directory
        return [path, "--data-dir", directory] if Communicator.posix?
        return %Q{"#{path}" --data-dir "#{directory}"}
      end
      # On Unix ChildProc passes argv to Open3. Keep paths out of the shell.
      Communicator.posix? ? [path, "--stdio"] : %Q{"#{path}"}
    end

    def verified_path
      target = Communicator.binary_target
      suffix = target.start_with?("windows-") ? ".exe" : ""
      verify_asset("bin/#{target}/#{self.class::HELPER}#{suffix}", expected_sha256(target))
    end

    def expected_sha256(target)
      self.class::BUILD::DIGESTS.fetch(target)
    end

    def verify_asset(relative, digest, executable: true)
      root = @host.asset_path("")
      path = @host.asset_path(relative)
      raise Failure.new(:binary) unless local_path?(root) && local_path?(path)
      expected = File.join(File.realpath(root), relative).tr("\\", "/")
      actual = File.realpath(path).tr("\\", "/")
      raise Failure.new(:binary) unless actual == expected && File.file?(actual) && !File.symlink?(path)
      if Communicator.linux?
        parent = root
        relative.split("/")[0...-1].each do |segment|
          parent = File.join(parent, segment)
          SessionFiles.secure_linux_directory(parent)
        end
      end
      File.open(actual, "rb") do |file|
        checksum = Digest::SHA256.new
        while (part = file.read(CHUNK))
          checksum.update(part)
        end
        raise Failure.new(:binary) unless checksum.hexdigest.casecmp?(digest)
        # The setup extractor writes assets without Unix execution bits.
        if Communicator.posix?
          parent = File.stat(File.dirname(actual))
          raise Failure.new(:binary) unless parent.owned? && (parent.mode & 0o022).zero?
          raise Failure.new(:binary) unless file.stat.owned? && file.stat.nlink == 1
          mode = executable ? 0o700 : 0o600
          file.chmod(mode) unless (file.stat.mode & 0o7777) == mode
          raise Failure.new(:binary) unless (!executable || file.stat.executable?) && File.identical?(file, actual)
        end
      end
      actual
    rescue StandardError
      raise Failure.new(:binary), cause: nil
    end

    def local_path?(path)
      path.is_a?(String) && !path.match?(/["\x00-\x1f]/) &&
        (File::ALT_SEPARATOR ? path.match?(/\A[A-Za-z]:[\\\/]/) : path.match?(%r{\A/(?!/)}))
    end

    def release_process(failed, context = nil)
      stage = :exit
      child = @voice_lock.synchronize do
        @voice_active = false
        @voice_ticket = nil
        Secrets.erase(@voice_buffer)
        process = @process
        @process = nil
        process
      end
      return unless child
      begin
        # A reply to close can precede process exit. ChildProc.close discards
        # the handle, so wait on the worker before releasing the runtime.
        if @runtime
          wait_for_exit(child) if !failed && @stopping
          if child.running?
            stage = :terminate
            worker_event(context, stage, :cleanup_slow, timeout_ms: 1000) if !failed && @stopping
            child.terminate
            wait_for_exit(child)
          end
        elsif failed && child.running?
          stage = :terminate
          child.terminate
        end
      ensure
        begin
          child.close
        rescue StandardError
          stage = :release
          raise
        end
      end
    rescue StandardError => e
      worker_event(context, stage, :cleanup_failed, error: e)
    ensure
      begin
        @runtime&.release
        @runtime = nil
      rescue StandardError => e
        worker_event(context, :release, :cleanup_failed, error: e)
        raise
      end
    end

    def wait_for_exit(child)
      deadline = now + 1
      sleep(0.01) while child.running? && now < deadline
    end
  end
  class WhatsAppPipe < BridgePipe
    HELPER = "egc-whatsapp".freeze
    BUILD = WhatsAppBuild
    STOP_REASONS = %i[wa_replaced wa_outdated wa_ban wa_refused].freeze
    ERRORS = BridgePipe::ERRORS.merge("mention_edit" => :mention_edit)
      .merge(STOP_REASONS.to_h { |reason| [reason.to_s, reason] }).freeze
  end

end
