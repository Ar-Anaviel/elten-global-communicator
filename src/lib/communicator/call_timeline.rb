module Communicator
  # Both chat lists show the message author, even during a group call.
  module MessageAuthors
    private

    def sender(message)
      return Language.text("Me") if message.mine
      return message.sender unless message.sender.to_s.empty?
      return @chat.title if !@chat.group && !@chat.title.empty?
      Language.text("Unknown sender")
    end

    def list_sender(message)
      message.mine ? Language.text("You") : sender(message)
    end
  end

  module CallLabels
    include SpokenDuration

    def self.missed(video, outgoing)
      if outgoing
        video ? Language.text("Unanswered video call") : Language.text("Unanswered voice call")
      else
        video ? Language.text("Missed video call") : Language.text("Missed voice call")
      end
    end

    private

    def call_status(call, group: false)
      case call.state
      when "incoming"
        if group && call.group && call.voice && @hub.live_available?(invitation: call)
          return Language.text("You can join the group call in EGK")
        end
        return Language.text("Group call invitation") if group
        call.silent ? Language.text("Ringtone silenced") : Language.text("Ringing")
      when "active"
        case @hub.live_status_for(call)
        when "dialling" then Language.text("Dialling…")
        when "ringing" then Language.text("Ringing…")
        when "connecting" then Language.text("Connecting…")
        else Language.text("In progress")
        end
      when "missed" then call.outgoing ? Language.text("No answer") : Language.text("Missed")
      when "failed" then call.failure == :group_changed ? Language.text("Disconnected because the participants changed") : Language.text("Connection error")
      when "answered" then Language.text("Answered on another device")
      when "declined" then Language.text("Declined")
      else group ? Language.text("Invitation expired") : Language.text("Ended")
      end
    end

    def call_parts(call, group: false)
      type = if call.outgoing
        call.video ? Language.text("Outgoing video call") : Language.text("Outgoing voice call")
      else
        call.video ? Language.text("Video call") : Language.text("Voice call")
      end
      [type, call_status(call, group: group), (spoken_time(call.duration) if call.duration)].compact
    end
  end

  # Only the presentation combines calls and messages. No local call key can
  # become a server message ID for read receipts, pagination or forwarding.
  class CallTimeline
    include CallLabels
    include MessageTimes

    attr_reader :rows, :keys

    def initialize(hub, chat)
      @hub, @chat = hub, chat
      @rows, @keys, @positions = [], [], {}
    end

    def refresh(messages, force: false)
      newest_first = @hub.newest_first?
      force ||= newest_first != @newest_first
      messenger = @chat.account.network == "messenger" && @hub.messenger?
      direct = messenger || (@chat.account.network == "whatsapp" && @hub.whatsapp?)
      return false if !direct && !force && @snapshot&.empty?
      calls = direct ? @hub.calls.for_chat(@chat) : []
      # Messenger supplies its own persistent call summaries as messages.
      calls.select! { |call| call.incoming? || call.state == "active" } if messenger
      # Entry objects are updated in place. Compare values, not the entries.
      snapshot = calls.map do |call|
        [call.key, call.time, call.state, call.silent, call.voice, call.duration, @hub.live_status_for(call)]
      end
      return false if !force && snapshot == @snapshot
      @snapshot = snapshot
      @newest_first = newest_first
      # Receipts and pagination use the original chronological messages.
      # Reverse only the combined view, including ties and call entries.
      @rows = calls.empty? ? messages.dup : interleave(messages, calls)
      @rows.reverse! if @newest_first
      @keys = @rows.map { |row| row.is_a?(CallHistory::Entry) ? [:call, row.key].freeze : row.id }
      @positions = @keys.each_with_index.to_h
      true
    end

    def labels(message_labels)
      message_labels = message_labels.reverse if @newest_first
      return message_labels if @snapshot.empty?
      i = 0
      @rows.map do |row|
        if row.is_a?(CallHistory::Entry)
          [summary(row), message_time(Time.at(row.time), compact: true)].compact.join(", ")
        else
          i += 1
          message_labels.fetch(i - 1)
        end
      end
    end

    def message(index)
      row = @rows[index] if index && index >= 0
      row if row.is_a?(Message)
    end

    def call(index)
      row = @rows[index] if index && index >= 0
      row if row.is_a?(CallHistory::Entry)
    end

    def row_index(key) = @positions[key]
    alias message_index row_index

    def newest_index = (@newest_first || @rows.empty?) ? 0 : @rows.length - 1

    private

    def summary(call)
      return CallLabels.missed(call.video, call.outgoing) if call.state == "missed"
      type, state, elapsed = call_parts(call, group: @chat.group)
      [type + ". " + state, elapsed].compact.join(", ")
    end

    # Keep server order for tied messages. A same-second text sent while
    # dialling follows the call, even after its duration becomes known.
    def interleave(messages, calls)
      pending = calls.each_with_index.sort_by { |call, i| [call.time, i] }.map(&:first)
      rows = []
      messages.each do |message|
        rows << pending.shift while !pending.empty? && pending.first.time <= message.time.to_i
        rows << message
      end
      rows.concat(pending)
    end
  end
end
