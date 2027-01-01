class WhatsAppGroupTest < Minitest::Test
  include Communicator

  class Pipe < WhatsAppTest::Pipe
    attr_accessor :members, :permissions, :error, :partial, :wrong_group

    def initialize
      super
      self.account = "1" * 32
      self.summary = { "group" => true, "title" => "Próba", "id" => "123@g.us" }
      self.permissions = { "admin" => true, "can_add" => true, "can_rename" => true, "can_mention" => true }
      self.members = [
        { "id" => "a" * 32, "name" => "", "self" => true, "role" => "admin" },
        { "id" => "b" * 32, "name" => "Ada, +12025550144", "self" => false, "role" => "member" },
        { "id" => "c" * 32, "name" => "Maja", "self" => false, "role" => "owner" }
      ]
    end

    def call(data, token, **)
      token.raise_if_cancelled!
      case data["op"]
      when "hello" then super.merge("group_management" => true)
      when "probe_phone"
        @requests << data
        { "recipient" => "c" * 64, "phone" => data.fetch("phone"), "title" => "Iga" }
      when "group_members"
        @requests << data
        { "ok" => true, "account" => account, "chat" => summary["id"], "name" => summary["title"],
          "members" => members, "ticket" => "d" * 32 }.merge(permissions)
      when "group_change"
        @requests << data
        raise Communicator::Failure.new(error) if error
        self.summary["title"] = data["text"] if data["action"] == "rename"
        self.summary["readonly"] = true if data["action"] == "leave"
        { "ok" => true, "account" => account, "chat" => wrong_group ? "1234@g.us" : summary["id"],
          "action" => data["action"], "ticket" => data["ticket"], "added" => !partial, "id" => "message" }
      else super
      end
    end
  end

  class Dialog < Communicator::WhatsAppGroupView
    attr_accessor :choices, :answers, :consent, :before_confirm
    attr_reader :questions, :alerts, :lists, :retained

    def input_text(*, **) = answers.shift
    def alert(text) = (@alerts ||= []) << text
    def display_text(text, **) = @retained = text

    def choose_index(items, **)
      (@lists ||= []) << items
      choices.shift || -1
    end

    def confirm(text)
      (@questions ||= []) << text
      before_confirm&.call
      consent
    end
  end

  def setup
    Session.token = "session"
    @host = Host.new
    @hub = @host.hub = Hub.new(@host)
    @hub.configure(["whatsapp"], false, false)
    @pipe = Pipe.new
    @view = View.new(@host)
    @hub.pair_whatsapp(nil, WhatsApp.new(@pipe, @hub.diagnostics), restore: true)
    @chat = @hub.inbox.visible.first
    @dialog = Dialog.new(@hub, @view)
    @dialog.consent = true
  end

  def changes
    @pipe.requests.select { |req| req["op"] == "group_change" }
  end

  def test_direct_group_menu_and_tips
    menu = TestMenu.new
    command = nil
    InboxView.new(@view, @host).context_menu(menu, @chat.key) { |item| command = item }
    menu.choose(/Uczestnicy i ustawienia grupy/)
    assert_equal :group_members, command.action
    assert_equal @chat, command.chat
    refute @hub.whatsapp_groups?(@chat.with(group: false))
    refute @hub.whatsapp_groups?(@chat.with(account: BeeperWhatsAppAccount.new("whatsapp", @chat.account.id, nil)))
    refute @hub.whatsapp_groups?(@chat.with(account: DirectAccount.new("telegram", @chat.account.id, nil)))
    refute @hub.whatsapp_groups?(@chat.with(account: DirectAccount.new("whatsapp", "c" * 32, nil)))
    entry = NewConversationTest::Dialog.new(@hub, @view)
    entry.choices = [-1]
    entry.run
    assert_includes entry.lists.first.first, "Utwórz grupę WhatsApp"
    assert_empty changes
  end

  def test_single_verified_participant_and_no_private_message
    @dialog.answers = ["123", "Rodzina", "+1 202 555 0143"]
    @pipe.partial = true
    assert @dialog.create
    assert_match(/Rodzina.*Iga.*12025550143/, @dialog.questions.first)
    assert_match(/nie potwierdził/, @dialog.alerts.last)
    assert_equal({ "op" => "group_change", "account" => @pipe.account, "action" => "create",
      "recipient" => "c" * 64, "text" => "Rodzina" }, changes.fetch(0))
    @dialog.choices, @dialog.answers = [1], ["+1 202 555 0143"]
    assert_equal :add, @dialog.manage(@chat)
    assert_equal "add", changes.last["action"]
    assert_equal "c" * 64, changes.last["recipient"]
    refute @pipe.requests.any? { |r| %w[send start_chat].include?(r["op"]) }
    refute_match(/Iga|Rodzina|12025550143|cccccc/, @hub.diagnostics.report)
  end

  def test_member_roles_and_cancelled_confirmation
    @dialog.choices = [0, 1, 1]
    assert_equal :promote, @dialog.manage(@chat)
    assert_equal "b" * 32, changes.first["id"]
    assert_match(/Ada.*Próba/, @dialog.questions.first)
    assert_includes @dialog.lists[1], "Maja, Założyciel grupy"
    @pipe.members[1]["role"] = "admin"
    @dialog.choices = [0, 1, 1]
    assert_equal :demote, @dialog.manage(@chat)
    @dialog.choices = [0, 1, 2]
    @dialog.consent = false
    @dialog.manage(@chat)
    assert_equal %w[promote demote], changes.map { |r| r["action"] }
    @dialog.choices = [0, 1, 2]
    @dialog.consent = true
    assert_equal :remove, @dialog.manage(@chat)
    assert_equal "b" * 32, changes.last["id"]
  end

  def test_group_settings_and_draft_survive_rename_and_leave
    @hub.save_draft(@chat.key, "Szkic")
    @dialog.choices, @dialog.answers = [2], ["Nowa nazwa"]
    assert_equal :rename, @dialog.manage(@chat)
    current = @hub.inbox.chats.fetch(@chat.key)
    assert_equal "Nowa nazwa", current.title
    @dialog.choices = [3]
    assert_equal :leave, @dialog.manage(current)
    refute @hub.inbox.chats.fetch(@chat.key).writable?
    assert_equal "Szkic", @hub.drafts[@chat.key]
  end

  def test_mention_does_not_send_a_name_or_replace_an_existing_draft
    @hub.save_draft(@chat.key, "Szkic")
    @dialog.choices, @dialog.answers = [0, 1, 0], ["Wiadomość prywatna"]
    assert_equal :mention, @dialog.manage(@chat)
    assert_equal "Wiadomość prywatna", changes.first["text"]
    assert_equal "b" * 32, changes.first["id"]
    assert_equal "Szkic", @hub.drafts[@chat.key]
    refute_match(/Wiadomość prywatna|Ada|12025550144|bbbbbb|dddddd/, @hub.diagnostics.report)
    @pipe.error = :uncertain
    @dialog.choices, @dialog.answers = [0, 1, 0], ["Do skopiowania"]
    assert_equal :failed, @dialog.manage(@chat)
    assert_equal "Do skopiowania", @dialog.retained
    assert_equal 2, changes.size
  end

  def test_reject_stale_malformed_or_ambiguous_member_choices
    group = @hub.whatsapp_group(@chat)
    assert_empty group.actions(group.members.first)
    assert_equal [:mention], group.actions(group.members.last)
    assert_empty group.actions(group.members[1].dup)
    @pipe.members.last["name"] = "ada, +12025550144"
    @dialog.choices = [0, 1]
    @dialog.manage(@chat)
    assert_nil @dialog.questions
    assert_match(/Kilka osób/, @dialog.alerts.last)
    @pipe.members.last["name"] = ""
    @dialog.choices = [0, 2]
    @dialog.manage(@chat)
    assert_equal "Brak dostępnych działań dla tego uczestnika.", @dialog.alerts.last
    @pipe.members.last["id"] = @pipe.members[1]["id"]
    assert_equal :unavailable, assert_raises(Failure) { @hub.whatsapp_group(@chat) }.reason
    @pipe.members.pop
    @dialog.choices = [3]
    @dialog.before_confirm = proc { @hub.disconnect }
    @dialog.manage(@chat)
    assert_empty changes
  end

  def test_non_admin_and_unrelated_group_ack
    @pipe.permissions.transform_values! { false }
    group = @hub.whatsapp_group(@chat)
    assert_empty group.actions(group.members[1])
    assert_equal :denied, assert_raises(Failure) { @hub.change_whatsapp_group(:remove, group: group, member: group.members[1]) }.reason
    assert_empty changes
    @pipe.wrong_group = true
    @dialog.choices = [1]
    @dialog.manage(@chat)
    assert_equal ["Uczestnicy grupy. 3", "Opuść grupę"], @dialog.lists.first
    assert_match(/nie potwierdził/, @dialog.alerts.last)
    assert_equal 1, changes.size
  end

  def test_muted_mention_is_opt_in_and_respects_privacy
    @hub.configure(["whatsapp"], false, true, previews: [], sounds: { "whatsapp_mention" => "feed_mention" })
    @pipe.summary.merge!("muted" => true, "notice_kind" => "mention", "mention_verified" => true,
      "last_mine" => false, "last_sender" => "Ada", "preview_text" => "Prywatna treść")
    @pipe.preview = "default"
    @hub.refresh
    refute @hub.wa_muted_mentions
    assert_empty @host.notices
    @hub.configure(["whatsapp"], false, true, wa_muted_mentions: true)
    @hub.refresh
    assert_empty @host.notices
    @pipe.preview = "new-mention"
    @hub.refresh
    assert_equal 1, @host.notices.size
    notice = @host.notices.first
    assert_equal "Nowa wiadomość.", notice.body
    assert_equal "feed_mention", notice.options[:sound]
    current = @hub.inbox.chats.fetch(@chat.key)
    assert current.muted
    assert @hub.notify_chat?(current)
    refute @hub.notify_chat?(current, "typing")
    refute @hub.notify_chat?(current, "group_reaction")
    refute @hub.notify_chat?(current.with(account: BeeperWhatsAppAccount.new("whatsapp", current.account.id, nil)))
    refute @hub.notify_chat?(current.with(account: DirectAccount.new("whatsapp", "other", nil)))
    refute @hub.notify_chat?(current.with(preview: "old"))
    refute @hub.notify_chat?(current.with(notice_silent: true))
    @hub.configure(["whatsapp"], false, true, wa_muted_mentions: false)
    assert notice.revoked
    assert_nil @hub.notification_target(notice.options[:action])
    refute_match(/Ada|Prywatna treść|new-mention/, @hub.diagnostics.report)
  end

  def test_unverified_or_hidden_messages_remain_muted
    @hub.configure(["whatsapp"], false, true, wa_muted_mentions: true)
    @pipe.summary.merge!("muted" => true, "notice_kind" => "mention", "last_mine" => false)
    @pipe.preview = "no-evidence"
    @hub.refresh
    @pipe.summary["mention_verified"] = true
    %w[group reply media].each do |kind|
      @pipe.preview = kind
      @pipe.summary["notice_kind"] = kind
      @hub.refresh
    end
    @pipe.summary["notice_kind"] = "mention"
    @pipe.preview = "disabled"
    @hub.configure(["whatsapp"], false, true, preferences: NotificationPreferences.new(["whatsapp"], "whatsapp" => ["group"]))
    @hub.refresh
    @hub.configure(["whatsapp"], false, true, preferences: NotificationPreferences.new(["whatsapp"], "whatsapp" => ["mention"]))
    @hub.inbox.define_singleton_method(:hidden?) { |_| true }
    @pipe.preview = "hidden"
    @hub.refresh
    assert_empty @host.notices
  end

  def test_muted_mention_setting_requires_direct_whatsapp_and_mentions
    @hub.configure(["whatsapp"], false, true)
    Form.steps = [proc do |form|
      category = form.fields.first
      category.index = category.options.index("WhatsApp")
      category.trigger(:move)
      checkbox = form.fields.find { |field| field.header.start_with?("Powiadamiaj, gdy ktoś mnie oznaczy") }
      assert_instance_of CheckBox, checkbox
      refute checkbox.checked
      checkbox.toggle
      route = form.fields.find { |field| field.header == "Sposób połączenia" }
      route.index = 1
      route.trigger(:move)
      refute_includes form.fields, checkbox
      route.index = 0
      route.trigger(:move)
      assert_includes form.fields, checkbox
      types = form.fields.find { |field| field.header == "Typy powiadomień" }
      types.selected.fill(false)
      types.select_multiselection_indices([types.keys.index("group")])
      refute_includes form.fields, checkbox
      types.select_multiselection_indices([types.keys.index("mention")])
      assert_includes form.fields, checkbox
      form.fields[-2].press
    end]
    ModuleSettings.new(@host, @view).run
    assert @hub.wa_muted_mentions
    assert Hub.new(@host).wa_muted_mentions
  end
end
