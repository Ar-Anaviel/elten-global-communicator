module Communicator
  # A finite duration goes to the service. nil preserves the provider's
  # indefinite mute or unmute operation, including Beeper's boolean API.
  module NetworkMute
    PERIODS = {
      "whatsapp" => [28_800, 604_800, nil].freeze,
      "messenger" => [900, 3600, 28_800, 86_400, nil].freeze,
      "telegram" => [900, 3600, 28_800, 86_400, 604_800, nil].freeze
    }.freeze

    def self.validate!(network, muted, seconds)
      raise Failure.new(:format) unless [true, false].include?(muted)
      return if seconds.nil?
      raise Failure.new(:unsupported) unless muted && seconds.is_a?(Integer) && PERIODS[network]&.include?(seconds)
    end
  end

  VERSION = "0.6.61"

  def self.mac?
    ::Programs.platform_target == "osx-arm64"
  end

  def self.linux?
    %w[linux-x64 linux-arm64].include?(::Programs.platform_target)
  end

  def self.posix?
    mac? || linux?
  end

  def self.session_protection
    return Language.text("The encryption key will be stored in the system keychain.") if mac?
    return Language.text("EGK will save the key in the system password store. This requires secret-tool and an unlocked Secret Service.") if linux?
    Language.text("Windows will encrypt the data for your user account.")
  end

  def self.foreground?
    active = ::EltenWindow.keyboard_active?
    return false unless active || block_given?
    minimized = ::EltenWindow.minimized?
    yield !!active, !!minimized if block_given?
    active && !minimized
  end

  def self.binary_target
    target = ::Programs.platform_target
    raise Failure.new(:binary) unless %w[windows-x64 windows-arm64 osx-arm64 linux-x64 linux-arm64].include?(target)
    target
  end

  NETWORKS = { "telegram" => "Telegram", "whatsapp" => "WhatsApp", "messenger" => "Messenger" }.freeze

  BEEPER_NETWORKS = %w[telegram whatsapp messenger].freeze

  class Failure < StandardError
    attr_reader :reason, :ipc_issue

    def initialize(reason, ipc_issue: nil)
      @reason = reason
      @ipc_issue = ipc_issue if ipc_issue
      super(reason.to_s)
    end
  end

  class AlbumFailure < Failure
    attr_reader :completed, :total

    def initialize(completed, total)
      @completed, @total = completed, total
      super(:album_partial)
    end
  end

  Recipient = Data.define(:network, :id, :title, :detail, :chat_id) do
    def initialize(chat_id: nil, **fields)
      super
    end

    def inspect = "#<Recipient>"
  end
  Account = Data.define(:network, :id, :name)

  # A direct session is bound to the service and its account ID. The
  # translated connection label and provider display names are UI data.
  class DirectAccount < Account
    def self.for_session(previous, network, id)
      if previous
        raise Failure.new(:expired) unless previous.instance_of?(self) && previous.network == network && previous.id == id
        return previous
      end
      new(network.dup.freeze, id.dup.freeze, block_given? ? yield.freeze : nil)
    end

    def name = super || Language.text("Direct connection")

    def ==(other)
      other.instance_of?(self.class) && network == other.network && id == other.id
    end
    alias eql? ==

    def hash = [self.class, network, id].hash
  end

  class BeeperWhatsAppAccount < Account
  end
  Chat = Data.define(:account, :id, :title, :time, :unread, :preview, :muted, :readonly,
    :last_status, :group, :revision, :states, :last_sender, :last_mine, :network_pin, :preview_text, :notice_kind, :notice_silent,
    :reminder, :outgoing_id, :group_call_ref) do
    def initialize(preview_text: nil, notice_kind: nil, notice_silent: false, reminder: false, outgoing_id: nil, group_call_ref: nil, **fields)
      super
    end

    def key
      [account.network, account.id, id].freeze
    end

    def writable?
      !readonly && !title.empty?
    end

    # A chat can still contain unread messages or a manual reminder even
    # when its last message is ours. Neither makes our own message new.
    def new_incoming?
      unread.positive? && !last_mine && !reminder
    end

    def read_boundary
      last_mine && outgoing_id || preview
    end

    def same_read_boundary?(other)
      same_thread?(other) && time == other.time && read_boundary == other.read_boundary && last_mine == other.last_mine
    end

    def same_read_target?(other, remaining: nil)
      return false unless same_read_boundary?(other) && reminder == other.reminder
      # An earlier queued receipt may already have lowered this count.
      unread == other.unread || (!remaining.nil? && remaining < unread && unread < other.unread)
    end

    def same_address?(other)
      other && account == other.account && id == other.id &&
        (title == other.title || (account.network == "whatsapp" && !account.is_a?(BeeperWhatsAppAccount)))
    end

    def same_thread?(other)
      same_address?(other) && group == other.group
    end
  end
  Reaction = Data.define(:emoji, :name, :mine, :count)
  ReactionEvent = Data.define(:key, :id, :name, :emoji, :text, :mine) do
    def inspect = "#<ReactionEvent>"
  end
  MessageActionsState = Data.define(:editable, :edited, :reactable, :reaction, :reactions) do
    def initialize(reactions: [].freeze, **fields)
      super
    end

    def same_controls?(other)
      other && editable == other.editable && edited == other.edited && reactable == other.reactable &&
        reaction == other.reaction
    end
  end
  Message = Data.define(:id, :sender, :text, :time, :mine, :attachment, :reply_to, :unread, :status, :actions, :voice_seconds,
    :forwardable, :forward_revision, :media_revision, :deletion, :deleted) do
    def initialize(forwardable: nil, forward_revision: nil, media_revision: nil, deletion: nil, deleted: false, **fields)
      super
    end

    def self.removed(id, sender, time, mine, permission = nil)
      new(id: id, sender: sender, time: time, mine: mine, text: Language.text("Message deleted."),
        attachment: false, voice_seconds: nil, reply_to: nil, unread: false, status: nil, actions: nil,
        forwardable: false, deletion: permission, deleted: true)
    end
  end
  MessageInfo = Data.define(:message, :status, :delivered, :readers)
  Receipt = Data.define(:name, :time)
  Page = Data.define(:items, :cursor, :read_through, :removed_ids) do
    def initialize(items:, cursor:, read_through: nil, removed_ids: {}.freeze)
      super(items: without_removed(items, removed_ids), cursor:, read_through:, removed_ids:)
    end

    def without_removed(rows, removed = removed_ids)
      removed.empty? ? rows : rows.reject { |row| removed.key?(row.id) }
    end

    # Pages in the same conversation can overlap, including stale copies
    # from before a revocation. Keep the original position, never the old body.
    def self.merge_rows(*pages)
      rows = {}
      pages.each do |page|
        page.each { |item| rows[item.id] = item if item.deleted || !rows.key?(item.id) }
      end
      rows.values
    end

    def self.retain_deletions(items, previous)
      return items unless previous && previous.any? { |_, old| old.deleted }
      items.map do |item|
        old = previous[item.id]
        old&.deleted && !item.deleted && old.mine == item.mine && old.time == item.time ? old : item
      end
    end

    def covers_read?(message)
      return false unless message.unread && !message.mine
      return true if read_through == :all
      read_through.is_a?(Integer) && message.id.match?(/\A[1-9]\d{0,18}\z/) && message.id.to_i <= read_through
    end
  end
  Snapshot = Data.define(:chats, :errors, :more, :reaction_events, :missing_accounts) do
    def initialize(reaction_events: [].freeze, missing_accounts: [].freeze, **fields)
      super
    end
  end

  def self.chronological(rows)
    rows.sort_by.with_index { |row, index| [row.time, index] }
  end

  def self.label(value, size = 160)
    value.to_s.gsub(/[[:cntrl:]\u202a-\u202e\u2066-\u2069]+/, " ").strip[0, size]
  end

  def self.message_text(value)
    value.to_s.gsub(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\u202a-\u202e\u2066-\u2069]/, "")
  end

  class Inbox
    MAX_LIMIT = 200
    TRANSIENT_ERRORS = [:busy, :service, :timeout, :td_chats, :td_sim].freeze
    attr_reader :revision, :chats, :errors, :enabled, :filter, :limit, :unread_networks
    attr_accessor :selection
    attr_writer :hidden_store
    attr_reader :search, :lists
    FILTERS = %i[unread pinned groups private muted drafts bookmarks network_pins favourites].freeze

    def initialize(&has_draft)
      @has_draft = has_draft
      @revision = 0
      @filter = nil
      @enabled = []
      @unread_networks = []
      reset_session
      clear
    end

    def reset_session
      @search = ""
      @lists = ChatLists.new
      @pinned = {}
      @bookmarks = {}
      @hidden = {}
      @hidden_store = nil
      @filter = nil
      @revision += 1
    end

    def unread_networks=(networks)
      @unread_networks = (NETWORKS.keys & networks).freeze
      @revision += 1
    end

    def hidden
      @chats.values.select { |chat| hidden?(chat.key) }
    end

    def hidden?(key)
      @hidden.key?(key) || !!@hidden_store&.include?(key, @chats[key]&.account)
    end

    def hidden_storage_failed? = @hidden_store&.unreadable?

    def restorable
      loaded = hidden
      @hidden_store ? loaded + @hidden_store.outside_page(loaded) : loaded
    end

    def restore(entry)
      if entry.is_a?(HiddenChats::OutsidePage)
        raise Failure.new(:unavailable) unless restorable.include?(entry)
        @hidden_store.restore(entry)
        invalidate
      else
        raise Failure.new(:unavailable) unless entry.same_thread?(@chats[entry.key]) && hidden?(entry.key)
        hide(entry.key, false)
        @selection = entry.key
      end
    end

    def bookmarked?(key, id = nil)
      marks = @bookmarks[key]
      !!(marks && (id.nil? || marks.key?(id)))
    end

    def bookmark(key, id, value)
      raise Failure.new(:unavailable) unless @chats.key?(key) && id && !id.empty?
      if value
        (@bookmarks[key] ||= {})[id] = true
      else
        @bookmarks[key]&.delete(id)
        @bookmarks.delete(key) if @bookmarks[key]&.empty?
      end
      invalidate
    end

    def forget_networks(networks)
      @filter = nil if @filter.is_a?(Account) && networks.include?(@filter.network)
      forget_chats { |key| networks.include?(key.first) }
    end

    def forget_chats(&block)
      [@pinned, @bookmarks, @hidden].each do |store|
        store.delete_if { |key, _| block.call(key) }
      end
      @lists.forget(&block)
      self.filter = @filter
    end

    def change_list(list, keys, add)
      unless (list == :favourites || list.is_a?(ChatList)) && keys.any? && keys.all? { |key| @chats.key?(key) }
        raise Failure.new(:unavailable)
      end
      @lists.change(list, keys, add)
      self.filter = @filter
    end

    def pinned?(key)
      @pinned.key?(key)
    end

    def pin(key, value)
      raise Failure.new(:unavailable) unless @chats.key?(key)
      value ? @pinned[key] = true : @pinned.delete(key)
      invalidate
    end

    def search=(query)
      @search = Communicator.label(query, 120)
      invalidate
    end

    def hide(key, value)
      if @hidden_store && @chats[key] && !@hidden.key?(key)
        @hidden_store.change(@chats[key], value)
      else
        value ? @hidden[key] = true : @hidden.delete(key)
      end
      invalidate
    end

    def clear
      @selection = nil
      @chats = {}
      @sent_at = {}
      @interrupted = {}
      @errors = []
      @limit = 40
      @more = false
      @seen = {}
      @latest = {}
      @revision += 1
    end

    def enable(networks)
      @enabled = (NETWORKS.keys & networks).freeze
      self.filter = @filter
      clear
    end

    def reconfigure(networks, removed)
      @enabled = (NETWORKS.keys & networks).freeze
      forget_networks(removed)
      @chats.delete_if { |key, _| removed.include?(key.first) }
      @sent_at.delete_if { |key, _| removed.include?(key.first) }
      @interrupted.delete_if { |key, _| removed.include?(key.first) }
      @errors = @errors.reject { |key, _| removed.include?(key) }
      @latest.delete_if { |key, _| removed.include?(key.first) }
      @seen.delete_if { |key, _| removed.include?(key.first) }
      @selection = nil unless @chats.key?(@selection)
    end

    def filter=(key)
      supported = FILTERS.include?(key) || @enabled.include?(key) ||
        (key.is_a?(ChatList) && @lists.named.include?(key)) ||
        (key.is_a?(Account) && @enabled.include?(key.network))
      @filter = supported ? key : nil
      invalidate
    end

    def account_filters
      accounts = @chats.values.map(&:account).uniq { |item| [item.network, item.id] }
      accounts.group_by(&:network).values.select { |group| group.size > 1 }.flatten
        .sort_by { |item| [item.network, item.name.downcase, item.id] }
    end

    def truncated?
      @more
    end

    def more?
      truncated? && @limit < MAX_LIMIT
    end

    def sent(chat)
      current = @chats[chat.key]
      return unless chat.same_read_target?(current)
      @sent_at[chat.key] = Time.now
      current = current.with(unread: 0) if current.new_incoming? && current.preview
      @chats = { chat.key => current }.merge(@chats) { |_, sent, _| sent }
      invalidate
    end

    # Keep the server timestamp and preview intact for pending receipt checks.
    def preview_for(chat)
      stamp = @sent_at[chat.key]
      stamp ? chat.with(time: stamp, last_mine: true, last_sender: nil, last_status: nil) : chat
    end

    def set_unread(key, count, reminder: false)
      @chats[key] = @chats.fetch(key).with(unread: count, reminder: reminder && count.positive?)
      @revision += 1
    end

    def set_network_pin(key, value)
      @chats[key] = @chats.fetch(key).with(network_pin: value)
      invalidate
    end

    def set_muted(key, value)
      @chats[key] = @chats.fetch(key).with(muted: value)
      invalidate
    end

    def invalidate
      @revision += 1
    end

    def expand(all: false)
      previous = @limit
      @limit = all ? MAX_LIMIT : [@limit + 40, MAX_LIMIT].min
      return @limit unless block_given?
      yield
    rescue Failure
      # A failed request must not consume the last page or undo a session reset.
      @limit = previous if @limit > previous
      raise
    end

    def visible
      words = @search.downcase.split
      found = @chats.values.select do |chat|
        next false if hidden?(chat.key)
        next false if @filter.is_a?(String) && @filter != chat.account.network
        if @filter.is_a?(Account)
          next false unless @filter.network == chat.account.network && @filter.id == chat.account.id
        end
        if @filter == :favourites || @filter.is_a?(ChatList)
          next false unless @lists.include?(@filter, chat.key)
        end
        next false if @filter == :pinned && !pinned?(chat.key)
        next false if @filter == :network_pins && !chat.network_pin
        next false if @filter == :drafts && !@has_draft&.call(chat.key)
        next false if @filter == :bookmarks && !bookmarked?(chat.key)
        next false if @filter == :groups && !chat.group
        next false if @filter == :private && chat.group
        next false if @filter == :muted && !chat.muted
        next false unless chat.unread.positive? || (@filter != :unread && !@unread_networks.include?(chat.account.network))
        next true if words.empty?
        name = chat.last_mine || @sent_at.key?(chat.key) ? Language.text("Me") : chat.last_sender
        text = [chat.title, name, chat.account.name, NETWORKS[chat.account.network]].join(" ").downcase
        words.all? { |word| text.include?(word) }
      end
      top, rest = found.partition { |chat| pinned?(chat.key) }
      remote, others = rest.partition(&:network_pin)
      top + remote + others
    end

    def known_chats
      @interrupted.empty? ? @chats : @interrupted.merge(@chats)
    end

    def interrupted?(chat)
      chat.same_thread?(@interrupted[chat.key])
    end

    def poll_failed(networks, reason)
      errors = networks.map { |network| [network, reason] }
      return if @errors == errors
      @errors = errors
      invalidate
    end

    def replace(snapshot)
      previous = known_chats
      previous_rows = @chats
      refresh = !@sent_at.empty? || @errors != snapshot.errors || @more != snapshot.more
      @sent_at.clear
      incoming = snapshot.chats.select { |chat| @enabled.include?(chat.account.network) }
      sorted = incoming.sort_by { |chat| [-chat.time.to_f, chat.key] }
      @chats = sorted.to_h { |chat| [chat.key, chat] }
      @errors = snapshot.errors
      transient = @errors.filter_map { |network, reason| network if TRANSIENT_ERRORS.include?(reason) }
      # An explicitly opened contact may fall outside the normal page once
      # the thread closes. Keep its draft bound to the original identity.
      full_accounts = snapshot.more ? incoming.map(&:account).tally : {}
      @interrupted = {}
      previous.each do |key, chat|
        next if @chats.key?(key)
        if transient.include?(key.first)
          @interrupted[key] = chat
        elsif @has_draft&.call(key) && full_accounts.fetch(chat.account, 0) >= @limit
          @interrupted[key] = chat.with(states: nil, preview_text: nil)
        end
      end
      changed = @chats.select { |key, chat| previous.key?(key) && !chat.same_thread?(previous[key]) }
      unless changed.empty?
        forget_chats { |key| changed.key?(key) }
        @filter = nil if @filter.is_a?(Account) && changed.keys.any? { |key| previous[key].account == @filter }
      end
      @more = snapshot.more
      # Deliveries, reactions and unread tracking still run on every poll.
      # Only the list needs to know whether its rows have actually changed.
      invalidate if refresh || @chats != previous_rows
      new_messages = []
      latest = @latest.dup
      @chats.each_value do |chat|
        last = @seen[chat.key]
        @seen[chat.key] = [chat.preview, chat.time]
        account = chat.key.first(2)
        latest[account] = chat.time unless latest[account] && latest[account] >= chat.time
        next if !chat.new_incoming? || !chat.preview
        next if chat.muted && !(block_given? && yield(chat))
        # A new incoming message can be announced under its current group
        # policy even though drafts addressed to the old audience are invalid.
        next if changed.key?(chat.key) && !chat.same_address?(previous[chat.key])
        if last
          next if last.first == chat.preview || chat.time < last.last
        else
          next unless @latest[account] && chat.time > @latest[account]
        end
        new_messages << chat
      end
      @latest = latest
      @seen.keep_if { |key, _| @chats.key?(key) }
      new_messages
    end
  end
end
