class InboxUITest
  def test_only_one_global_preview_selector_and_migration_protects_previously_hidden_networks
    @host.state = { "previews" => ["whatsapp", "telegram"] }
    @hub = @host.hub = Hub.new(@host)
    assert_empty @hub.previews
    Form.steps = [proc do |form|
      category = form.fields.first
      privacy = form.fields.find { |field| field.header == "Treść powiadomień ze wszystkich komunikatorów" }
      assert_equal 2, privacy.options.size
      assert_includes privacy.options.first, "WhatsApp, Justyna, wpadnę w sobotę"
      assert_includes privacy.options.last, "WhatsApp, nowa wiadomość"
      assert_equal 1, privacy.index
      privacy.index = 0
      NETWORKS.each_value do |name|
        category.index = category.options.index(name)
        category.trigger(:move)
        refute_includes form.fields, privacy
      end
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, View.new(@host)).run
    assert_equal NETWORKS.keys, Hub.new(@host).previews
    @host.state["previews"] = "invalid"
    assert_empty Hub.new(@host).previews
  end

  def test_notification_selection_survives_routes_and_master_switch
    @hub.configure(["telegram"], false, false)
    Form.steps = [proc do |form|
      category = form.fields.first
      assert_equal "Beta", form.fields.find { |field| field.header == "Kanał wydania" }.text
      category.index = category.options.index("Telegram")
      category.trigger(:move)
      find = proc { |header| form.fields.find { |field| field.header == header } }
      master = find.call("Włącz powiadomienia")
      assert_instance_of CheckBox, master
      assert_nil find.call("Typy powiadomień")
      master.toggle
      types = find.call("Typy powiadomień")
      assert_same types, form.fields[form.fields.index(master) + 1]
      form.index = types
      types.keys.each_index do |i|
        types.index = i
        types.trigger(:move)
        assert_equal types, form.fields[form.index]
        assert_includes form.fields[form.index + 1].header, types.options[i]
      end
      types.selected.fill(false)
      types.index = types.keys.index("mention")
      types.select_multiselection_indices([types.index])
      assert_nil find.call("Pokazuj okno połączenia na pierwszym planie")
      selector = form.fields[form.index + 1]
      selector.index = selector.options.index("Wzmianka we wpisie")
      route = find.call("Sposób połączenia")
      form.index = route
      route.index = 1
      route.trigger(:move)
      beeper = find.call("Typy powiadomień")
      assert_empty beeper.keys & %w[typing mention reply ring missed]
      assert_includes beeper.keys, "linked_reply"
      beeper.select_multiselection_indices([beeper.keys.index("group")])
      route.index = 0
      route.trigger(:move)
      master.toggle
      assert_nil find.call("Typy powiadomień")
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    restored = Hub.new(@host)
    refute restored.notifications.allow?("telegram", "mention")
    assert_equal %w[group mention linked_reply], restored.notifications.types.fetch("telegram")
    assert_equal "feed_mention", restored.sounds.choices["telegram_mention"]
    refute restored.sounds.choices.key?("telegram_typing")
  end
end

class CommunicatorTest
  def test_legacy_call_only_and_message_only_do_not_opt_in_to_new_events
    @host.state = { "enabled" => NETWORKS.keys, "notifying" => ["whatsapp"], "call_notifications" => ["telegram"] }
    hub = Hub.new(@host)
    assert hub.notifications.allow?("whatsapp", "voice")
    refute hub.notifications.allow?("whatsapp", "ring")
    assert hub.notifications.allow?("telegram", "ring")
    refute hub.notifications.allow?("telegram", "video_ring")
    refute hub.notifications.allow?("telegram", "missed")
    refute hub.notifications.allow?("telegram", "private")
    refute hub.notifications.allow?("messenger", "reaction")
    hub.configure(hub.configured, true, hub.notifying, wa_auto: false)
    assert_equal hub.notifications.types, Hub.new(@host).notifications.types
  end

  def test_beeper_reply_does_not_depend_on_the_native_reply_setting
    connect
    preview = @api.data["chats?accountIDs=id&limit=40"]["items"].first["preview"]
    %w[reply linked_reply].each do |kind|
      preferences = NotificationPreferences.new(["messenger"], "messenger" => [kind])
      @hub.configure(["messenger"], true, true, preferences: preferences, sounds: { "messenger_linked_reply" => "new" })
      preview.merge!("id" => kind, "linkedMessageID" => "old")
      @hub.refresh
      assert_equal kind == "linked_reply" ? 1 : 0, @host.notices.size
    end
    assert_equal "new", @host.notices.first.options[:sound]
    preview.merge!("id" => "hidden", "isSensitive" => true)
    @hub.refresh
    assert_equal 1, @host.notices.size
    assert @host.notices.first.revoked
  ensure
    @hub.disconnect
  end

  def test_only_selected_kind_runs_across_all_routes
    NETWORKS.each_key do |network|
      [true, false].each do |beeper|
        kinds = NotificationPreferences.available(network, beeper: beeper)
        kinds.each do |chosen|
          prefs = NotificationPreferences.new([network], network => [chosen, "unknown"])
          assert_equal [chosen], prefs.types[network]
          kinds.each { |kind| assert_equal chosen == kind, prefs.allow?(network, kind) }
          refute prefs.allow?((NETWORKS.keys - [network]).first, chosen)
          assert NotificationPreferences.label(chosen).size.positive?
          key = Sounds.key(network, chosen)
          sound = Sounds.new(@host, { key => "new" })
          if chosen.end_with?("ring")
            assert_equal "new", sound.ringtone(network)
          else
            assert_equal "new", sound.notification(network, kind: chosen)
          end
        end
      end
    end
  end
end

class WhatsAppTest
  def test_pending_reaction_is_discarded_when_a_private_chat_changes_to_a_group
    chat = connect
    @hub.active = chat.key
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    refute_nil @hub.instance_variable_get(:@active_reaction)
    @pipe.summary = { "group" => true }
    @hub.refresh
    assert_nil @hub.take_reaction_announcement(chat.key)
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    refute_nil @hub.take_reaction_announcement(chat.key)
  end

  def test_mention_group_reaction_and_revoked_token
    chat = connect
    selected = NotificationPreferences.new(["whatsapp"], "whatsapp" => %w[mention group_reaction])
    @hub.configure(["whatsapp"], false, true, preferences: selected, previews: [],
      sounds: { "whatsapp_mention" => "feed_mention", "whatsapp_group_reaction" => nil })
    @pipe.summary = { "group" => true, "last_sender" => "Ola", "preview_text" => "Secret" }
    @pipe.preview = "not-a-mention"
    @hub.refresh
    assert_empty @host.notices
    @pipe.summary["notice_kind"] = "mention"
    @pipe.preview = "mentioned"
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    assert_equal 2, @host.notices.size
    message, reaction = @host.notices
    assert_equal "feed_mention", message.options[:sound]
    assert_nil reaction.options[:sound]
    assert_equal "Nowa wiadomość.", message.body
    assert_equal "Reakcja na Twoją wiadomość.", reaction.body
    refute_match(/trial-account|test-thread|mine|Secret|Ola/, @host.notices.inspect)
    assert_equal chat.key, @hub.notification_target(message.options[:action])
    @hub.configure(["whatsapp"], false, false, preferences: NotificationPreferences.new([], selected.types))
    assert @host.notices.all?(&:revoked)
    assert_nil @hub.notification_target(message.options[:action])
    assert_nil @hub.notification_target(reaction.options[:action])
  end

  def test_expired_reaction_is_discarded_without_a_new_message
    connect
    now = 10
    @hub.define_singleton_method(:monotonic) { now }
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    token = @host.notices.first.options[:action]
    context = @hub.instance_variable_get(:@reaction_notices).values.first.context
    assert_nil @hub.notification_target(token, Object.new)
    assert @hub.notification_target(token)
    now += 301
    assert_nil @hub.notification_target(token)
    @hub.tick
    assert_nil @hub.notification_target(token)
    assert_empty @hub.send(:notice_keys)
    trace = @hub.diagnostics.operation(context.operation).join("\n")
    assert_match(/result=ok point=notice_post .*notice_kind=reaction/, trace)
    assert_match(/point=notice_target .*reason=stale_handle/, trace)
    assert_match(/result=ok point=notice_target .*trigger=click/, trace)
    assert_match(/point=notice_target .*reason=expired/, trace)
    assert_match(/point=notice_revoke .*reason=expired/, trace)
    refute_includes trace, token.last
    refute_match(/trial-account|test-thread|Moja wiadomość|Ola|❤/, trace)
  end

  def test_notification_click_links_just_the_target_and_opening_to_the_notice
    chat = connect
    @pipe.preview = "private-preview"
    @hub.refresh
    notice = @host.notices.last
    posted = @hub.instance_variable_get(:@notices).fetch(chat.key).context
    log = @hub.diagnostics
    token = notice.options[:action]
    assert_nil @hub.notification_target(token, Object.new) { flunk }
    clicked = nil
    target = @hub.notification_target(token, notice) { |context| clicked = context }
    assert_equal posted.trace, clicked.trace
    Form.steps = [proc do |form|
      log.action(:message_search, surface: :messages, trigger: :shortcut) { nil }
      form.cancel_button.press
    end]
    View.new(@host).run(target, notification: clicked)
    trace = log.operation(posted.operation).join("\n")
    assert_match(/result=start action=open surface=notification trigger=click .*parent=#{clicked.operation}/, trace)
    assert_includes trace, "point=inbox_select"
    refute_includes trace, "action=message_search"
    assert_includes log.report, "action=message_search"
    refute_includes trace, token.last
    refute_match(/private-preview|trial-account|test-thread/, trace)
  end

  def test_new_notification_click_after_clear_preserves_the_action_without_old_trace
    chat = connect
    @pipe.preview = "private-preview"
    @hub.refresh
    notice = @host.notices.last
    log = @hub.diagnostics
    log.clear
    context = nil
    assert_equal chat.key, @hub.notification_target(notice.options[:action], notice) { |clicked| context = clicked }
    assert log.active_context?(context)
    assert_includes log.report, "point=notice_target"
    refute_includes log.report, "point=notice_post"
    log.clear
    Form.steps = [proc { |form| form.cancel_button.press }]
    View.new(@host).run(chat.key, notification: context)
    assert_empty Form.steps
    assert_includes log.report, "action=open surface=notification trigger=click"
    refute_includes log.report, context.operation
  end

  def test_revoke_records_the_host_result_instead_of_assuming_success
    log = @hub.diagnostics
    context = nil
    log.detail(:notice_post, :ok, network: :whatsapp) { |parent| context = parent }
    [[true, :ok], [false, :skipped], [nil, :unconfirmed]].each do |result, expected|
      handle = Object.new
      handle.define_singleton_method(:revoke) { result }
      MessageNotices.revoke_local(handle, context: context, kind: "mention", reason: :read)
      row = log.operation(context.operation).last
      assert_includes row, "result=#{expected} point=notice_revoke"
      assert_includes row, "reason=read ready=true accepted=#{!!result}"
    end
    MessageNotices.revoke_local(nil, context: context)
    assert_includes log.operation(context.operation).last, "ready=false accepted=false"
  end

  def test_notice_trace_distinguishes_failure_from_a_missing_handle_and_never_logs_the_action
    log = @hub.diagnostics
    fake = Object.new
    fake.define_singleton_method(:notify_local) { |*, **| nil }
    assert_nil MessageNotices.post_local(fake, "Sensitive", "secret-kind", log: log, action: ["notice", "test-token"])
    fake.define_singleton_method(:notify_local) { |*, **| raise "Sensitive" }
    assert_raises(RuntimeError) { MessageNotices.post_local(fake, "Sensitive", "reaction", log: log) }
    assert_match(/result=unconfirmed point=notice_post .*ready=false/, log.report)
    assert_match(/result=error point=notice_post .*notice_kind=reaction/, log.report)
    refute_match(/Sensitive|test-token|secret-kind/, log.report)
  end
end

module Programs
  # Revoking hides an item from the queue. Elten can still display and open
  # that item in its local history until the original lifetime expires.
  LocalNotification = Struct.new(:body, :options, :revoked, :lifetime) do
    include SimulatedNotificationPresentation
    def revoke = self.revoked = true
  end

  module LocalNotifications
    def self.limit_lifetime(notice, seconds) = notice.lifetime = seconds
  end
end

class CallTest
  def test_all_elten_dnd_modes_keep_local_entries_and_separate_calls_from_messages
    [[false, false], [true, false], [false, true], [true, true]].each do |messages, calls|
      EltenAPI::UI.muted = messages
      EltenAPI::UI.calls_muted = calls
      %w[private group voice media reaction group_reaction ring missed].each do |kind|
        quiet = messages || (calls && %w[ring missed].include?(kind))
        notice = MessageNotices.post_local(@host, "Event", kind, title: "Test", sound: "new", expires_in: 300)
        assert_equal quiet, notice.default_suppressed?, kind
        assert_equal quiet, notice.options[:sound].nil?, kind
        refute notice.revoked
      end
    end
  end

  def test_private_incoming_call_hides_name_in_automatic_window_but_not_in_manually_opened_history
    @hub.configure(NETWORKS.keys, false, false, previews: [], foreground_calls: [])
    @wa.events << event
    @hub.tick_calls
    call = @hub.calls.list.first
    refute_match(/Anna|Maria/, @host.notices.first.body)
    refute_match(/Anna|Maria/, @screen.send(:label, call, automatic: true))
    assert_includes @screen.send(:label, call), "Maria"
    assert_includes @screen.send(:label, call, automatic: true), "WhatsApp"
  end

  def local_history
    def @host.notify_local(body, **options)
      notice = Programs::LocalNotification.new(body, options, false, options.fetch(:expires_in))
      notices << notice
      notice
    end
  end

  def test_global_privacy_expires_named_missed_alert_and_quietly_redacts_active_calls
    local_history
    prefs = NotificationPreferences.new(%w[messenger whatsapp], "messenger" => %w[missed], "whatsapp" => %w[ring])
    @hub.configure(NETWORKS.keys, false, false, preferences: prefs, previews: NETWORKS.keys)
    @wa.events << event
    @ms.events << event("missed")
    @hub.tick_calls
    missed = @host.notices.find { |item| item.options[:title] == "Messenger" }
    ringing = @host.notices.find { |item| item.options[:title] == "WhatsApp" }
    assert_includes missed.body, "Anna"
    assert_equal missed.options[:action], @hub.notification_target(missed.options[:action], missed)
    assert_nil @hub.notification_target(missed.options[:action], ringing)
    @hub.configure(NETWORKS.keys, false, false, preferences: prefs, previews: [])
    assert missed.revoked
    assert_operator missed.lifetime, :<, 1
    assert_nil @hub.notification_target(missed.options[:action], missed)
    assert ringing.revoked
    assert_nil @hub.notification_target(ringing.options[:action], ringing)
    replacement = @host.notices.last
    refute_match(/Anna|Maria/, replacement.body)
    assert replacement.default_suppressed?
    assert_equal ringing.options[:action], @hub.notification_target(replacement.options[:action], replacement)
  end

  def test_missed_notice_does_not_reactivate_a_previous_ringing_handle
    local_history
    prefs = NotificationPreferences.new(["messenger"], "messenger" => %w[ring missed])
    @hub.configure(NETWORKS.keys, false, false, preferences: prefs)
    @ms.events << event
    @hub.tick_calls
    ringing = @host.notices.first
    action = ringing.options[:action]
    ringing.revoke # The notification centre can do this before dispatch.
    assert_equal action, @hub.notification_target(action, ringing)
    EltenAPI::UI.muted = true
    assert_equal action, @hub.notification_target(action, ringing)
    EltenAPI::UI.calls_muted = true
    assert_equal action, @hub.notification_target(action, ringing)
    EltenAPI::UI.calls_muted = EltenAPI::UI.muted = false
    @ms.events << event("missed")
    @hub.tick_calls
    missed = @host.notices.last
    assert_operator ringing.lifetime, :<, 1
    assert_nil @hub.notification_target(action, ringing)
    assert_equal action, @hub.notification_target(action, missed)
    EltenAPI::UI.calls_muted = true
    assert_equal action, @hub.notification_target(action, missed)
    EltenAPI::UI.calls_muted = false
    EltenAPI::UI.muted = true
    assert_equal action, @hub.notification_target(action, missed)
    @hub.tick_calls
    assert_equal 300, missed.lifetime
    EltenAPI::UI.muted = false
    assert_equal action, @hub.notification_target(action, missed)
  end

  def test_hidden_chat_and_session_change_block_only_the_affected_call_notifications
    local_history
    @wa.events << event
    @ms.events << event
    @hub.tick_calls
    wa = @host.notices.find { |item| item.options[:title] == "WhatsApp" }
    ms = @host.notices.find { |item| item.options[:title] == "Messenger" }
    @hub.remove(@chat)
    assert_nil @hub.notification_target(wa.options[:action], wa)
    assert_operator wa.lifetime, :<, 1
    refute ms.revoked
    assert_equal ms.options[:action], @hub.notification_target(ms.options[:action], ms)
    Session.token = "changed"
    assert_nil @hub.notification_target(ms.options[:action], ms)
    assert_operator ms.lifetime, :<, 1
  end

  def test_message_card_about_a_missed_call_also_obeys_calls_only_dnd
    local_history
    chat = handoff_chat("messenger", encrypted: false)
    missed = chat.with(notice_kind: "missed", preview: "1", unread: 1)
    other = chat.with(id: "d", preview: "2", unread: 1)
    prefs = NotificationPreferences.new(["messenger"], "messenger" => %w[missed private])
    @hub.configure(NETWORKS.keys, false, false, preferences: prefs)
    @hub.send(:update_notices, [missed, other], [], {})
    first, second = @host.notices
    assert_equal missed.key, @hub.notification_target(first.options[:action], first)
    EltenAPI::UI.calls_muted = true
    assert_equal missed.key, @hub.notification_target(first.options[:action], first)
    @hub.send(:expire_notices)
    refute first.revoked
    refute second.revoked
    assert_equal other.key, @hub.notification_target(second.options[:action], second)
  end

  def test_retired_video_setting_does_not_enable_calls_or_replay_missed_alerts
    selected = NotificationPreferences.new(["whatsapp"], "whatsapp" => %w[video_ring missed])
    @hub.configure(NETWORKS.keys, false, false, preferences: selected, sounds: { "whatsapp_missed" => "feed_update" })
    @wa.events << event << event("incoming", "b" * 32).merge("video" => true)
    @hub.tick_calls
    assert_empty @host.notices
    refute @hub.notifications.allow?("whatsapp", "ring")
    @wa.events << event("answered", "b" * 32) << event("missed") << event("missed")
    2.times { @hub.tick_calls }
    assert_equal 1, @host.notices.size
    refute @host.notices.first.revoked
    assert_equal "feed_update", @host.notices.last.options[:sound]
    EltenAPI::UI.calls_muted = true
    @wa.events << event("missed", "c" * 32)
    @hub.tick_calls
    EltenAPI::UI.calls_muted = false
    @hub.tick_calls
    assert_equal 2, @host.notices.size
    assert @host.notices.last.default_suppressed?
    refute @host.notices.last.revoked
    assert_nil @host.notices.last.options[:sound]
  end

  def test_calls_respect_confirmed_mute_outside_the_visible_page
    account = @chat.account
    @wa.define_singleton_method(:account) { account }
    @hub.inbox.hide(["whatsapp", account.id, "not-listed"], true)
    @wa.events << event.merge("muted" => true) << event("incoming", "b" * 32).merge("chat" => "not-listed")
    @hub.tick_calls
    assert_empty @host.notices
    3.times { @hub.tick_calls }
    decisions = @hub.diagnostics.report.lines.grep(/point=notice_decision .*notice_kind=ring/)
    assert_equal 2, decisions.size
    assert decisions.any? { |line| line.include?("reason=muted") }
    assert decisions.any? { |line| line.include?("reason=hidden") }
    refute_includes @hub.diagnostics.report, "not-listed"
    @wa.events << event("incoming", "c" * 32).merge("chat" => "unknown")
    @hub.tick_calls
    assert_equal 1, @host.notices.size
  end
end

class SoundFileTest
  def test_an_existing_link_cannot_be_overwritten_when_choosing_a_tone
    token = @picker.store("whatsapp", @bytes)
    file = @host.data_path("whatsapp-#{token}")
    File.delete(file)
    File.link(@source, file)
    assert_nil @picker.path("whatsapp", token)
    assert_raises(IOError) { @picker.store("whatsapp", @bytes) }
    assert_equal @bytes, File.binread(@source)
  end
end
