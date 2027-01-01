module Communicator
  module ScheduledMessages
    GRACE_SECONDS = 120
    ScheduleJob = Data.define(:task, :item, :client, :chat, :action)

    def schedules
      check_session
      raise Failure.new(:elten_login) unless @session
      @schedule_store.items
    end

    def online_option?(chat, previous: nil)
      return false unless chat.writable? && !chat.group && connected?
      client = @source.direct_client(chat.account.network)
      if previous && !@inbox.chats.key?(chat.key) && client.respond_to?(:verify_presence_target)
        return false unless previous.matches?(chat, @source)
        return perform(nil, timeout: 5) { |token| client.verify_presence_target(chat, token) }
      end
      client.respond_to?(:presence_available?) && client.presence_available?(chat)
    rescue Failure
      false
    end

    def scheduled_chat(item)
      return unless connected?
      current = @inbox.chats[item.key]
      unless current
        account = @source.accounts.find { |a| a.network == item.network && a.id == item.key[1] }
        return unless account
        current = Chat.new(account, item.key.last, item.title, 0, 0, nil, false, false, nil, item.group, nil, nil, nil, nil, nil)
      end
      current if item.matches?(current, @source) && current.writable?
    end

    def schedule_message(chat, text, due, previous: nil)
      rows = schedules
      client = thread_source(chat.key)
      current = previous ? scheduled_chat(previous) : @inbox.chats[chat.key]
      raise Failure.new(:unavailable) unless client && chat.same_thread?(current) && chat.title == current.title &&
        @source.accounts.include?(chat.account) && current.writable?
      raise Failure.new(:unavailable) if previous && sending_scheduled?(previous)
      raise Failure.new(:schedule_time) if due && (!due.is_a?(Integer) || due <= Time.now.to_i)
      if !due
        raise Failure.new(:unsupported) unless online_option?(chat, previous: previous)
        keys = rows.reject { |row| row.equal?(previous) }.select { |row| row.online? && row.state == "waiting" }.map(&:key)
        raise Failure.new(:schedule_full) if (keys + [chat.key]).uniq.size > 16
      end
      if text
        raise Failure.new(:empty) if text.strip.empty?
        validate_message_text!(chat, text)
      elsif due
        raise Failure.new(:unsupported)
      end
      item = ScheduledMessage.new(SecureRandom.hex(16), chat.key, ScheduledMessage.route_for(chat, @source),
        chat.title.dup.freeze, chat.group, text&.dup&.freeze, due, "waiting")
      @schedule_store.replace(previous, item)
      release_presence(previous) if previous
      @next_schedule_check = nil
      @diagnostics.detail(:schedule_check, :queued, network: item.network, group: chat.group, automatic: item.online?)
      item
    end

    def sending_scheduled?(item)
      @schedule_job&.action == :send && @schedule_job.item.equal?(item)
    end

    def cancel_scheduled(item)
      schedules
      raise Failure.new(:busy) if sending_scheduled?(item)
      @schedule_store.replace(item, nil)
      release_presence(item)
      @diagnostics.detail(:schedule_result, :cancelled, network: item.network)
    end

    private

    def load_schedule
      @schedule_store = ScheduleStore.new(@host, @settings_path)
      @next_schedule_check = nil
      @presence_due = {}
      @presence_stop = {}
      @schedule_waits = {}
    end

    def cancel_schedule_work(networks = nil)
      job = @schedule_job
      if job && (!networks || networks.include?(job.item.network))
        @schedule_job = nil
        job.task.cancel
        job.task.close
      end
      [@presence_due, @presence_stop].compact.each do |pending|
        pending.delete_if { |key, _| !networks || networks.include?(key.first) }
      end
    end

    def release_presence(item)
      return unless item.online?
      return if @schedule_store.items.any? { |other| other.online? && other.key == item.key && other.state == "waiting" }
      @presence_due.delete(item.key)
      @presence_stop[item.key] = item if item.network == "whatsapp"
    end

    def tick_schedule
      return unless @session
      if @schedule_job
        return unless @schedule_job.task.done?
        job, @schedule_job = @schedule_job, nil
        begin
          finish_schedule_job(job, job.task.take)
        ensure
          job.task.close
        end
        return
      end
      clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if @next_schedule_check && clock < @next_schedule_check
      @next_schedule_check = clock + 1
      rows = @schedule_store.items
      return if rows.empty? && @presence_stop.empty?
      now = Time.now.to_i
      pending = rows.select { |row| row.state == "waiting" }
      @schedule_waits.keep_if { |id, _| pending.any? { |row| row.id == id } }
      expired = pending.find { |row| row.due && now > row.due + GRACE_SECONDS }
      return schedule_failed(expired, "missed", :timeout) if expired
      if !connected? || @operation || @pairing
        reason = !connected? ? :no_session : (@pairing ? :pairing : :operation_busy)
        pending.each { |item| schedule_wait(item, reason) if item.online? || item.due <= now }
        return
      end
      if (stop = @presence_stop.shift)
        item = stop.last
        chat = scheduled_chat(item)
        start_schedule_job(item, chat, :stop) if chat && !pending.any? { |p| p.online? && p.key == item.key }
        return
      end
      timed = pending.select { |row| row.due && row.due <= now }.sort_by(&:due)
      online = pending.select { |row| row.online? && @presence_due.fetch(row.key, 0) <= clock }
      (timed + online).each do |item|
        chat = scheduled_chat(item)
        unless chat
          schedule_wait(item, thread_source(item.key) ? :target_changed : :no_session)
          next
        end
        if item.alert? && @inbox.hidden?(chat.key)
          schedule_wait(item, :hidden_chat)
          next
        end
        @schedule_waits.delete(item.id)
        return start_schedule_job(item, chat, item.online? ? :presence : :send)
      end
    rescue StandardError => e
      @next_schedule_check = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
      @diagnostics.detail(:schedule_check, @diagnostics.trace_error(e), error: e)
      schedule_notice(nil, Language.text("Could not access scheduled messages. Check the scheduled messages list."))
    end

    def schedule_wait(item, reason)
      return if @schedule_waits[item.id] == reason
      @schedule_waits[item.id] = reason
      @diagnostics.detail(:schedule_check, :pending, network: item.network, reason: reason, automatic: item.online?)
    end

    def start_schedule_job(item, chat, action, observed: nil)
      client = thread_source(item.key)
      return unless client
      if action == :send
        validate_message_text!(chat, item.text)
        # A crash after dispatch cannot prove whether the service accepted the message.
        item = @schedule_store.replace(item, item.with(state: "uncertain"))
      elsif action == :presence
        @presence_due[item.key] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 18
      end
      network = item.network
      log = @diagnostics
      log.detail(:schedule_check, :start, network: network, automatic: item.online?, sending: action == :send)
      context = log.poll_context(network: network)
      session = @session
      task = DiagnosticWorker.start(action == :send ? :schedule : :presence, context: context,
          timeout: action == :send ? 55 : 12) do |token|
        token.raise_if_cancelled!
        raise Failure.new(:interrupted) unless session == session_key && client.equal?(thread_source(item.key)) &&
          chat.same_thread?(scheduled_chat(item))
        if action != :stop && client.respond_to?(:verify_schedule_target)
          if item.online? && client.respond_to?(:verify_presence_target)
            client.verify_presence_target(chat, token)
          else
            client.verify_schedule_target(chat, token)
          end
          token.raise_if_cancelled!
        end
        if action == :send
          raise Failure.new(:schedule_time) if item.due && !(item.due..item.due + GRACE_SECONDS).cover?(Time.now.to_i)
          next :stale if observed && !(0..5).cover?(Time.now.to_f - observed)
          log.observe(:send_result, network: network, kind: :text, reply_to: false) do
            client.send_text(chat, item.text.dup, token)
          end
        else
          checked = Time.now.to_f
          checked if client.contact_online?(chat, token, stop: action == :stop)
        end
      end
      @schedule_job = ScheduleJob.new(task, item, client, chat, action)
    rescue EltenAPI::Tasks::Busy
      @schedule_store.replace(item, item.with(state: "waiting")) if action == :send
      @diagnostics.detail(:schedule_check, :busy, network: item.network)
    rescue StandardError => e
      raise if e.is_a?(Failure) && e.reason == :schedule_storage
      schedule_failed(item, "failed", @diagnostics.trace_error(e)) unless action == :stop
    end

    def finish_schedule_job(job, outcome)
      item = job.item
      return if job.action == :stop || !@schedule_store.items.any? { |row| row.equal?(item) }
      error = outcome&.error
      reason = error ? @diagnostics.trace_error(error) : :interrupted
      if job.action == :presence
        return unless job.client.equal?(thread_source(item.key))
        if error || !outcome
          return schedule_failed(item, "failed", reason) unless %i[busy offline timeout interrupted].include?(reason)
          return @diagnostics.detail(:schedule_result, reason, network: item.network, error: error)
        end
        observed = outcome.value
        unless observed && (0..5).cover?(Time.now.to_f - observed)
          return @diagnostics.detail(:schedule_result, :pending, network: item.network,
            reason: observed ? :expired_presence : :no_presence)
        end
        chat = scheduled_chat(item)
        return unless chat && !@operation && !@pairing
        return if @inbox.chats.key?(item.key) && !online_option?(chat)
        unless item.alert?
          return start_schedule_job(item, chat, :send, observed: observed)
        end
        return schedule_wait(item, :hidden_chat) if @inbox.hidden?(chat.key)
        body = @previews.include?(item.network) ? Language.text("%{name} is online.") % { name: chat.title } :
          Language.text("A contact is online.")
        notified = schedule_notice(item, body)
        @schedule_store.replace(item, notified ? nil : item.with(state: "failed"))
        release_presence(item)
        return
      end
      if outcome&.value == :stale && !error
        @schedule_store.replace(item, item.with(state: "waiting"))
        return @diagnostics.detail(:schedule_result, :stale, network: item.network)
      end
      return schedule_failed(item, "uncertain", reason) if error || !outcome
      @schedule_store.replace(item, nil)
      release_presence(item)
      @diagnostics.detail(:schedule_result, :confirmed, network: item.network, accepted: true)
      after_change if job.client.equal?(thread_source(item.key))
      schedule_notice(item, Language.text("Scheduled message sent."))
    end

    def schedule_failed(item, state, reason)
      @schedule_store.replace(item, item.with(state: state)) unless item.state == state
      release_presence(item)
      @diagnostics.detail(:schedule_result, reason, network: item.network, automatic: item.online?)
      schedule_notice(item, Language.text("Scheduled action incomplete. Check the scheduled messages list."))
    end

    def schedule_notice(item, body)
      network = item&.network
      MessageNotices.post_local(@host, body, "status", title: NETWORKS.fetch(network, "EGK"),
        network: network, log: @diagnostics, sound: "notification")
    rescue StandardError => e
      @diagnostics.detail(:notice_post, @diagnostics.trace_error(e), network: network, error: e)
      nil
    end
  end
end
