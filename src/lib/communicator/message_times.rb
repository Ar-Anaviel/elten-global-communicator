require "date"

module Communicator
  module MessageTimes
    def message_time(time, today = Date.today, compact: false)
      return unless time && time.to_i.positive?
      local = time.getlocal
      day = local.to_date
      return local.strftime(day == today ? "%H:%M" : "%d.%m.%Y, %H:%M") if compact
      clock = local.strftime("%H:%M")
      return Language.text("today at %{time}") % { time: clock } if day == today
      return Language.text("yesterday at %{time}") % { time: clock } if day == today.prev_day
      Language.text("%{date} at %{time}") % { date: local.strftime("%d.%m.%Y"), time: clock }
    end

    def message_stamp(message, today = Date.today)
      time = message_time(message.time, today)
      sent = Language.text("Sent %{time}") % { time: time } if time
      return sent if message.deleted || !message.mine
      status = @view.delivery_label(@chat, message.status)
      return status unless time
      return sent if message.status == "SUCCESS"
      if %w[DELIVERED READ].include?(message.status)
        return Language.text("%{status}. %{sent}") % { status: status, sent: sent }
      end
      [status, time].compact.join(". ")
    end

    def receipt_lines(info, today = Date.today)
      sent = message_time(info.message.time, today)
      read = info.readers.any? || info.status == "READ"
      delivered = info.delivered.any? || info.status == "DELIVERED"
      unless read || delivered || info.status == "SUCCESS"
        return [@view.delivery_label(@chat, info.status) || Language.text("No sending information available."),
          (Language.text("Message date and time. %{time}") % { time: sent } if sent)].compact
      end
      lines = [sent ? Language.text("Sent %{time}") % { time: sent } : Language.text("Sent")]
      delivery_lines = if delivered
        receipt_details(info.delivered, :delivery, today)
      else
        read ? [] : [Language.text("No delivery receipts.")]
      end
      read_lines = read ? receipt_details(info.readers, :read, today) : [Language.text("No read receipts.")]
      if @chat.account.network == "whatsapp"
        lines.concat(read_lines, delivery_lines)
      else
        lines.concat(delivery_lines, read_lines)
      end
    end

    def receipt_details(receipts, kind, today)
      delivery = kind == :delivery
      if receipts.empty?
        return [@view.delivery_label(@chat, delivery ? "DELIVERED" : "READ")]
      end
      if !@chat.group && receipts.size == 1
        time = message_time(receipts.first.time, today)
        return [delivery ? Language.text("Delivered") : Language.text("Seen")] unless time
        return [(delivery ? Language.text("Delivered %{time}") : Language.text("Seen %{time}")) % { time: time }]
      end
      heading = delivery ? Language.text("Delivery receipts") : Language.text("Read receipts")
      [heading] + receipts.map do |receipt|
        [receipt.name || Language.text("No recipient name"), message_time(receipt.time, today)].compact.join(", ")
      end
    end
  end
end
