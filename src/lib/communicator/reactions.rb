module Communicator
  module Reactions
    DEFAULTS = {
      "whatsapp" => %w[👍 ❤️ 😂 😮 😢 🙏].freeze,
      "messenger" => %w[❤️ 😆 😮 😢 😡 👍 👎].freeze,
      "telegram" => %w[👍 👎 ❤️ 🔥 🥰 👏 🎉 🤩 😁].freeze
    }.freeze

    def self.emoji?(value)
      value.is_a?(String) && value.valid_encoding? && value.size.between?(1, 24) &&
        value.match?(/\A\X\z/) && value.match?(/[\p{Extended_Pictographic}\p{Regional_Indicator}\u20e3]/)
    end

    def self.normalise(value)
      return value if [:custom, :paid].include?(value)
      return unless value.is_a?(String) && value.valid_encoding? && value.size.between?(1, 24)
      return if value.match?(/[[:cntrl:]\s\u202a-\u202e\u2066-\u2069]/)
      value == "❤" ? "❤️" : value
    end

    def self.name(emoji)
      case normalise(emoji)
      when :custom then Language.text("Custom reaction")
      when :paid then Language.text("Paid reaction")
      when "👍" then Language.text("Thumbs up")
      when "👎" then Language.text("Thumbs down")
      when "❤️" then Language.text("Heart")
      when "😂" then Language.text("Tears of joy")
      when "😮" then Language.text("Surprised")
      when "😢" then Language.text("Sad")
      when "🙏" then Language.text("Folded hands")
      when "😡" then Language.text("Angry")
      when "😆" then Language.text("Laughter")
      when "😍" then Language.text("Delight")
      when "🤗" then Language.text("Hug", :reaction)
      when "🔥" then Language.text("Fire")
      when "👏" then Language.text("Clapping hands")
      when "🥰" then Language.text("Smiling face with hearts")
      when "🎉" then Language.text("Confetti")
      when "🤩" then Language.text("Star-struck")
      when "😁" then Language.text("Grin")
      when "🤔" then Language.text("Thinking")
      when "🤯" then Language.text("Exploding head")
      when "😱" then Language.text("Terror")
      when "🤬" then Language.text("Rage")
      when "😭" then Language.text("Crying")
      when "💯" then Language.text("Hundred points")
      when "💔" then Language.text("Broken heart")
      when "🤣" then Language.text("Rolling on the floor laughing")
      when "😎" then Language.text("Smiling face with sunglasses")
      when "😐" then Language.text("Indifference")
      when "🤝" then Language.text("Handshake")
      when "👌" then Language.text("OK")
      when "🤡" then Language.text("Clown")
      when "🤮" then Language.text("Vomiting")
      when "💩" then Language.text("Pile of poo")
      when "💋" then Language.text("Kiss", :reaction)
      when "🫶" then Language.text("Heart hands")
      when "⚡", "⚡️" then Language.text("Lightning")
      when "❤‍🔥", "❤️‍🔥" then Language.text("Heart on fire")
      when "🏆" then Language.text("Trophy")
      when "👀" then Language.text("Eyes")
      when "🤷" then Language.text("Shrug")
      when "🫡" then Language.text("Salute")
      when "🥱" then Language.text("Yawning")
      when "🤨" then Language.text("Raised eyebrow")
      when "🆒" then Language.text("Great")
      when "🤓" then Language.text("Nerd face")
      when "🤪" then Language.text("Zany face")
      when "😘" then Language.text("Kiss")
      when "😇" then Language.text("Smiling face with halo")
      when "😴" then Language.text("Sleeping")
      when "🤭" then Language.text("Laughing with a hand over the mouth")
      when "😈" then Language.text("Smiling face with horns")
      when "🕊", "🕊️" then Language.text("Dove")
      when "🐳" then Language.text("Whale")
      when "🌚" then Language.text("Moon with a face")
      when "🍾" then Language.text("Champagne")
      when "🗿" then Language.text("Moai")
      else normalise(emoji) || Language.text("Other reaction")
      end
    end

    def self.entries(state)
      return [] unless state
      rows = state.reactions
      mine = normalise(state.reaction)
      return rows unless mine && rows.none? { |row| row.mine && normalise(row.emoji) == mine }
      rows + [Reaction.new(mine, "", true, 1)]
    end

    def self.summary(state)
      rows = entries(state)
      return if rows.empty?
      if rows.one? && rows.first.mine
        return Language.text("Your reaction. %{name}.") % { name: name(rows.first.emoji) }
      end
      counts = Hash.new(0)
      rows.each { |row| counts[normalise(row.emoji)] += row.count }
      parts = counts.first(3).map do |emoji, count|
        count == 1 ? name(emoji) : Language.text("%{reaction}, %{count}") % { reaction: name(emoji), count: count }
      end
      parts << Language.text("Other reactions. %{count}") % { count: counts.values.drop(3).sum } if counts.size > 3
      Language.text("Reactions. %{summary}.") % { summary: parts.join(". ") }
    end

    def self.description(row)
      who = row.mine ? Language.text("Me") : Communicator.label(row.name)
      who = Language.text("Unnamed") if who.empty?
      if row.count > 1
        Language.text("%{reaction}, %{count}. No list of people is available.") % { reaction: name(row.emoji), count: row.count }
      else
        Language.text("%{person}, %{reaction}") % { person: who, reaction: name(row.emoji) }
      end
    end
  end
end
