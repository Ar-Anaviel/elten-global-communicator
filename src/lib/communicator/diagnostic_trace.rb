# frozen_string_literal: true

module Communicator
  # Only application-defined vocabulary is eligible for the technical log.
  # In particular, never serialise a request, widget key, label or exception message.
  module DiagnosticTrace
    EVENTS = %i[home inbox filtered_inbox calls scheduled settings redraw about history diagnostics connect_telegram telegram_voice
      connect_messenger cancel_ms_resume restore_messenger_history leave_messenger forget_messenger leave_telegram
      pair_whatsapp cancel_wa_resume download_beeper extend_beeper forget_whatsapp leave_whatsapp leave_beeper report
      environment probe bridge_test td_test messenger_test clear connect disconnect new_chat
      search clear_search filter organise shortcuts wa_history_help refresh retry_now hidden_chats more read_all open reply read
      unread remote_mute chat_details group_members discard_draft lists favourite network_pin pin remove audio_call call_handoff
      restore switch_network close unpin video audio voice attachment_save attachment_group attachment_preview video_open
      voice_record voice_send message_select message_reply message_edit message_send message_info message_react
      message_forward message_delete message_history message_read message_search message_filter document_send
      poll_send chat_request task resume transcript older recover_unread reaction_info notification
      message_copy message_link message_jump youtube message_batch message_bookmark message_draft].freeze
    POINTS = %i[inbox_select inbox_check inbox_refresh inbox_decision inbox_rows widget_visibility hidden_rows
      hidden_restore organise_selection read_check read_history read_decision read_request read_response read_batch
      attachment_type media_selection media_consent media_download media_validate media_folder media_name media_save media_open
      media_trace media_send media_snapshot media_copy media_cleanup playback_focus video_cache audio_cache album_send file_selection
      media_lookup media_reuse media_store media_evict
      media_preview playback_open playback_request playback_check playback_end recording_review
      playback_state playback_control playback_progress recording_preview recording_adjust sound_fallback
      media_probe playback_output autoplay_wait playback_notify recording_open recording_capture
      recording_prepare recording_encode recording_draft recording_send recording_cleanup
      transcript_access transcript_consent transcript_model transcript_media transcript_run transcript_display
      interpreter_select interpreter_approve interpreter_revoke
      task_queue task_worker task_result task_handoff chat_check history_page history_refresh read_queue read_apply
      message_check message_submit selection session_state connection_alert poll_result snapshot_apply td_response
      read_timer read_selection read_display read_sync draft_state composer_focus typing_state send_check send_result send_display batch_send
      forward_check forward_result delete_check delete_decision delete_result reaction_change notice_decision notice_post notice_revoke notice_target
      settings_profile settings_write settings_runtime settings_form settings_page settings_change settings_save
      settings_confirm settings_apply settings_export audio_outputs audio_input sound_select sound_decode sound_store
      sound_preview sound_lookup call_request call_control call_finish call_audio call_cleanup call_offer call_handoff
      notice_settings call_state permission auth_state auth_flow auth_dialog auth_input auth_validation
      auth_submit auth_browser audio_buffer audio_exchange composer_edit call_history bridge_worker
      beeper_exchange call_ringback call_ringtone call_window media_recognise
      callback_failure hub_tick log_level log_export td_call_poll td_fallback td_library
      auth_callback hidden_storage voice_prefetch file_io schedule_check schedule_result].freeze
    EXTRA_RESULTS = %i[cancelled declined focus_lost message_changed pending paused resumed completed stopped stalled
      open_failed save_failed invalid_name no_media takeover stale inactive hidden missing review no_boundary
      no_history no_unread no_selection unconfirmed sync_failed skipped confirmed queued superseded
      background not_ready no_source no_target session_changed already_pending unsupported_operation
      partial_contacts hidden_chat wa_unsaved whisper_backend whisper_empty hidden_storage call_denied
      ms_group_unavailable desktop whisper_model whisper_missing whisper_download].freeze
    NORMAL = %i[cancelled declined pending paused resumed completed stopped no_media takeover hidden review no_unread
      no_selection confirmed skipped queued superseded background already_pending].freeze
    WARNINGS = %i[focus_lost message_changed stale inactive missing no_boundary no_history unconfirmed sync_failed
      stalled not_ready no_source no_target session_changed].freeze
    FLAGS = %i[ready visible hidden focused current boundary group reminder empty cursor recoverable can_request
      has_token mine filtered searched more outside_page storage_error enabled muted pinned grouped rename
      retry ipc_retry ipc_confirm ipc_transfer ipc_sending sending writing quiet opening active restored
      writable reply_to automatic applied valid direct held_beeper cached changed accepted echo_observed has_draft has_caption
      cancelled connected notification sound incoming ptt listen_only peer_muted unread
      mono custom_output opened unconfirmed video_track audio_track payload preview dnd hand_raised
      inserted deleted handled newest_first latest discarded key_kept index_changed keyboard_active minimized active_or_child].freeze
    COUNTS = %i[expected_unread actual_unread remaining rows selected marked skipped errors total hidden_count
      unread_rows omitted through queue_depth attempts history_rows networks changes queued completed
      input_waits short_reads missing_samples discarded_samples output_full short_writes input_silent peer_silent held_frames
      received_frames sent_frames empty_replies busy_frames timed_out_frames cancelled_frames delayed_frames
      padding_frames mix_skips reconnecting_frames inserts deletions replacements].freeze
    DURATIONS = %i[ipc_timeout_ms ipc_launch_ms ipc_write_ms ipc_read_ms ipc_first_ms timeout_ms elapsed_ms
      delay_ms threshold_ms wait_ms gap_ms remaining_ms max_input_gap_ms max_output_block_ms max_exchange_ms max_cycle_ms
      work_ms handoff_ms cancel_ms prepare_ms upload_ms send_ms ack_ms verify_ms generate_ms
      read_ms write_ms max_read_ms max_write_ms].freeze
    # A call or an open conversation can outlast the two-hour operation window.
    RANGES = { elapsed_ms: 0..2_147_483_647, ipc_depth: 0..9, ipc_reads: 0..12_582_912, ipc_writes: 0..12_582_912,
      volume: 0..100, progress: 0..100, album_index: 1..10_000, count: 0..10_000, saved: 0..10_000, td_code: 0..999, api_code: 100..599 }.freeze
    ROW_TYPES = %i[message call older none].freeze
    TICK_STEPS = %i[session calls log_flush notices resume invitations reads poll_take poll_apply poll_start recovery].freeze
    ENUMS = {
      file_step: %i[select read verify decode snapshot prepare receive write finish playback save cleanup cancel],
      tick_step: TICK_STEPS, longest_step: TICK_STEPS,
      selection_path: %i[preserved latest album nearest lost], row_before: ROW_TYPES, row_after: ROW_TYPES,
      action: EVENTS,
      delete_scope: %i[me everyone],
      read_reason: %i[same_second account_changed thread_unavailable message_missing wrong_thread system_message
        invalid_sender invalid_time last_changed newer_activity album_changed receipt_peer thread_changed
        read_storage read_transport read_cancelled],
      job: %i[request telegram_library source_download encode_voice save_file transcription media_permissions
        typing poll message_read voice_fetch call_history call_poll media_size media_clear media_expire schedule presence],
      worker_result: %i[not_started running completed interrupted error],
      td_step: %i[connection_waiting connection_proxy connection_connecting connection_updating connection_ready
        notification_setup cancel_upload preview active_key active_preview sim profile user group_call
        receipts reaction_senders reaction_event cleanup voice_check voice_install voice_archive binary],
      callback: %i[program notification widget_visible widget_control widget_tick widget_stop],
      callback_issue: %i[read_failed incomplete malformed wrong_host duplicate state conflict missing_code
        invalid_code invalid_encoding write_blocked short_write write_failed],
      destination: %i[clipboard file],
      from_level: %i[DEBUG INFO WARNING ERROR CRITICAL],
      to_level: %i[DEBUG INFO WARNING ERROR CRITICAL],
      auth_field: %i[consent resume warning method login password pin phone pair_code api_id api_hash email
        email_code code device choice browser token credentials session history],
      auth_issue: %i[encoding control limit empty invalid_format unsupported_login unsupported_method unsafe_url
        invalid_response session_changed step_changed unavailable busy no_session retry expired],
      auth_source: %i[paste entry form auto],
      edit_op: %i[batch insert delete replace copy paste cut undo redo emoji reset],
      edit_issue: %i[empty_input no_effect no_selection history_empty limit exception],
      substep: %i[before_check metadata source_size file_read open_audio duration downmix volume
        encoder_init encode validate after_check],
      notice_kind: %i[private group voice media file sticker reaction group_reaction ring missed mention reply typing
        poll pin contact invite video_chat location group_event topic checklist linked_reply status],
      video_ext: %i[mp4 mov 3gp 3g2 m4v webm mkv avi wmv mpeg mpg ts ogv flv video],
      phase: %i[before after response check apply enqueue execute finish retry cancel take close post],
      alert_type: %i[stopped retrying refresh account sim],
      reason: %i[wake network_restored wa_replaced wa_outdated wa_ban wa_refused credentials browser_required
        account_suspended encryption rate_limited storage secret_tool td_storage td_account td_state td_chats
        wrong_thread boundary_changed empty_changed target_changed bridge_changed unexpected_id
        missing_result missing_count unexpected_count sync_failed invalid_count no_session unavailable
        already_running timeout cancelled exception service_failure service no_message no_content
        operation_busy read_pending worker_busy manual_override replaced_request already_read own_message
        discard disconnect last_module drafts recording conference live_call missing_file unreadable link
        integrity format duration muted theme_disabled disabled unverified_mention no_presence expired_presence pairing
        focus move jump list_blur editor inactive_window minimized recovered_selection older_row call_row empty_history
        selection_lost no_selection thread_closed thread_invalidated hidden_chat operation_return history_reload
        content_changed unread_again selection_changed history_arrived gap reminder no_target attachments message_detail
        voice_review threshold explicit_read initial profile_migration wrong_type cleared sent reply_changed
        speech_active invalid_duration stream_closed size_mismatch media_kind source_changed settings_apply no_volume
        transcribing invalid_path unchanged no_recipient inactive_chat readonly unsupported expired wrong_account
        silent hidden foreground duplicate reset empty_profile stale_handle stale_preview read
        decoder_state native_preview denied rejected td_sim offline busy pairing already_connected
        retry_limit not_retryable session_changed position_changed position_unchanged position_query
        caption grouped document clipboard_mismatch media_clear],
      section: %i[general module connection audio transcription media_storage diagnostics developer],
      setting: %i[widget hide_empty_widget newest_first thread_updates previews interface_language show_changes unread_sound
        voice_autoplay whatsapp_voice_prefetch wa_auto ms_auto wa_typing wa_muted_mentions
        voice_output call_preferences custom_without_theme enabled routes notify types foreground group_calls
        unread transcription sounds engine model language enter_transcript inline_transcript microphone_mode call_volume
        media_storage media_limit media_days],
      call_action: %i[dial answer reject silence hangup handoff mute mute_peer mute_member volume request_speaker
        raise_hand poll unknown offer join],
      audio_stage: %i[open_input open_output capture playback filter mute close channel exchange volume pause update seek preview],
      call_block: %i[recording conference pairing operation live_call stale_invitation wrong_account wrong_thread
        no_source group_changed readonly unsupported consent no_session],
      surface: %i[home inbox widget hidden messages message_detail attachments composer player account background task call notification settings],
      trigger: %i[space enter menu autoplay shortcut button menu_or_shortcut select dispatch timer automatic
        refresh notification open click submit playback queue background retry],
      read_event: %i[focus move jump gap timer selection_changed operation_return history_reload history_arrived
        content_changed unread_again],
      kind: %i[video video_note animation document file audio voice photo image sticker text group poll reaction unknown],
      origin: %i[upload download],
      storage: %i[memory disk], size_bucket: %i[unknown small medium large huge],
      state: %i[stopped playing paused stalled unknown],
      call_state: %i[dialling ringing connecting connected ended missed declined failed unknown incoming answered],
      route: %i[direct beeper unknown],
      history_source: %i[local ms_pin ms_local ms_cached ms_fresh messenger tdlib beeper unknown],
      visibility: %i[disabled always not_ready errors disconnected unread no_unread],
      ipc_issue: %i[request_format request_limit write_failed short_write process_exit empty_read partial_reply
        response_limit invalid_utf8 invalid_json invalid_frame unexpected_reply invalid_confirmation
        confirmation_phase invalid_sequence],
      ipc_stage: %i[encode enqueue queued launch idle write read decode confirm reply drain voice exit closed shutdown join terminate release],
        ipc_action: %i[hello start close restore remember forget login logout status reconnect snapshot history older group_members group_change
        recover_unread chats contacts message_info send edit react delete delete_scopes delete_message forward document album download voice send_voice send_poll
        pin mute read read_empty read_message played unread typing recording presence schedule_target call voice_call live media td_query td_file check_workspace other]
    }.freeze

    def self.fields(values)
      values.filter_map do |key, value|
        next unless key.is_a?(Symbol)
        if (allowed = ENUMS[key])
          next unless value.is_a?(Symbol) && allowed.include?(value)
        elsif FLAGS.include?(key)
          next unless value.equal?(true) || value.equal?(false)
        else
          next unless value.is_a?(Integer)
          range = RANGES[key] || (0..2_147_483_647 if COUNTS.include?(key)) || (0..7_200_000 if DURATIONS.include?(key))
          next unless range&.cover?(value)
        end
        "#{key}=#{value}"
      end
    end

    def with_context(context)
      previous = Diagnostics.current
      Thread.current[:egk_operation] = context.is_a?(Diagnostics::Context) && context.log.equal?(self) ? context : nil
      yield
    ensure
      Thread.current[:egk_operation] = previous
    end

    def active_context?(context)
      context.is_a?(Diagnostics::Context) && context.log.equal?(self) &&
        @lock.synchronize { !@closed && context.epoch == @epoch }
    end

    def action(name, network: nil, parent: Diagnostics.current, **values)
      step = Diagnostics::Step.new
      location = caller_locations(1, 1).first
      fields = DiagnosticTrace.fields(values)
      name = :other unless name.is_a?(Symbol) && EVENTS.include?(name)
      trigger = values[:trigger]
      origin = command_origin(name, fields, location, trigger)
      context = @lock.synchronize { context_for(:action, network, nil, parent: parent, trigger: trigger, origin: origin) }
      started = monotonic_ms
      emit_trace(context, :action, name, :start, fields, location)
      result = :interrupted
      begin
        value = with_context(context) { yield step }
        result = step.result || :ok
        value
      rescue StandardError => e
        fault = e
        result = trace_error(e)
        raise
      ensure
        result = step.result if !fault && step.result
        emit_trace(context, :action, name, result, fields, location, elapsed: monotonic_ms - started, error: fault)
      end
    end

    def detail(point, result = :ok, network: nil, context: Diagnostics.current, error: nil, location: nil,
      worker_stack: nil, expected_epoch: nil, **values)
      return unless point.is_a?(Symbol) && POINTS.include?(point)
      return if context && !context.log.equal?(self)
      context = @lock.synchronize do
        return if expected_epoch && expected_epoch != @epoch
        context_for(:detail, network, nil, parent: context)
      end
      location = caller_locations(1, 1).first unless location.is_a?(Thread::Backtrace::Location)
      data = DiagnosticTrace.fields(values)
      if worker_stack && (frames = TechnicalLog.thread_frames(worker_stack))
        data << "worker_stack=#{frames}"
      end
      emit_trace(context, :detail, point, result, data, location, error: error)
      yield context if block_given?
      nil
    end

    # Finish a phase at the original call site even if a caller handles its
    # exception locally. Never stringify arguments, return values or messages.
    def observe(point, network: nil, location: nil, **fields)
      location = caller_locations(1, 1).first unless location.is_a?(Thread::Backtrace::Location)
      started = monotonic_ms
      parent = Diagnostics.current
      detail(point, :start, network: network, location: location, **fields) { |context| parent = context }
      step = Diagnostics::Step.new
      result = :interrupted
      begin
        value = with_context(parent) { yield step }
        result = step.result || :ok
        value
      rescue StandardError => e
        fault = e
        result = trace_error(e)
        raise
      ensure
        detail(point, result, context: parent, network: network, location: location, error: fault,
          elapsed_ms: monotonic_ms - started, substep: step.substep, **fields)
      end
    end

    def trace_error(error)
      case error
      when Failure then error.reason
      when EltenAPI::Tasks::TimedOut then :timeout
      when EltenAPI::Tasks::Cancelled then :interrupted
      when EltenAPI::Tasks::Busy then :busy
      else :error
      end
    end

    private

    def command_origin(name, fields, location, trigger)
      parent = Diagnostics.current
      # Internal steps without a new gesture belong to the same command.
      if (!trigger || trigger == :dispatch) && parent.is_a?(Diagnostics::Context) && parent.log.equal?(self) && parent.origin
        return parent.origin
      end
      # Only use the pre-filtered field list, never the input values.
      parts = ["started_by=#{name}"]
      fields.each do |field|
        parts << field.sub("trigger=", "gesture=") if field.start_with?("trigger=")
        parts << field.sub("surface=", "from_view=") if field.start_with?("surface=")
      end
      site = TechnicalLog.frame(location)
      parts << "entry_at=#{site}" if site
      parts.join(" ").freeze
    end

    def monotonic_ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

    def emit_trace(context, stage, event, result, data, location, elapsed: nil, error: nil)
      result = :error unless result.is_a?(Symbol) && Diagnostics::RESULTS.include?(result)
      fields = ["stage=#{stage}", "result=#{result}", "#{stage == :action ? 'action' : 'point'}=#{event}", *data]
      site = TechnicalLog.frame(location)
      fields << "at=#{site}" if site
      if stage == :action && result == :start
        callers = caller_locations(3, 5).filter_map { |loc| TechnicalLog.frame(loc) }
        fields << "via=#{callers.join(' <- ')}" unless callers.empty?
      end
      fields << "duration_ms=#{elapsed}" if elapsed
      fields.concat(TechnicalLog.exception_fields(error))
      entry = @lock.synchronize do
        return if @closed || context.epoch != @epoch
        level = result == :empty ? "INFO" : severity(stage, result, error)
        if (event == :auth_input || event == :auth_validation) && %i[rejected format credentials invalid_code].include?(result)
          level = "WARNING"
        end
        level = "DEBUG" if context.background && level == "INFO" && ![:poll_result, :connection_alert].include?(event)
        append(context, stage, result, elapsed, nil, 0, level, fields, extra: true)
      end
      flush if entry
      entry
    end
  end
end
