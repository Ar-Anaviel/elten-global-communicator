module Communicator
  class ScheduleView
    include FormChoices

    def initialize(hub)
      @hub = hub
      @generation = hub.check_session
    end

    def plan(chat, text, previous: nil)
      options = { time: Language.text("At a specific date and time") }
      options[:online] = Language.text("When the contact is online") if @hub.online_option?(chat, previous: previous)
      return if !text && !options.key?(:online)
      if text && options.size > 1
        index = choose_index(options.values, header: Language.text("Schedule message"))
        return if index < 0 || !current?
        timed = options.keys.fetch(index) == :time
      else
        timed = !!text
      end
      if timed
        due = pick_time(previous&.due)
        return unless due && current?
        question = Language.text("Send to %{name} on %{date}? Elten must be running and the account connected. After two minutes the message will be marked as missed.") %
          { name: chat.title, date: local_time(due) }
      else
        prompt = text ? Language.text("Send to %{name} as soon as EGK sees this contact online?") :
          Language.text("Notify me once when EGK sees %{name} online?")
        question = [prompt % { name: chat.title },
          Language.text("Elten must be running. If the contact hides their status, this may remain pending."),
          chat.account.network == "whatsapp" ? Language.text("While waiting, WhatsApp may show you as online and share your profile name and delivery receipts.") : nil].compact.join(" ")
      end
      return unless confirm(question) && current?
      @hub.schedule_message(chat, text, due, previous: previous)
    end

    def manage
      while current?
        rows = @hub.schedules
        return alert(Language.text("No scheduled messages or online alerts.")) if rows.empty?
        index = choose_index(rows.map { |row| label(row) }, header: Language.text("Scheduled messages"))
        return if index < 0 || !current?
        item = rows.fetch(index)
        next unless @hub.schedules.include?(item)
        if @hub.sending_scheduled?(item)
          alert(Language.text("Sending"))
          next
        end
        choices = {}
        choices[:view] = Language.text("Show message text") unless item.alert?
        chat = @hub.scheduled_chat(item)
        choices[:change] = Language.text("Reschedule") if chat && (!item.alert? || @hub.online_option?(chat, previous: item))
        choices[:cancel] = Language.text("Remove from schedule")
        action = choose_index(choices.values, header: label(item))
        next if action < 0 || !current?
        case choices.keys.fetch(action)
        when :view then display_text(item.text, header: item.title)
        when :cancel
          @hub.cancel_scheduled(item) if confirm(Language.text("Remove this scheduled action?")) && current?
        when :change
          if item.state == "uncertain"
            next unless confirm(Language.text("The message may already have been sent. Have you checked the conversation and want to schedule it again?")) && current?
          end
          alert(Language.text("Schedule updated.")) if plan(chat, item.text, previous: item)
        end
      end
    end

    private

    def current? = @generation == @hub.check_session

    def local_time(seconds)
      Time.at(seconds).getlocal.strftime("%Y-%m-%d %H:%M:%S %z")
    end

    def label(item)
      mode = if item.alert?
        Language.text("Online alert")
      elsif item.online?
        Language.text("When the contact is online")
      else
        local_time(item.due)
      end
      state = if @hub.sending_scheduled?(item)
        Language.text("Sending")
      elsif item.state == "uncertain"
        Language.text("Sending unconfirmed. Check the conversation before trying again.")
      elsif item.state == "failed"
        Language.text("Not sent. Check the connection and reschedule.")
      elsif item.state == "missed"
        Language.text("Missed. Reschedule to send.")
      elsif !@hub.scheduled_chat(item)
        Language.text("Waiting for the original account and conversation")
      else
        Language.text("Waiting")
      end
      account = item.route.delete_prefix("beeper/") unless item.route == "direct"
      type = item.group ? Language.text("Group messages") : Language.text("Private messages")
      [NETWORKS.fetch(item.network), account, item.title, type, mode, state, Communicator.label(item.text, 60)].compact.reject(&:empty?).join(". ")
    end

    def pick_time(seconds)
      now = Time.now
      start = seconds && seconds > now.to_i ? Time.at(seconds) : now + 3600
      picker = DateButton.new(Language.text("Date and time on this computer"), now.year..2100, include_hour: true)
      picker.setdate(start.year, start.month, start.day, start.hour, start.min, seconds ? start.sec : 0)
      done = Button.new(Language.text("Schedule message"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([picker, done, cancel], quiet: true)
      form.cancel_button = cancel
      due = nil
      cancel.on(:press) { form.resume }
      done.on(:press) do
        parts = [picker.year, picker.month, picker.day, picker.hour, picker.min, picker.sec]
        time = Time.local(*parts) if picker.year >= now.year
        if time && time > Time.now && time.to_a.first(6).reverse == parts
          due = time.to_i
          form.resume
        else
          alert(Language.text("Select a valid date and time in the future."))
        end
      rescue ArgumentError
        alert(Language.text("Select a valid date and time in the future."))
      end
      form.wait
      due
    end
  end

  module ThreadSchedule
    private

    def schedule_options(menu, chat)
      return if @recording || @opening_recorder || !@edit || !chat.writable?
      unless @reply_to
        menu.option(Language.text("Schedule message")) do
          operate(:scheduled) do
            text = @edit.message_text
            next alert(Language.text("Enter a message before scheduling it.")) if text.strip.empty?
            @hub.validate_message_text!(chat, text)
            next unless ScheduleView.new(@hub).plan(chat, text)
            if valid? && @edit.message_text == text
              @hub.save_draft(chat.key, "")
              @edit.reset_after_send
              refresh_composer
            end
            alert(Language.text("Message scheduled."))
          end
        end
      end
      if @hub.online_option?(chat)
        menu.option(Language.text("Notify me when this contact is online")) do
          operate(:scheduled) do
            alert(Language.text("Online alert scheduled.")) if ScheduleView.new(@hub).plan(chat, nil)
          end
        end
      end
      menu.option(Language.text("Scheduled messages")) { operate(:scheduled) { ScheduleView.new(@hub).manage } }
    end
  end
end
