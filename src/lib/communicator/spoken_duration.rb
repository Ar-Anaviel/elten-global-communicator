module Communicator
  module SpokenDuration
    private

    def spoken_time(seconds, total: false)
      hours, remainder = seconds.divmod(3600)
      minutes, seconds = remainder.divmod(60)
      parts = []
      parts << time_unit(hours, total, Language.text("%{n} hour"), Language.text("%{n} hours"), Language.text("%{n} hours", :many)) if hours.positive?
      parts << time_unit(minutes, total, Language.text("%{n} minute"), Language.text("%{n} minutes"), Language.text("%{n} minutes", :many)) if minutes.positive?
      if seconds.positive? || parts.empty?
        parts << time_unit(seconds, total, Language.text("%{n} second"), Language.text("%{n} seconds"), Language.text("%{n} seconds", :many))
      end
      return parts.first if parts.one?
      last = parts.pop
      Language.text("%{start} and %{last}") % { start: parts.join(", "), last: last }
    end

    def time_unit(n, total, one, few, many)
      # Polish uses the genitive after "z", including singular durations.
      form = if n == 1
        total && Language.polish? ? few : one
      elsif !total && (n % 10).between?(2, 4) && !(n % 100).between?(12, 14)
        few
      else
        many
      end
      form % { n: n }
    end
  end
end
