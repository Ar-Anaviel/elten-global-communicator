module Communicator
  # Only the service, route and a controlled reason code may outlive the
  # Elten session. Notification handles and action tokens are process-local.
  module ConnectionProblems
    AUTH_FAILURES = %i[expired credentials rejected browser_required denied account_suspended].freeze
    DISCONNECTS = (%i[offline expired credentials] + WhatsAppPipe::STOP_REASONS).freeze
    MANUAL_RECOVERY = (AUTH_FAILURES + WhatsAppPipe::STOP_REASONS).freeze
    RETAINED = (MANUAL_RECOVERY + %i[offline encryption rate_limited missing_file storage unsupported service
      format unavailable secret_tool td_storage td_account td_state]).freeze
    DELAY = 60
    Problem = Struct.new(:key, :route, :reason, :mode, :dismissed, :notice, :missing_ids) do
      def inspect = "#<ConnectionProblem>"
    end

    def partial_beeper_account?(key)
      !!@connection_problems[key]&.missing_ids
    end

    def connection_problems
      return [] unless @session
      @connection_problems.values.reject(&:dismissed)
    end

    def current_problem?(problem)
      check_session
      @session && !problem.dismissed && @connection_problems[problem.key].equal?(problem) &&
        @configured.include?(problem.key) && @routes[problem.key] == problem.route
    end

    def dismiss_problem(problem)
      return unless current_problem?(problem)
      problem.dismissed = true
      revoke_problem(problem)
      save_connection_problems if problem.mode == :stopped
    end

    def retry_now(problem)
      return unless current_problem?(problem) && problem.mode == :retrying
      state = @resumes[problem.key]
      state.retry_at = monotonic if state&.retry_at
    end

    private

    def connection_problem_path = @settings_path.sub(/\Asettings-/, "connections-")

    def load_connection_problems
      @connection_problems = {}
      @connection_delays = {}
      @blocked_sessions = {}
      return unless @session && @settings_path == SessionFiles.settings_path
      values = @host.read_json(connection_problem_path, default: {})
      return unless values.is_a?(Hash)
      # Older profiles only recorded the stopped alert. Import it even if
      # its direct route is not currently enabled for this Elten profile.
      SessionResume::NETWORKS_TO_RESUME.each do |key|
        entry = values[key]
        code = values["blocked"][key] if values["blocked"].is_a?(Hash)
        code ||= entry["reason"] if entry.is_a?(Hash) && entry["route"] == "direct"
        reason = MANUAL_RECOVERY.find { |value| value.to_s == code }
        @blocked_sessions[key] = reason if reason
      end
      @configured.each do |key|
        entry = values[key]
        next unless entry.is_a?(Hash) && entry["route"] == @routes[key]
        reason = RETAINED.find { |code| code.to_s == entry["reason"] }
        next unless reason
        @connection_problems[key] = Problem.new(key, @routes[key], reason, :stopped, entry["dismissed"] == true)
        @connection_failures[key] = reason
      end
    rescue StandardError => e
      @diagnostics.detail(:session_state, :storage, phase: :check, error: e)
    end

    def save_connection_problems
      return unless @session && @settings_path == SessionFiles.settings_path && @session == session_key
      values = {}
      values["blocked"] = @blocked_sessions.transform_values(&:to_s) unless @blocked_sessions.empty?
      @connection_problems.each do |key, entry|
        next unless entry.mode == :stopped && RETAINED.include?(entry.reason)
        values[key] = { "route" => entry.route, "reason" => entry.reason.to_s, "dismissed" => !!entry.dismissed }
      end
      if @host.write_json(connection_problem_path, values) == false
        @diagnostics.detail(:session_state, :storage, phase: :apply)
      end
    rescue StandardError => e
      @diagnostics.detail(:session_state, :storage, phase: :apply, error: e)
    end

    def connection_blocked?(key)
      direct?(key) && @blocked_sessions.key?(key)
    end

    def revoke_problem(problem)
      notice, problem.notice = problem.notice, nil
      notice&.revoke
    rescue StandardError => e
      @diagnostics.detail(:notice_revoke, :error, network: problem.key, error: e)
    end

    def clear_connection_problem(key, direct_session: false)
      unblocked = @blocked_sessions.delete(key) if direct_session
      if direct_session && !direct?(key)
        save_connection_problems if unblocked
        return
      end
      @connection_delays.delete(key)
      problem = @connection_problems.delete(key)
      revoke_problem(problem) if problem
      save_connection_problems if unblocked || problem&.mode == :stopped
    end

    def close_connection_notices
      @connection_delays.clear
      @connection_problems.each_value { |problem| revoke_problem(problem) }
      @connection_problems.delete_if { |_, problem| problem.mode != :stopped }
    end

    def connection_stopped(key, reason)
      return if !reason || [:interrupted, :cancelled, :disabled, :no_session].include?(reason)
      @connection_delays.delete(key)
      show_connection_problem(key, reason, :stopped)
    end

    def connection_retrying(key, reason)
      return if @connection_problems[key]&.mode == :retrying
      clear_connection_problem(key) if @connection_problems[key]&.mode == :refresh
      @connection_delays[key] ||= [monotonic, reason, :retrying]
    end

    def clear_retry_problem(key)
      @connection_delays.delete(key)
      clear_connection_problem(key) if @connection_problems[key]&.mode == :retrying
    end

    def track_connection_delay(key, reason)
      return unless connected_network?(key)
      if reason == :td_sim
        show_connection_problem(key, reason, :sim)
      elsif reason == :unavailable && !direct?(key)
        show_connection_problem(key, reason, :account)
      elsif Inbox::TRANSIENT_ERRORS.include?(reason) && !@connection_problems.key?(key)
        @connection_delays[key] ||= [monotonic, reason, :refresh]
      end
    end

    def check_connection_delays
      return if @connection_delays.empty?
      @connection_delays.keys.each do |key|
        started, reason, mode = @connection_delays.fetch(key)
        next unless monotonic - started >= DELAY
        @connection_delays.delete(key)
        if mode == :retrying
          next unless @resumes[key]&.pending?
        else
          current = @inbox.errors.assoc(key)&.last
          next unless connected_network?(key) && current != :td_sim && Inbox::TRANSIENT_ERRORS.include?(current)
        end
        show_connection_problem(key, reason, mode)
      end
    end

    def show_connection_problem(key, reason, mode, missing_ids: nil)
      return unless @session && @session == session_key && @configured.include?(key)
      @connection_delays.delete(key)
      current = @connection_problems[key]
      return if current && current.mode == mode && current.reason == reason && current.missing_ids == missing_ids
      revoke_problem(current) if current
      problem = @connection_problems[key] = Problem.new(key, @routes[key], reason, mode, false, nil, missing_ids)
      if mode == :stopped && direct?(key) && SessionResume::NETWORKS_TO_RESUME.include?(key) && MANUAL_RECOVERY.include?(reason)
        @blocked_sessions[key] = reason
      end
      save_connection_problems if mode == :stopped || current&.mode == :stopped
      token = SecureRandom.hex(16)
      context = nil
      handle = MessageNotices.post_local(@host, ConnectionRecovery.description(problem), "status",
        title: NETWORKS.fetch(key), network: key, log: @diagnostics, action: ["connection", token],
        sound: mode == :sim ? nil : "notification") { |issued| context = issued }
      problem.notice = MessageNotices::Notice.new(handle, token, problem, nil, "status", context) if handle
      @diagnostics.detail(:connection_alert, handle ? :changed : :unconfirmed, network: key,
        phase: :post, alert_type: mode, reason: reason, direct: problem.route == "direct", notification: !!handle)
    rescue StandardError => e
      # Notification delivery must never prevent the next sign-in or the modal.
      @diagnostics.detail(:connection_alert, :error, network: key, phase: :post, alert_type: mode,
        reason: reason, notification: false, error: e, handled: true)
    end

    def connection_notice_target(token, handle, &capture)
      problem = connection_problems.find { |row| row.notice&.token == token }
      return notice_target(nil, :no_target) unless problem && current_problem?(problem)
      notice = problem.notice
      reason = :stale_handle if handle && !notice.handle.equal?(handle)
      notice_target(problem, reason, notice.context, "status", &capture)
    end
  end
end
