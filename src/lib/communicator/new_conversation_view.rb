module Communicator
  class NewConversationView
    include FormChoices

    def initialize(hub, view)
      @hub, @view = hub, view
    end

    def run
      @version = @hub.check_session
      filter = @hub.inbox.filter
      @preferred_account = filter.is_a?(Account) ? filter : @hub.inbox.chats[@hub.inbox.selection]&.account
      preferred = NETWORKS.key?(filter) ? filter : @preferred_account&.network
      while current?
        networks = @hub.new_chat_networks
        return if networks.empty?
        index = networks.size == 1 ? 0 : choose_index(networks.map { |key| NETWORKS.fetch(key) },
          header: Language.text("New conversation. Messaging service"), start_index: networks.index(preferred) || 0)
        return unless index >= 0 && current?
        @network = preferred = networks.fetch(index)
        return if choose_account || networks.one?
      end
    ensure
      @hub.clear_recipients
    end

    private

    def current?
      @version == @hub.check_session && @hub.ready?
    end

    def choose_account
      accounts = @hub.new_chat_accounts(@network)
      @account = accounts.first
      return choose_kind if accounts.size <= 1
      names = accounts.map { |a| Communicator.label(a.name) }
      labels = names.map { |name| name.empty? ? Language.text("Unnamed account") : name }
      index = accounts.index(@preferred_account) || 0
      while current?
        index = choose_index(labels,
          header: Language.text("%{network}. Beeper account") % { network: NETWORKS.fetch(@network) }, start_index: index)
        return false if index < 0 || !current?
        if names[index].empty? || ambiguous_choice?(labels, index)
          alert(Language.text("Give each account a different name in Beeper."))
          next
        end
        @account = accounts.fetch(index)
        return true if choose_kind
      end
    end

    def source_name
      name = NETWORKS.fetch(@network)
      return name unless @account
      account = Communicator.label(@account.name)
      return Language.text("%{network} via Beeper") % { network: name } if account.empty?
      Language.text("%{network}, Beeper account %{account}") % { network: name, account: account }
    end

    def choose_kind
      index = @hub.inbox.filter == :groups ? 1 : 0
      while current?
        groups = @hub.conversation_groups(@network, account: @account)
        options = { person: Language.text("Person") }
        options[:group] = Language.text("Existing group") if groups.any? || @hub.inbox.more?
        options[:create] = Language.text("Create a WhatsApp group") if phone? && @hub.whatsapp_groups?
        return find_person if options.one?
        index = choose_index(options.values, header: source_name, start_index: [index, options.size - 1].min)
        return false if index < 0 || !current?
        opened = case options.keys.fetch(index)
        when :person then find_person
        when :group then find_group
        when :create then WhatsAppGroupView.new(@hub, @view).create
        end
        return true if opened
      end
    end

    def find_group
      query = ""
      while current?
        query = input_text(Language.text("Group name. Leave blank to list groups"),
          text: query, select_all: true, escapable: true, max_length: 120)
        return false unless query && current?
        return true if open_group(query.strip.downcase)
      end
    end

    def available_groups
      @hub.conversation_groups(@network, account: @account, include_older: true)
    rescue Failure => e
      return if e.reason == :interrupted || !current?
      raise unless Inbox::TRANSIENT_ERRORS.include?(e.reason) || e.reason == :offline
      loaded = @hub.conversation_groups(@network, account: @account)
      raise if loaded.empty?
      alert(Language.text("Could not check older groups. Showing the groups already loaded."))
      loaded
    end

    def open_group(query)
      while current?
        groups = available_groups
        return false unless groups && current?
        groups = groups.select { |chat| chat.title.downcase.include?(query) }
        protection = groups.map { |chat| @view.messenger_encryption(chat) }
        labels = groups.each_with_index.map do |chat, i|
          [chat.title, protection[i], @view.last_author(chat),
            (chat.time.strftime("%d.%m, %H:%M") if chat.time.to_i > 0)].compact.join(", ")
        end
        if labels.empty?
          alert(Language.text("No matching group was found in the loaded conversations."))
          return false
        end
        index = choose_index(labels, header: Language.text("Groups. %{source}") % { source: source_name })
        return false if index < 0 || !current?
        if ambiguous_choice?(labels, index)
          alert(Language.text("Several conversations have the same name. The recipient cannot be identified unambiguously."))
          next
        end
        selected = groups.fetch(index)
        if !@hub.inbox.chats.key?(selected.key) && @hub.inbox.more?
          @hub.inbox.expand(all: true)
          @hub.refresh
          return false unless current?
        end
        chat = @hub.conversation_groups(@network, account: @account).find { |item| selected.same_thread?(item) }
        if !chat || chat.title != selected.title || @view.messenger_encryption(chat) != protection[index]
          alert(Language.text("The group details have changed. Select the group again."))
          next
        end
        @hub.inbox.selection = chat.key
        ThreadView.new(@hub, @view, chat).run(reply: true)
        return true
      end
    end

    def phone?
      !@account && @network == "whatsapp"
    end

    def query_prompt
      return Language.text("%{source}. Search contacts") % { source: source_name } if @account
      return Language.text("Phone number with country code, for example +48 or 0048. Press Enter to check this number on WhatsApp") if phone?
      return Language.text("Messenger. Enter a name to search for a person on Meta. Leave blank to show local contacts") if @network == "messenger"
      Language.text("Search Telegram contacts")
    end

    def find_person
      query = ""
      while current?
        @hub.clear_recipients
        query = input_text(query_prompt, text: query, select_all: true, escapable: true, max_length: phone? ? 26 : 120)
        return false unless query && current?
        if phone? && !InternationalPhone.valid?(query)
          alert(Language.text("Enter the full phone number including the country code."))
          next
        end
        begin
          recipients = @hub.search_contacts(@network, query, account: @account)
        rescue Failure => e
          raise unless e.reason == :unavailable
          alert(Language.text("Could not verify the recipient. Check the details you entered."))
          next
        end
        return false unless current?
        if recipients.empty?
          alert(Language.text("No matching contacts found."))
          next
        end
        recipient = choose_recipient(recipients)
        next unless recipient && current?
        result = open_existing(recipient)
        return true if result == :opened
        next unless result == :compose && current?
        compose(recipient)
        if @sent
          if !@chat || !current?
            alert(Language.text("Message accepted. The conversation has not yet appeared in the list."))
          elsif @hub.inbox.hidden?(@chat.key)
            alert(Language.text("Sent. The conversation remains hidden in EGK."))
          else
            @hub.inbox.selection = @chat.key
            alert(Language.text("Sent."))
            ThreadView.new(@hub, @view, @chat).run(after_send: true)
          end
        end
        return true
      end
    end

    def open_existing(recipient)
      chat = @hub.existing_conversation(recipient)
      return :retry unless current?
      return :compose unless chat
      @hub.inbox.selection = chat.key
      ThreadView.new(@hub, @view, chat).run(reply: true)
      :opened
    rescue Failure => e
      return :retry unless current? && e.reason != :interrupted
      case e.reason
      when :partial_contacts
        return :compose if confirm(Language.text("Could not check all conversations. Compose a message without the conversation history?"))
      when :history_unavailable
        alert(Language.text("Could not load the conversation. Check the archive or older conversations in the messaging service."))
      when :unavailable
        alert(Language.text("Could not verify the conversation. Select the contact again."))
      else
        alert(@view.error_text(e.reason))
      end
      :retry
    end

    def label(recipient)
      [recipient.title, recipient.detail].reject { |part| part.to_s.empty? }.join(", ")
    end

    def choose_recipient(recipients)
      return recipients.first if phone? && recipients.one?
      labels = recipients.map { |recipient| label(recipient) }
      index = choose_index(labels, header: Language.text("Select a recipient"))
      return if index < 0
      if ambiguous_choice?(labels, index)
        alert(Language.text("Several people have the same name. Select a recipient you can identify unambiguously."))
        return
      end
      recipients.fetch(index)
    end

    def compose(recipient)
      @chat = nil
      @sent = false
      destination = Language.text("%{name}, %{network}") % { name: label(recipient), network: source_name }
      header = Language.text("New message. %{destination}") % { destination: destination }
      editor = Composer.new(header, type: EditBox::Flags::MultiLine, text: "", detect_text_links: false)
      log = @hub.diagnostics
      editor.trace_draft(log, @network, action: :new_chat)
      submit = Button.new(Language.text("Send"))
      back = Button.new(Language.text("Cancel"))
      form = Form.new([editor, submit, back], quiet: true)
      form.cancel_button = back
      sending = false
      blocked = false
      back.on(:press) do
        next if sending
        discard = editor.text.empty? || confirm(Language.text("Discard the unsent message?"))
        log.detail(:draft_state, discard ? :cancelled : :declined, network: @network, reason: :discard,
          has_draft: !editor.text.empty?)
        form.resume if discard
      end
      send_text = proc do |step|
        if sending || @sent || blocked || !current?
          step.result = blocked ? :unavailable : (sending || @sent ? :already_pending : :session_changed)
          log.detail(:message_submit, step.result, network: @network, sending: sending, accepted: @sent, retry: blocked)
          next if sending || @sent
          next form.resume unless current?
          next alert(Language.text("Copy the text and select the recipient again."))
        end
        text = editor.message_text
        if text.strip.empty?
          step.result = :skipped
          log.detail(:message_submit, :skipped, network: @network, empty: true)
          next alert(Language.text("Enter a message."))
        end
        sending = true
        attempted = false
        begin
          log.observe(:send_check, network: @network, action: :new_chat) { @hub.validate_first_message!(recipient, text) }
          consent = confirm(Language.text("Send the first message? Recipient. %{destination}") % { destination: destination })
          log.detail(:message_submit, consent ? :confirmed : :declined, network: @network)
          unless consent
            step.result = :declined
            next
          end
          unless current?
            step.result = :session_changed
            next form.resume
          end
          attempted = true
          @chat = @hub.start_chat(recipient, text)
          @sent = true
          form.resume
        rescue Failure => e
          step.result = e.reason
          log.detail(:message_submit, e.reason, error: e, network: @network, sending: attempted, has_draft: true)
          next form.resume unless current?
          # A fresh search returns one-use IDs. The same display name never
          # authorizes resending a draft to a new recipient or session.
          blocked = attempted || e.reason == :unavailable
          form.replace_fields([editor, back], fallback: :first) if blocked
          form.index = editor
          reason = if e.is_a?(MessageLimits::TooLong)
            e.hint
          elsif e.reason == :encryption && @network == "messenger"
            Language.text("Could not start an encrypted conversation. Check your inbox for an existing conversation with this person.")
          elsif e.reason == :unsupported && @account
            Language.text("Beeper does not support starting conversations on this account.")
          elsif e.reason == :unavailable
            Language.text("The recipient could not be verified.")
          else
            @view.error_text(e.reason)
          end
          alert(blocked ? Language.text("%{reason} Copy the text and select the recipient again.") % { reason: reason } : reason)
        ensure
          sending = false
        end
      end
      dispatch = proc do |trigger|
        editor.with_draft_trace do
          log.action(:message_send, network: @network, trigger: trigger, surface: :composer, opening: true, &send_text)
        end
      end
      submit.on(:press) { dispatch.call(:button) }
      editor.on(:select) { dispatch.call(:shortcut) }
      bindings = EltenAPI::Controls::FormBindings.new
      bindings.timer(form, 0.5, repeat: true) { form.resume unless current? || sending }
      form.wait
    ensure
      bindings&.close
      editor&.reset_after_send(reason: @sent ? :sent : :discard)
    end
  end
end
