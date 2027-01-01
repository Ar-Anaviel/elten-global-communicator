class WhatsAppTest
  def reaction_event
    { "chat" => "test-thread", "name" => "Ola", "emoji" => "❤", "id" => "mine",
      "mine" => true, "text" => "Moja wiadomość" }
  end

  def test_incoming_preview_and_reactions_are_separate_and_actionable
    @pipe.reaction_events = [reaction_event]
    chat = connect
    assert_empty @host.notices
    @pipe.summary = { "preview_text" => "Hej!\nCo słychać?", "last_sender" => "Ola", "last_mine" => false }
    @pipe.preview = "m2"
    @pipe.reaction_events = [reaction_event, reaction_event.merge("mine" => false), reaction_event.merge("chat" => "other")]
    @hub.refresh
    @hub.refresh
    assert_equal 2, @host.notices.size
    message, reaction = @host.notices
    assert_equal "WhatsApp", message.options[:title]
    assert_equal "Ola, Hej! Co słychać?", message.body
    assert_equal chat.key, @hub.notification_target(message.options[:action])
    assert_equal "Ola, Reakcja na Twoją wiadomość. Serce.", reaction.body
    refute_includes reaction.body, "Moja wiadomość"
    assert_equal ["reaction", chat.key, "mine"], @hub.notification_target(reaction.options[:action])
    assert_equal message.options[:sound], reaction.options[:sound]
    @pipe.unread = 0
    @hub.refresh
    assert message.revoked
    refute reaction.revoked
    @pipe.messages = [{ "id" => "mine", "mine" => true, "text" => "Moja wiadomość", "time" => 1720000000,
      "reactions" => [{ "name" => "Ola", "emoji" => "❤", "mine" => false }] },
      { "id" => "m2", "mine" => false, "text" => "Hej!", "time" => 1720000010 }]
    Form.steps = [proc do |form|
      list = form.fields.first
      assert_equal "mine", list.keys.fetch(list.index)
      assert_match(/Reakcje.*Serce.*\d\d:\d\d\z/, list.options.fetch(list.index))
      form.cancel_button.press
    end]
    View.new(@host).dispatch(@hub.notification_target(reaction.options[:action]))
    assert_empty Form.steps
    assert reaction.revoked
    refute_match(/Ola|Moja wiadomość|Hej!/, @hub.diagnostics.report + @host.state.inspect)
  end

  def test_reaction_notifications_honour_mute_and_preview_settings
    @pipe.unread = 0
    @pipe.preview = nil
    chat = connect
    emit = proc { @pipe.reaction_events = [reaction_event]; @hub.refresh }
    EltenAPI::UI.muted = true
    emit.call
    assert @host.notices.first.default_suppressed?
    assert_nil @host.notices.first.options[:sound]
    EltenAPI::UI.muted = false
    @hub.refresh
    @hub.remove(chat)
    emit.call
    @hub.inbox.hide(chat.key, false)
    @pipe.summary = { "muted" => true }
    emit.call
    @pipe.summary = {}
    @hub.configure(["whatsapp"], false, false)
    emit.call
    assert_equal 1, @host.notices.size
    assert @host.notices.first.revoked
    log = @hub.diagnostics.report
    assert_match(/point=notice_post .*notice_kind=reaction .*dnd=true quiet=true sound=false/, log)
    %w[hidden muted disabled].each do |reason|
      assert_match(/point=notice_decision .*notice_kind=reaction .*reason=#{reason}\b/, log)
    end
    @hub.configure(["whatsapp"], false, true, previews: [])
    emit.call
    assert_equal "Reakcja na Twoją wiadomość.", @host.notices.last.body
    @pipe.unread = 1
    @pipe.preview = "m2"
    @pipe.summary = { "last_sender" => "Ola", "preview_text" => "Tajemnica" }
    @hub.refresh
    assert_equal "Nowa wiadomość.", @host.notices.last.body
    assert_empty Hub.new(@host).previews
    @hub.disconnect
    assert @host.notices.all?(&:revoked)
  ensure
    EltenAPI::UI.muted = false
  end

  def test_edit_or_withdrawal_revokes_the_previous_notification_without_repeating_it
    connect
    @pipe.preview = "m2"
    @pipe.summary = { "preview_text" => "Przed edycją", "last_sender" => "Ola" }
    @hub.refresh
    original = @host.notices.last
    @pipe.summary["preview_text"] = "Po edycji"
    @hub.refresh
    assert original.revoked
    assert_match(/point=notice_revoke .*reason=stale_preview/, @hub.diagnostics.report)
    assert_equal 1, @host.notices.size
    @pipe.preview = "m3"
    @hub.refresh
    current = @host.notices.last
    @pipe.preview = nil
    @hub.refresh
    assert current.revoked
    assert_equal 2, @host.notices.size
  end

  def test_queued_reaction_respects_changes_before_speaking
    chat = connect
    @hub.active = chat.key
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    @hub.configure(["whatsapp"], false, true, previews: [])
    assert_nil @hub.take_reaction_announcement(chat.key)
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    assert_equal "Reakcja na Twoją wiadomość.", @hub.take_reaction_announcement(chat.key)
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    @hub.configure(["whatsapp"], false, false)
    assert_nil @hub.take_reaction_announcement(chat.key)
  end

  def test_active_chat_reaction_is_announced_once_and_can_be_read_on_demand
    chat = connect
    @hub.active = chat.key
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    assert_empty @host.notices
    assert_match(/point=notice_decision .*notice_kind=reaction .*reason=foreground/, @hub.diagnostics.report)
    assert_match(/Ola.*Serce/, @hub.take_reaction_announcement(chat.key))
    assert_nil @hub.take_reaction_announcement(chat.key)
    data = { "id" => "mine", "time" => 1720000000, "mine" => true, "text" => "Test", "can_react" => true }
    @pipe.messages = [data]
    original = @hub.history(chat).items.first
    data["reactions"] = [{ "emoji" => "❤", "name" => "Ola", "mine" => false },
      { "emoji" => "👍", "name" => "123456789@lid", "mine" => false }, nil, { "emoji" => "\n" }]
    rows = @hub.message_reactions(chat, original)
    assert_equal ["Ola, Serce", "Brak nazwy, Kciuk w górę"], rows.map { |r| Reactions.description(r) }
    @hub.react(chat, original, "😢")
    assert_equal "react", @pipe.requests.last["op"]
    data["reaction"] = "😂"
    assert_raises(Failure) { @hub.react(chat, original, "👍") }
  end

  def test_active_chat_in_background_only_posts_the_configured_notification
    chat = connect
    @hub.configure(["whatsapp"], false, true, previews: [])
    @hub.active = chat.key
    EltenWindow.active = false
    @pipe.preview = "m2"
    @pipe.summary = { "preview_text" => "Prywatna treść", "last_sender" => "Jan" }
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    assert_equal ["Nowa wiadomość.", "Reakcja na Twoją wiadomość."], @host.notices.map(&:body)
    assert_nil @hub.take_reaction_announcement(chat.key)
    EltenAPI::UI.muted = true
    @pipe.preview = "m3"
    @pipe.reaction_events = [reaction_event]
    @hub.refresh
    EltenWindow.active = true
    EltenAPI::UI.muted = false
    @hub.refresh
    assert_nil @hub.take_reaction_announcement(chat.key)
    assert_equal 4, @host.notices.length
    assert @host.notices.last(2).all?(&:default_suppressed?)
    assert_equal ["Nowa wiadomość.", "Reakcja na Twoją wiadomość."], @host.notices.last(2).map(&:body)
  ensure
    EltenWindow.active = true
    EltenAPI::UI.muted = false
  end

  def test_group_attachment_and_length_limit
    connect
    @pipe.preview = "m2"
    @pipe.summary = { "group" => true, "last_sender" => "Ola", "preview_kind" => "voice" }
    @hub.refresh
    assert_equal "Ola, Próba, Wiadomość głosowa", @host.notices.last.body
    @pipe.preview = "m3"
    @pipe.summary["preview_text"] = "Tekst\u202e " + "ą" * 800
    @hub.refresh
    assert_match(/Tekst ą+…\z/, @host.notices.last.body)
    assert_operator @host.notices.last.body.length, :<, 260
    @hub.configure(["whatsapp"], false, true, previews: [])
    assert @host.notices.last.revoked
  end
end

class ThreadScenarioTest
  def test_reaction_shortcuts_keep_draft_selection_and_receive_names
    with_thread do |form, list, editor|
      list.index = 0
      editor.set_text("Szkic")
      refute list.options_menu.shortcuts.key?("l")
      refute list.options_menu.shortcuts.key?("e")
      list.options_menu.shortcuts.fetch("K").call
      assert_equal ["Jan, Kciuk w górę"], @screen.display
      @screen.choice = -1
      list.options_menu.shortcuts.fetch("k").call
      assert_equal 6, @screen.matches.size
      refute @hub.history(@chat).items.first.actions.reaction
      @screen.choice = 1
      list.options_menu.shortcuts.fetch("k").call
      list.options_menu.shortcuts.fetch("K").call
      assert_equal ["Jan, Kciuk w górę", "Ja, Serce"], @screen.display
      assert_match(/Kciuk w górę.*Serce.*\d\d:\d\d\z/, list.options.first)
      list.options_menu.choose(/^Usuń moją reakcję/)
      assert_includes list.options.first, "Kciuk w górę"
      refute_includes list.options.first, "Serce"
      assert_equal 0, list.index
      assert_equal "Szkic", editor.text
      list.index = 1
      list.options_menu.shortcuts.fetch("K").call
      assert_equal "Brak reakcji.", @screen.notice
    end
  end

  def test_picker_uses_the_selected_chat_in_mixed_inbox
    palettes = {
      "whatsapp" => %w[👍 ❤️ 😂 😮 😢 🙏],
      "messenger" => %w[❤️ 😆 😮 😢 😡 👍 👎],
      "telegram" => %w[👍 👎 ❤️ 🔥 🥰 👏 🎉 🤩 😁]
    }
    palettes.each do |network, choices|
      @chat = @hub.inbox.visible.find { |chat| chat.account.network == network }
      with_thread do |_, list, _|
        @screen.choice = choices.size - 1
        list.options_menu.shortcuts.fetch("k").call
        assert_equal choices.map { |value| Reactions.name(value) }, @screen.matches
        assert_equal choices.last, @hub.history(@chat).items.last.actions.reaction
      end
    end
  end
end

class MessengerProbeTest
  def test_messenger_palette_and_backend_do_not_use_whatsapp_defaults
    pipe = login_with("device")
    chat = @hub.inbox.visible.first
    message = @hub.history(chat).items.first
    assert_equal %w[❤️ 😆 😮 😢 😡 👍 👎], @hub.available_reactions(chat, message)
    assert_raises(Failure) { @hub.react(chat, message, "🙏") }
    refute_includes pipe.ops, "react"
    @hub.react(chat, message, "😡")
    assert_equal "😡", pipe.requests.last["emoji"]
  end

  def test_direct_messenger_previews_and_reaction_events
    pipe = login_with("device")
    @hub.configure(["messenger"], false, true, routes: { "messenger" => "direct" })
    pipe.message.merge!("id" => "second", "text" => "Wiadomość", "time" => 1_720_000_011)
    pipe.reaction_events = [{ "chat" => "chat", "id" => "older", "mine" => true, "name" => "Jan",
      "emoji" => "👍", "text" => "Tekst" }]
    @hub.refresh
    @hub.refresh
    assert_equal ["Jan, Wiadomość", "Jan, Reakcja na Twoją wiadomość. Kciuk w górę."], @host.notices.map(&:body)
    assert_equal ["Messenger"], @host.notices.map { |n| n.options[:title] }.uniq
    refute_match(/Jan|Tekst/, @hub.diagnostics.report)
  end
end

class BeeperActionsTest
  def test_beeper_reactions_follow_the_bridge_and_fall_back_to_the_account
    @caps["allowedReactions"] = ["🔥", "🫶", "🔥", "invalid", "👍👎", nil, "1234", :paid]
    assert_equal %w[🔥 🫶], @client.available_reactions(@chat, item, @token)
    @caps["allowedReactions"] = []
    refute item.actions.reactable
    @caps.delete("allowedReactions")
    assert_equal %w[❤️ 😆 😮 😢 😡 👍 👎], @client.available_reactions(@chat, item, @token)
  end

  def test_reaction_names_and_available_options_even_with_one_permitted_emoji
    @details["participants"]["items"] << { "id" => "peer", "fullName" => "Ola" }
    @row["reactions"] = [{ "id" => "r", "participantID" => "peer", "emoji" => true, "reactionKey" => "❤" }]
    assert_equal ["👍"], @client.available_reactions(@chat, item, @token)
    assert_equal [Reaction.new("❤️", "Ola", false, 1)], item.actions.reactions
    @details["isReadOnly"] = true
    refute item.actions.reactable
    assert_equal ["Ola"], item.actions.reactions.map(&:name)
  end
end

class CommunicatorTest
  def test_partial_names_and_counts_are_never_counted_twice
    reactions = [Reaction.new("❤", "", true, 1), Reaction.new("❤️", "Ola", false, 1),
      Reaction.new("❤", "", false, 3), Reaction.new(:custom, "", false, 1)]
    state = MessageActionsState.new(false, false, true, "❤️", reactions)
    assert_equal "Reakcje. Serce, 5. Niestandardowa reakcja.", Reactions.summary(state)
    assert_equal "Serce, 3. Brak listy osób.", Reactions.description(reactions[2])
    assert_equal "Ja, Serce", Reactions.description(reactions[0])
  end

  def test_beeper_sensitive_text_is_not_read_out
    row = @api.data["chats?accountIDs=id&limit=40"]["items"].first
    connect
    row["preview"].merge!("id" => "another", "isViewOnce" => true)
    @hub.refresh
    assert_equal 1, @host.notices.size
    refute_includes @host.notices.first.body, "Żółć"
  end

  def test_beeper_preview_reaction_delta_ignores_initial_and_own_reactions
    row = @api.data["chats?accountIDs=id&limit=40"]["items"].first
    row["participants"] = { "items" => [{ "id" => "self", "isSelf" => true }, { "id" => "peer", "fullName" => "Ola" }] }
    row["type"] = "single"
    old = { "participantID" => "peer", "emoji" => true, "reactionKey" => "😢" }
    row["preview"].merge!("senderID" => "self", "isSender" => true, "reactions" => [old])
    connect
    row["preview"]["reactions"] = [old, old.merge("participantID" => "self")]
    @hub.refresh
    assert_empty @host.notices
    row["preview"]["reactions"] = [old.merge("reactionKey" => "❤")]
    @hub.refresh
    row["preview"]["reactions"] = []
    @hub.refresh
    assert_equal 1, @host.notices.size
    assert_equal "Ola, Reakcja na Twoją wiadomość. Serce.", @host.notices.last.body
  end
end
